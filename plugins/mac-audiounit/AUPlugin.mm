/******************************************************************************
    This file is part of mac-audiounit.
    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 2 of the License, or
    (at your option) any later version.
    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.
    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
******************************************************************************/

#include "AUPlugin.h"

#import <AppKit/AppKit.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <objc/runtime.h>

#include <algorithm>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>

static AUPlugin::LogFunction gLog = nullptr;

static void logMessage(const char *format, ...)
{
    char buf[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(buf, sizeof(buf), format, args);
    va_end(args);

    if (gLog) {
        gLog(buf);
    } else {
        fprintf(stderr, "%s\n", buf);
    }
}

static std::string describeError(NSError *error)
{
    if (!error) {
        return "unknown error";
    }

    char buf[64];
    snprintf(buf, sizeof(buf), " (%s %ld)", error.domain.UTF8String, static_cast<long>(error.code));
    return std::string(error.localizedDescription.UTF8String ?: "") + buf;
}

static std::string describeStatus(OSStatus status)
{
    char buf[64];
    snprintf(buf, sizeof(buf), "OSStatus %d", static_cast<int>(status));
    return buf;
}

// Resizes the editor window when the plug-in changes its preferred size (AUv3 views often report it late).
@interface OBSAUEditorObserver : NSObject
@property (nonatomic, weak) NSWindow *window;
@property (nonatomic, weak) NSViewController *controller;
@end

@implementation OBSAUEditorObserver
- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context
{
    (void) keyPath;
    (void) object;
    (void) change;
    (void) context;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWindow *window = self.window;
        NSViewController *controller = self.controller;
        if (!window || !controller) {
            return;
        }
        NSSize size = controller.preferredContentSize;
        if (size.width >= 1 && size.height >= 1) {
            [window setContentSize:size];
        }
    });
}
@end

static void *kEditorObserverKey = &kEditorObserverKey;

void AUPlugin::setLogFunction(LogFunction fn)
{
    gLog = fn;
}

static bool componentHasCustomView(const AudioComponentDescription &desc)
{
    AudioComponentDescription search = desc;
    search.componentFlags = 0;
    search.componentFlagsMask = 0;
    NSArray<AVAudioUnitComponent *> *found =
        [[AVAudioUnitComponentManager sharedAudioUnitComponentManager] componentsMatchingDescription:search];
    // Assume a custom view when unsure: requestViewController falls back to the generic editor anyway.
    return found.count == 0 || found.firstObject.hasCustomView;
}

static bool isV3Component(const AudioComponentDescription &desc)
{
    AudioComponentDescription search = desc;
    search.componentFlags = 0;
    search.componentFlagsMask = 0;
    AudioComponent component = AudioComponentFindNext(nullptr, &search);
    if (!component) {
        return false;
    }

    AudioComponentDescription found = {};
    if (AudioComponentGetDescription(component, &found) != noErr) {
        return false;
    }

    return (found.componentFlags & kAudioComponentFlag_IsV3AudioUnit) != 0;
}

/* Units are set up off the main thread: an out-of-process unit's synchronous calls can wait for replies that are
 * delivered on the main thread, which deadlocks if the main thread itself is the one waiting. */
static dispatch_queue_t setupQueue()
{
    static dispatch_queue_t queue = dispatch_queue_create("com.obsproject.mac-audiounit.setup", DISPATCH_QUEUE_SERIAL);
    return queue;
}

static void instantiate(const AUPlugin::Config &config, bool outOfProcess,
                        const std::function<void(AUAudioUnit *, const std::string &, bool)> &done)
{
    AudioComponentInstantiationOptions options = outOfProcess ? kAudioComponentInstantiation_LoadOutOfProcess
                                                              : kAudioComponentInstantiation_LoadInProcess;
    auto callback = done;

    [AUAudioUnit instantiateWithComponentDescription:config.desc options:options
                                   completionHandler:^(AUAudioUnit *unit, NSError *error) {
                                       std::string message = unit ? std::string() : describeError(error);
                                       dispatch_async(setupQueue(), ^{
                                           callback(unit, message, outOfProcess);
                                       });
                                   }];
}

