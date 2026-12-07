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

#pragma once

#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

/* Hosts a single AUv2 or AUv3 effect through the AUAudioUnit API (AUv2 units are bridged by the system).
 *
 * Threading:
 * - create() instantiates and prepares the unit asynchronously and calls back on the main queue.
 * - process() is called from the audio thread. It never blocks: if the unit is being reconfigured it passes
 *   the audio through untouched.
 * - Editor functions must be called on the main thread.
 * - The remaining functions may be called from any non-audio thread. */
class AUPlugin : public std::enable_shared_from_this<AUPlugin>
{
      public:
    struct Config {
        AudioComponentDescription desc = {};
        std::string name;
        double sampleRate = 48000.0;
        uint32_t channels = 2;
        bool outOfProcess = true;
        bool sidechainEnabled = false;
        NSData *state = nil;
    };

    using CreateCallback = std::function<void(std::shared_ptr<AUPlugin> plugin, const std::string &error)>;
    using LogFunction = void (*)(const char *message);

    static void create(const Config &config, CreateCallback done);
    static void setLogFunction(LogFunction fn);

    ~AUPlugin();
    AUPlugin(const AUPlugin &) = delete;
    AUPlugin &operator=(const AUPlugin &) = delete;

    /* Processes `frames` frames of planar float audio in place. `sidechain` may be null. */
    void process(float *const *channels, uint32_t numChannels, uint32_t frames, const float *const *sidechain,
                 uint32_t numSidechainChannels, double sampleTime);

    NSData *saveState() const;
    bool loadState(NSData *state);

    bool hasSidechainBus() const
    {
        return sidechainBusChannels > 0;
    }
    bool isSidechainEnabled() const
    {
        return sidechainEnabled;
    }
    bool setSidechainEnabled(bool enabled);

    uint32_t pluginChannels() const
    {
        return channelsInPlugin;
    }
    bool isOutOfProcess() const
    {
        return outOfProcess;
    }
    bool isV3() const
    {
        return v3;
    }
    double latencySeconds() const;
    const std::string &name() const
    {
        return pluginName;
    }

    void showEditor(const std::string &title);
    void hideEditor();
    bool isEditorVisible() const;

      private:
    AUPlugin() = default;
    bool prepare(const Config &config, std::string &error);
    bool allocate(std::string &error);
    void releaseResources();

    AUAudioUnit *unit = nil;
    AURenderBlock renderBlock = nil;
    AURenderPullInputBlock pullInput = nil;

    std::string pluginName;
    double sampleRate = 48000.0;
    uint32_t hostChannels = 2;
    uint32_t channelsInPlugin = 2;
    uint32_t channelsIn = 2;
    uint32_t channelsOut = 2;
    uint32_t sidechainBusChannels = 0;
    bool sidechainEnabled = false;
    bool outOfProcess = true;
    bool v3 = false;
    bool customView = true;

    static constexpr uint32_t kMaxFrames = 4096;

    // Render state, only touched by the audio thread while renderMutex is held.
    std::mutex renderMutex;
    std::vector<float> inputBuffer;
    std::vector<float> outputBuffer;
    std::vector<float> sidechainBuffer;
    std::vector<float> silence;
    AudioBufferList *outputList = nullptr;
    std::atomic<uint32_t> renderErrors {0};

    // Editor, main thread only.
    NSWindow *editorWindow = nil;
    NSViewController *editorController = nil;
    bool editorRequested = false;
};