void AUPlugin::create(const Config &config, CreateCallback done)
{
    Config cfg = config;
    CreateCallback callback = std::move(done);

    // Runs on the setup queue; the result is delivered on the main queue.
    auto finish = [cfg, callback](AUAudioUnit *unit, const std::string &error, bool outOfProcess) {
        auto deliver = [callback](std::shared_ptr<AUPlugin> plugin, const std::string &message) {
            dispatch_async(dispatch_get_main_queue(), ^{
                callback(plugin, message);
            });
        };

        if (!unit) {
            deliver(nullptr, error);
            return;
        }

        std::shared_ptr<AUPlugin> plugin(new AUPlugin());
        plugin->unit = unit;
        plugin->outOfProcess = outOfProcess && !unit.isLoadedInProcess;
        plugin->v3 = isV3Component(cfg.desc);
        plugin->customView = componentHasCustomView(cfg.desc);

        std::string prepareError;
        if (!plugin->prepare(cfg, prepareError)) {
            deliver(nullptr, prepareError);
            return;
        }

        deliver(plugin, std::string());
    };

    dispatch_async(dispatch_get_main_queue(), ^{
        instantiate(cfg, cfg.outOfProcess,
                    [cfg, finish](AUAudioUnit *unit, const std::string &error, bool outOfProcess) {
                        if (unit || !outOfProcess) {
                            finish(unit, error, outOfProcess);
                            return;
                        }

                        // Some units can't run out of process; fall back to loading them into OBS.
                        logMessage("[Audio Unit] '%s' could not be loaded in a separate process (%s), "
                                   "loading it in process",
                                   cfg.name.c_str(), error.c_str());
                        instantiate(cfg, false, finish);
                    });
    });
}

bool AUPlugin::prepare(const Config &config, std::string &error)
{
    pluginName = config.name;
    sampleRate = config.sampleRate;
    hostChannels = std::max<uint32_t>(config.channels, 1);
    sidechainEnabled = config.sidechainEnabled;

    if (unit.inputBusses.count == 0 || unit.outputBusses.count == 0) {
        error = "the plug-in has no audio input or output";
        return false;
    }

    unit.maximumFramesToRender = kMaxFrames;

    AUAudioUnitBus *input = unit.inputBusses[0];
    AUAudioUnitBus *output = unit.outputBusses[0];

    // Prefer processing all channels, then stereo, then mono. Some effects only support mono in / stereo out.
    std::vector<std::pair<uint32_t, uint32_t>> candidates = {
        {hostChannels, hostChannels},
        {           2,            2},
        {           1,            1},
        {           1,            2},
        {           2,            1}
    };
    std::vector<std::pair<uint32_t, uint32_t>> tried;
    std::string lastError = "no supported channel configuration";

    for (const auto &candidate : candidates) {
        if (std::find(tried.begin(), tried.end(), candidate) != tried.end()) {
            continue;
        }
        tried.push_back(candidate);

        AVAudioFormat *inFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sampleRate
                                                                                 channels:candidate.first];
        AVAudioFormat *outFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sampleRate
                                                                                  channels:candidate.second];
        NSError *formatError = nil;
        if (![input setFormat:inFormat error:&formatError] || ![output setFormat:outFormat error:&formatError]) {
            lastError = describeError(formatError);
            continue;
        }
        input.enabled = YES;
        output.enabled = YES;

        sidechainBusChannels = 0;
        if (unit.inputBusses.count > 1) {
            AUAudioUnitBus *sidechain = unit.inputBusses[1];
            uint32_t channels = sidechain.format.channelCount ?: candidate.first;
            AVAudioFormat *scFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sampleRate
                                                                                     channels:channels];
            if ([sidechain setFormat:scFormat error:nil]) {
                sidechainBusChannels = channels;
                sidechain.enabled = sidechainEnabled;
            } else {
                sidechain.enabled = NO;
            }
        }
        if (!sidechainBusChannels) {
            sidechainEnabled = false;
        }

        channelsIn = candidate.first;
        channelsOut = candidate.second;
        channelsInPlugin = std::max(channelsIn, channelsOut);
        if (allocate(lastError)) {
            if (config.state) {
                loadState(config.state);
            }
            return true;
        }
    }

    error = lastError;
    return false;
}

bool AUPlugin::allocate(std::string &error)
{
    NSError *allocError = nil;
    if (![unit allocateRenderResourcesAndReturnError:&allocError]) {
        error = describeError(allocError);
        return false;
    }

    inputBuffer.assign(static_cast<size_t>(channelsIn) * kMaxFrames, 0.0f);
    outputBuffer.assign(static_cast<size_t>(channelsOut) * kMaxFrames, 0.0f);
    sidechainBuffer.assign(static_cast<size_t>(std::max<uint32_t>(sidechainBusChannels, 1)) * kMaxFrames, 0.0f);
    silence.assign(kMaxFrames, 0.0f);

    free(outputList);
    outputList = static_cast<AudioBufferList *>(
        calloc(1, offsetof(AudioBufferList, mBuffers) + sizeof(AudioBuffer) * channelsOut));
    outputList->mNumberBuffers = channelsOut;

    AUPlugin *self = this;
    pullInput = ^AUAudioUnitStatus(AudioUnitRenderActionFlags *flags, const AudioTimeStamp *timestamp,
                                   AUAudioFrameCount frameCount, NSInteger bus, AudioBufferList *inputData) {
        (void) flags;
        (void) timestamp;
        const float *source;
        uint32_t count;
        if (bus == 0) {
            source = self->inputBuffer.data();
            count = self->channelsIn;
        } else if (bus == 1 && self->sidechainEnabled && self->sidechainBusChannels) {
            source = self->sidechainBuffer.data();
            count = self->sidechainBusChannels;
        } else {
            // Some plug-ins pull every input bus and output silence when a pull fails, so answer with silence.
            for (UInt32 i = 0; i < inputData->mNumberBuffers; ++i) {
                AudioBuffer &buffer = inputData->mBuffers[i];
                if (!buffer.mData) {
                    buffer.mData = self->silence.data();
                } else {
                    memset(buffer.mData, 0, frameCount * sizeof(float));
                }
                buffer.mDataByteSize = frameCount * sizeof(float);
            }
            return noErr;
        }

        const UInt32 bytes = frameCount * sizeof(float);
        for (UInt32 i = 0; i < inputData->mNumberBuffers; ++i) {
            AudioBuffer &buffer = inputData->mBuffers[i];
            float *channel = const_cast<float *>(source) + std::min<UInt32>(i, count - 1) * kMaxFrames;
            if (!buffer.mData) {
                buffer.mData = channel;
            } else if (buffer.mData != channel) {
                memcpy(buffer.mData, channel, bytes);
            }
            buffer.mDataByteSize = bytes;
        }
        return noErr;
    };

    renderBlock = unit.renderBlock;
    return renderBlock != nil;
}

void AUPlugin::releaseResources()
{
    renderBlock = nil;
    if (unit.renderResourcesAllocated) {
        [unit deallocateRenderResources];
    }
}

AUPlugin::~AUPlugin()
{
    std::lock_guard<std::mutex> lock(renderMutex);
    renderBlock = nil;
    pullInput = nil;
    free(outputList);
    outputList = nullptr;

    AUAudioUnit *oldUnit = unit;
    NSWindow *window = editorWindow;
    NSViewController *controller = editorController;
    unit = nil;
    editorWindow = nil;
    editorController = nil;

    // Tearing down a unit (especially out of process) and its UI belongs on the main thread, and this may run on
    // the audio thread when it held the last reference.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (window) {
            OBSAUEditorObserver *observer = objc_getAssociatedObject(window, kEditorObserverKey);
            if (observer && controller) {
                [controller removeObserver:observer forKeyPath:@"preferredContentSize"];
            }
            objc_setAssociatedObject(window, kEditorObserverKey, nil, OBJC_ASSOCIATION_RETAIN);
            window.contentViewController = nil;
            [window close];
        }
        (void) controller;
        if (oldUnit.renderResourcesAllocated) {
            [oldUnit deallocateRenderResources];
        }
    });
}

void AUPlugin::process(float *const *channels, uint32_t numChannels, uint32_t frames, const float *const *sidechain,
                       uint32_t numSidechainChannels, double sampleTime)
{
    std::unique_lock<std::mutex> lock(renderMutex, std::try_to_lock);
    if (!lock.owns_lock() || !renderBlock || !outputList || numChannels == 0) {
        return;
    }

    uint32_t offset = 0;
    while (offset < frames) {
        const uint32_t count = std::min(frames - offset, kMaxFrames);
        const size_t bytes = count * sizeof(float);

        // Host channels -> plug-in input
        for (uint32_t c = 0; c < channelsIn; ++c) {
            float *dst = inputBuffer.data() + c * kMaxFrames;
            if (channelsIn == 1 && numChannels >= 2) {
                const float *l = channels[0] + offset;
                const float *r = channels[1] + offset;
                for (uint32_t i = 0; i < count; ++i) {
                    dst[i] = 0.5f * (l[i] + r[i]);
                }
            } else if (numChannels == 1) {
                memcpy(dst, channels[0] + offset, bytes);
            } else if (c < numChannels) {
                memcpy(dst, channels[c] + offset, bytes);
            } else {
                memset(dst, 0, bytes);
            }
        }

        if (sidechainEnabled && sidechainBusChannels) {
            for (uint32_t c = 0; c < sidechainBusChannels; ++c) {
                float *dst = sidechainBuffer.data() + c * kMaxFrames;
                if (sidechain && numSidechainChannels) {
                    const float *src = sidechain[std::min(c, numSidechainChannels - 1)];
                    memcpy(dst, src + offset, bytes);
                } else {
                    memset(dst, 0, bytes);
                }
            }
        }

        outputList->mNumberBuffers = channelsOut;
        for (uint32_t c = 0; c < channelsOut; ++c) {
            outputList->mBuffers[c].mNumberChannels = 1;
            outputList->mBuffers[c].mDataByteSize = static_cast<UInt32>(bytes);
            outputList->mBuffers[c].mData = outputBuffer.data() + c * kMaxFrames;
        }

        AudioTimeStamp timestamp = {};
        timestamp.mSampleTime = sampleTime + offset;
        timestamp.mFlags = kAudioTimeStampSampleTimeValid;
        AudioUnitRenderActionFlags flags = 0;

        AUAudioUnitStatus status = renderBlock(&flags, &timestamp, count, 0, outputList, pullInput);
        if (status != noErr) {
            uint32_t errors = ++renderErrors;
            if (errors <= 3 || (errors & (errors - 1)) == 0) {
                logMessage("[Audio Unit] '%s' failed to render: %s (%u errors so far)", pluginName.c_str(),
                           describeStatus(status).c_str(), errors);
            }
            return;
        }

        // Plug-in output -> host channels. Host channels the plug-in doesn't produce stay untouched.
        auto out = [&](uint32_t c) {
            return static_cast<const float *>(outputList->mBuffers[std::min(c, channelsOut - 1)].mData);
        };
        if (numChannels == 1) {
            float *dst = channels[0] + offset;
            if (channelsOut >= 2) {
                const float *l = out(0);
                const float *r = out(1);
                for (uint32_t i = 0; i < count; ++i) {
                    dst[i] = 0.5f * (l[i] + r[i]);
                }
            } else {
                memcpy(dst, out(0), bytes);
            }
        } else if (channelsOut == 1) {
            memcpy(channels[0] + offset, out(0), bytes);
            memcpy(channels[1] + offset, out(0), bytes);
        } else {
            for (uint32_t c = 0; c < std::min(numChannels, channelsOut); ++c) {
                memcpy(channels[c] + offset, out(c), bytes);
            }
        }

        offset += count;
    }
}

NSData *AUPlugin::saveState() const
{
    if (!unit) {
        return nil;
    }

    NSDictionary *state = nil;
    @try {
        state = unit.fullStateForDocument;
        if (!state) {
            state = unit.fullState;
        }
    } @catch (NSException *exception) {
        logMessage("[Audio Unit] '%s' threw while saving its state: %s", pluginName.c_str(),
                   exception.reason.UTF8String ?: "");
        return nil;
    }

    if (!state) {
        return nil;
    }

    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:state format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:&error];
    if (!data) {
        logMessage("[Audio Unit] '%s' state can't be serialized: %s", pluginName.c_str(), describeError(error).c_str());
    }
    return data;
}

bool AUPlugin::loadState(NSData *data)
{
    if (!unit || !data.length) {
        return false;
    }

    NSError *error = nil;
    id state = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:nil
                                                           error:&error];
    if (![state isKindOfClass:[NSDictionary class]]) {
        logMessage("[Audio Unit] '%s' saved state is invalid: %s", pluginName.c_str(), describeError(error).c_str());
        return false;
    }

    @try {
        unit.fullStateForDocument = state;
    } @catch (NSException *exception) {
        logMessage("[Audio Unit] '%s' threw while restoring its state: %s", pluginName.c_str(),
                   exception.reason.UTF8String ?: "");
        return false;
    }
    return true;
}

bool AUPlugin::setSidechainEnabled(bool enabled)
{
    if (!sidechainBusChannels || enabled == sidechainEnabled) {
        return enabled == sidechainEnabled;
    }

    std::lock_guard<std::mutex> lock(renderMutex);
    AUAudioUnitBus *bus = unit.inputBusses[1];

    releaseResources();
    bus.enabled = enabled;
    sidechainEnabled = enabled;

    std::string error;
    if (allocate(error)) {
        return true;
    }

    logMessage("[Audio Unit] '%s' could not %s its sidechain input: %s", pluginName.c_str(),
               enabled ? "enable" : "disable", error.c_str());
    bus.enabled = !enabled;
    sidechainEnabled = !enabled;
    if (!allocate(error)) {
        logMessage("[Audio Unit] '%s' could not be re-initialized: %s", pluginName.c_str(), error.c_str());
    }
    return false;
}

double AUPlugin::latencySeconds() const
{
    return unit ? unit.latency : 0.0;
}

void AUPlugin::showEditor(const std::string &title)
{
    if (editorWindow) {
        [editorWindow makeKeyAndOrderFront:nil];
        return;
    }
    if (editorRequested || !unit) {
        return;
    }
    editorRequested = true;

    std::weak_ptr<AUPlugin> weak = shared_from_this();
    NSString *windowTitle = [NSString stringWithUTF8String:title.c_str()] ?: @"Audio Unit";
    AUAudioUnit *au = unit;

    void (^present)(AUViewControllerBase *) = ^(AUViewControllerBase *viewController) {
        dispatch_async(dispatch_get_main_queue(), ^{
            auto self = weak.lock();
            if (!self) {
                return;
            }
            self->editorRequested = false;

            NSViewController *controller = viewController;
            if (!controller) {
                AUGenericViewController *generic = [[AUGenericViewController alloc] init];
                generic.auAudioUnit = au;
                // The generic view has no intrinsic size and collapses to nothing without one.
                NSUInteger params = au.parameterTree.allParameters.count;
                CGFloat height = std::clamp<CGFloat>(110.0 + 62.0 * static_cast<CGFloat>((params + 1) / 2), 160.0,
                                                     720.0);  // two per row
                generic.preferredContentSize = NSMakeSize(520, height);
                controller = generic;
            }

            NSView *view = controller.view;
            NSSize size = controller.preferredContentSize;
            if (size.width < 1 || size.height < 1) {
                size = view.frame.size;
            }
            if (size.width < 1 || size.height < 1) {
                size = NSMakeSize(480, 320);
            }

            NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                      NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
            NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, size.width, size.height)
                                                           styleMask:style
                                                             backing:NSBackingStoreBuffered
                                                               defer:NO];
            window.releasedWhenClosed = NO;
            window.title = windowTitle;
            if ([controller isKindOfClass:[AUGenericViewController class]]) {
                // As a content view controller the generic view shrinks the window to its (empty) fitting size,
                // so host it in a plain container that the user can resize.
                NSView *container = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, size.width, size.height)];
                view.frame = container.bounds;
                view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                [container addSubview:view];
                window.contentView = container;
                window.contentMinSize = NSMakeSize(320, 120);
            } else {
                window.contentViewController = controller;
            }
            [window setContentSize:size];
            [window center];

            OBSAUEditorObserver *observer = [[OBSAUEditorObserver alloc] init];
            observer.window = window;
            observer.controller = controller;
            [controller addObserver:observer forKeyPath:@"preferredContentSize" options:0 context:nullptr];
            objc_setAssociatedObject(window, kEditorObserverKey, observer, OBJC_ASSOCIATION_RETAIN);

            self->editorWindow = window;
            self->editorController = controller;
            [window makeKeyAndOrderFront:nil];
        });
    };

    // Without a custom view the system hands back an empty 1x1 remote controller for out-of-process AUv2 units,
    // so go straight to the generic parameter editor.
    if (customView) {
        [au requestViewControllerWithCompletionHandler:present];
    } else {
        present(nil);
    }
}

void AUPlugin::hideEditor()
{
    [editorWindow orderOut:nil];
}

bool AUPlugin::isEditorVisible() const
{
    return editorWindow && editorWindow.visible;
}
