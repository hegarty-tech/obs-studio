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

#include <obs-module.h>
#include <util/deque.h>
#include <util/platform.h>

#include <algorithm>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

OBS_DECLARE_MODULE()
OBS_MODULE_USE_DEFAULT_LOCALE("mac-audiounit", "en-US")

MODULE_EXPORT const char *obs_module_description(void)
{
    return "Audio Unit (AUv2 and AUv3) effect filter";
}

#define S_PLUGIN "au_id"
#define S_NAME "au_name"
#define S_STATE "au_state"
#define S_OUT_OF_PROCESS "au_out_of_process"
#define S_SIDECHAIN "sidechain_source"
#define S_EDITOR "au_editor"
#define S_STATUS "au_status"

#define T_(text) obs_module_text(text)

#define blogau(level, format, ...) blog(level, "[Audio Unit: '%s'] " format, obs_source_get_name(f->context), ##__VA_ARGS__)

// ---------------------------------------------------------------------------------------------------------------------
// Installed components

struct AUComponentInfo {
    std::string id;
    std::string display;
};

static std::string componentId(const AudioComponentDescription &desc)
{
    char buf[32];
    snprintf(buf, sizeof(buf), "%08X-%08X-%08X", static_cast<unsigned>(desc.componentType),
             static_cast<unsigned>(desc.componentSubType), static_cast<unsigned>(desc.componentManufacturer));
    return buf;
}

static bool parseComponentId(const std::string &id, AudioComponentDescription &desc)
{
    unsigned type, subType, manufacturer;
    if (sscanf(id.c_str(), "%8X-%8X-%8X", &type, &subType, &manufacturer) != 3) {
        return false;
    }
    desc = {};
    desc.componentType = type;
    desc.componentSubType = subType;
    desc.componentManufacturer = manufacturer;
    return true;
}

static std::vector<AUComponentInfo> installedEffects()
{
    std::vector<AUComponentInfo> result;

    @autoreleasepool {
        AVAudioUnitComponentManager *manager = [AVAudioUnitComponentManager sharedAudioUnitComponentManager];
        for (OSType type : {kAudioUnitType_Effect, kAudioUnitType_MusicEffect}) {
            AudioComponentDescription search = {};
            search.componentType = type;
            for (AVAudioUnitComponent *component in [manager componentsMatchingDescription:search]) {
                AudioComponentDescription desc = component.audioComponentDescription;
                std::string display =
                    std::string(component.manufacturerName.UTF8String ?: "") + ": " + (component.name.UTF8String ?: "");
                if (desc.componentFlags & kAudioComponentFlag_IsV3AudioUnit) {
                    display += " (AUv3)";
                }
                if (type == kAudioUnitType_MusicEffect) {
                    display += " (MIDI)";
                }
                // Category tags (Delay, Reverb, EQ...) when the unit declares any, so they can be searched for.
                // Generic tags that every effect would match are left out.
                std::string tags;
                for (NSString *tag in component.allTagNames) {
                    if (tag.length == 0 || [tag hasPrefix:@"_"] ||
                        [@[@"Effect", @"Effects", @"Music Effect", @"ARA"] containsObject:tag]) {
                        continue;
                    }
                    tags += (tags.empty() ? "" : ", ") + std::string(tag.UTF8String ?: "");
                }
                if (!tags.empty()) {
                    display += " [" + tags + "]";
                }
                result.push_back({componentId(desc), display});
            }
        }
    }

    std::sort(result.begin(), result.end(), [](const AUComponentInfo &a, const AUComponentInfo &b) {
        return strcasecmp(a.display.c_str(), b.display.c_str()) < 0;
    });
    return result;
}

static std::string componentName(const AudioComponentDescription &desc)
{
    AudioComponentDescription search = desc;
    AudioComponent component = AudioComponentFindNext(nullptr, &search);
    if (!component) {
        return {};
    }

    CFStringRef name = nullptr;
    if (AudioComponentCopyName(component, &name) != noErr || !name) {
        return {};
    }
    std::string result = [(__bridge NSString *) name UTF8String] ?: "";
    CFRelease(name);
    return result;
}

// ---------------------------------------------------------------------------------------------------------------------
// Filter

struct AUFilter {
    obs_source_t *context = nullptr;
    std::weak_ptr<AUFilter> self;
    std::shared_ptr<AUFilter> keepAlive;

    uint32_t channels = 2;
    double sampleRate = 48000.0;

    // Guarded by mutex
    std::mutex mutex;
    bool destroyed = false;
    std::string auId;
    std::string auName;
    std::string state;  // base64 of the plug-in's full state
    bool outOfProcess = true;
    uint64_t generation = 0;
    bool loading = false;
    std::string loadError;
    std::string sidechainName;
    obs_weak_source_t *sidechainWeak = nullptr;
    uint64_t sidechainCheckTime = 0;

    std::shared_ptr<AUPlugin> plugin;  // accessed with std::atomic_load/store

    // Audio thread
    double sampleTime = 0;
    std::vector<float> sidechainTemp;

    // Sidechain audio, guarded by sidechainMutex
    std::mutex sidechainMutex;
    struct deque sidechainBuffers[MAX_AV_PLANES] = {};
    std::atomic<bool> sidechainActive {false};
};

static NSData *decodeState(const std::string &state)
{
    if (state.empty()) {
        return nil;
    }
    NSString *string = [NSString stringWithUTF8String:state.c_str()];
    return string ? [[NSData alloc] initWithBase64EncodedString:string options:0] : nil;
}

static void sidechainCapture(void *data, obs_source_t *source, const struct audio_data *audio, bool muted)
{
    UNUSED_PARAMETER(source);
    auto *f = static_cast<AUFilter *>(data);
    if (!f->sidechainActive.load(std::memory_order_relaxed)) {
        return;
    }

    const size_t bytes = audio->frames * sizeof(float);
    const size_t maxBytes = static_cast<size_t>(f->sampleRate / 2) * sizeof(float);

    std::lock_guard<std::mutex> lock(f->sidechainMutex);
    for (uint32_t c = 0; c < f->channels; ++c) {
        if (muted || !audio->data[c]) {
            deque_push_back_zero(&f->sidechainBuffers[c], bytes);
        } else {
            deque_push_back(&f->sidechainBuffers[c], audio->data[c], bytes);
        }
        // Don't let the sidechain run ahead indefinitely if this filter stops pulling from it.
        if (f->sidechainBuffers[c].size > maxBytes) {
            deque_pop_front(&f->sidechainBuffers[c], nullptr, f->sidechainBuffers[c].size - maxBytes);
        }
    }
}

static void clearSidechainBuffers(AUFilter *f)
{
    std::lock_guard<std::mutex> lock(f->sidechainMutex);
    for (auto &buffer : f->sidechainBuffers) {
        deque_free(&buffer);
    }
}

static void detachSidechain(AUFilter *f)
{
    obs_weak_source_t *weak = nullptr;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        weak = f->sidechainWeak;
        f->sidechainWeak = nullptr;
    }
    f->sidechainActive.store(false, std::memory_order_relaxed);

    if (weak) {
        obs_source_t *source = obs_weak_source_get_source(weak);
        if (source) {
            obs_source_remove_audio_capture_callback(source, sidechainCapture, f);
            obs_source_release(source);
        }
        obs_weak_source_release(weak);
    }
    clearSidechainBuffers(f);
}

static void refreshProperties(AUFilter *f)
{
    obs_source_t *source = nullptr;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        if (!f->destroyed) {
            source = obs_source_get_ref(f->context);
        }
    }
    if (source) {
        obs_source_update_properties(source);
        obs_source_release(source);
    }
}

static void startLoad(AUFilter *f)
{
    AUPlugin::Config config;
    uint64_t generation;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        generation = ++f->generation;
        f->loadError.clear();
        f->loading = false;

        if (f->auId.empty()) {
            return;
        }
        if (!parseComponentId(f->auId, config.desc)) {
            f->loadError = "invalid plug-in identifier";
            return;
        }

        config.name = f->auName.empty() ? f->auId : f->auName;
        config.sampleRate = f->sampleRate;
        config.channels = f->channels;
        config.outOfProcess = f->outOfProcess;
        config.sidechainEnabled = !f->sidechainName.empty();
        config.state = decodeState(f->state);
        f->loading = true;
    }

    blogau(LOG_INFO, "loading '%s'%s", config.name.c_str(),
           config.outOfProcess ? " in a separate process" : " in process");

    std::weak_ptr<AUFilter> weak = f->self;
    AUPlugin::create(config, [weak, generation](std::shared_ptr<AUPlugin> plugin, const std::string &error) {
        auto f = weak.lock();
        if (!f) {
            return;
        }
        {
            std::lock_guard<std::mutex> lock(f->mutex);
            if (f->destroyed || generation != f->generation) {
                return;
            }
            f->loading = false;
            if (!plugin) {
                f->loadError = error;
            }
        }

        if (!plugin) {
            blog(LOG_WARNING, "[Audio Unit] failed to load: %s", error.c_str());
        } else {
            blog(LOG_INFO, "[Audio Unit] loaded '%s' (AUv%d, %s, %u channel(s), latency %.1f ms%s)",
                 plugin->name().c_str(), plugin->isV3() ? 3 : 2,
                 plugin->isOutOfProcess() ? "separate process" : "in process", plugin->pluginChannels(),
                 plugin->latencySeconds() * 1000.0, plugin->hasSidechainBus() ? ", sidechain input" : "");
            std::atomic_store(&f->plugin, plugin);
            f->sidechainActive.store(plugin->isSidechainEnabled(), std::memory_order_relaxed);
        }
        refreshProperties(f.get());
    });
}

static const char *auFilterName(void *)
{
    return T_("AudioUnit.Filter");
}

static void auFilterUpdate(void *data, obs_data_t *settings)
{
    auto *f = static_cast<AUFilter *>(data);

    std::string id = obs_data_get_string(settings, S_PLUGIN);
    const bool outOfProcess = obs_data_get_bool(settings, S_OUT_OF_PROCESS);
    std::string sidechain = obs_data_get_string(settings, S_SIDECHAIN);
    if (sidechain == "none") {
        sidechain.clear();
    }

    auto plugin = std::atomic_load(&f->plugin);
    bool reload = false;
    bool sidechainChanged = false;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        const bool pluginChanged = id != f->auId;
        const bool modeChanged = outOfProcess != f->outOfProcess;

        if (pluginChanged) {
            if (f->auId.empty() && !plugin) {
                // First load: restore the saved state.
                f->state = obs_data_get_string(settings, S_STATE);
            } else {
                // A different plug-in was picked: start from its defaults.
                f->state.clear();
                obs_data_set_string(settings, S_STATE, "");
            }

            AudioComponentDescription desc;
            std::string name = parseComponentId(id, desc) ? componentName(desc) : std::string();
            f->auName = name.empty() ? obs_data_get_string(settings, S_NAME) : name;
            obs_data_set_string(settings, S_NAME, f->auName.c_str());
        } else if (modeChanged && plugin) {
            // Carry the current settings over when switching between in process and out of process.
            NSData *state = plugin->saveState();
            if (state) {
                f->state = [state base64EncodedStringWithOptions:0].UTF8String;
            }
        }

        f->auId = id;
        f->outOfProcess = outOfProcess;
        reload = pluginChanged || modeChanged;

        if (sidechain != f->sidechainName) {
            f->sidechainName = sidechain;
            f->sidechainCheckTime = 0;
            sidechainChanged = true;
        }
    }

    if (sidechainChanged) {
        detachSidechain(f);
    }

    if (reload) {
        std::atomic_store(&f->plugin, std::shared_ptr<AUPlugin>());
        startLoad(f);
    } else if (sidechainChanged && plugin && plugin->hasSidechainBus()) {
        plugin->setSidechainEnabled(!sidechain.empty());
        f->sidechainActive.store(plugin->isSidechainEnabled(), std::memory_order_relaxed);
    }
}

static void *auFilterCreate(obs_data_t *settings, obs_source_t *source)
{
    auto f = std::make_shared<AUFilter>();
    f->self = f;
    f->keepAlive = f;
    f->context = source;

    audio_t *audio = obs_get_audio();
    f->channels = static_cast<uint32_t>(audio_output_get_channels(audio));
    f->sampleRate = static_cast<double>(audio_output_get_sample_rate(audio));
    f->outOfProcess = obs_data_get_bool(settings, S_OUT_OF_PROCESS);

    auFilterUpdate(f.get(), settings);
    return f.get();
}

static void auFilterDestroy(void *data)
{
    auto *f = static_cast<AUFilter *>(data);
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        f->destroyed = true;
        ++f->generation;
    }

    detachSidechain(f);
    std::atomic_store(&f->plugin, std::shared_ptr<AUPlugin>());

    // Freed once no pending callback holds a reference.
    std::shared_ptr<AUFilter> last = std::move(f->keepAlive);
}

static void auFilterSave(void *data, obs_data_t *settings)
{
    auto *f = static_cast<AUFilter *>(data);
    auto plugin = std::atomic_load(&f->plugin);

    std::lock_guard<std::mutex> lock(f->mutex);
    if (plugin) {
        NSData *state = plugin->saveState();
        if (state) {
            f->state = [state base64EncodedStringWithOptions:0].UTF8String;
        }
    }
    // While the plug-in is loading (or failed to load), keep the state it was loaded with.
    obs_data_set_string(settings, S_STATE, f->state.c_str());
    obs_data_set_string(settings, S_NAME, f->auName.c_str());
}

static void auFilterDefaults(obs_data_t *settings)
{
    obs_data_set_default_bool(settings, S_OUT_OF_PROCESS, true);
    obs_data_set_default_string(settings, S_SIDECHAIN, "none");
}

static struct obs_audio_data *auFilterAudio(void *data, struct obs_audio_data *audio)
{
    auto *f = static_cast<AUFilter *>(data);
    auto plugin = std::atomic_load(&f->plugin);
    if (!plugin || !audio->frames) {
        return audio;
    }

    float *channels[MAX_AV_PLANES] = {};
    uint32_t numChannels = 0;
    while (numChannels < f->channels && numChannels < MAX_AV_PLANES && audio->data[numChannels]) {
        channels[numChannels] = reinterpret_cast<float *>(audio->data[numChannels]);
        ++numChannels;
    }

    const float *sidechain[MAX_AV_PLANES] = {};
    uint32_t numSidechain = 0;
    if (plugin->isSidechainEnabled() && f->sidechainActive.load(std::memory_order_relaxed)) {
        const size_t bytes = audio->frames * sizeof(float);
        f->sidechainTemp.resize(static_cast<size_t>(audio->frames) * numChannels);

        std::lock_guard<std::mutex> lock(f->sidechainMutex);
        for (uint32_t c = 0; c < numChannels; ++c) {
            float *dst = f->sidechainTemp.data() + static_cast<size_t>(c) * audio->frames;
            struct deque *buffer = &f->sidechainBuffers[c];
            const size_t available = std::min(buffer->size, bytes);
            if (available) {
                deque_pop_front(buffer, dst, available);
            }
            if (available < bytes) {
                memset(reinterpret_cast<uint8_t *>(dst) + available, 0, bytes - available);
            }
            sidechain[c] = dst;
        }
        numSidechain = numChannels;
    }

    plugin->process(channels, numChannels, audio->frames, numSidechain ? sidechain : nullptr, numSidechain,
                    f->sampleTime);
    f->sampleTime += audio->frames;
    return audio;
}

static void auFilterTick(void *data, float seconds)
{
    UNUSED_PARAMETER(seconds);
    auto *f = static_cast<AUFilter *>(data);

    std::string name;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        if (f->sidechainName.empty()) {
            return;
        }

        if (f->sidechainWeak) {
            // Drop the reference if the source went away, so it is looked up again.
            obs_source_t *source = obs_weak_source_get_source(f->sidechainWeak);
            if (source) {
                obs_source_release(source);
                return;
            }
            obs_weak_source_release(f->sidechainWeak);
            f->sidechainWeak = nullptr;
        }

        const uint64_t now = os_gettime_ns();
        if (f->sidechainCheckTime && now - f->sidechainCheckTime < 3000000000ULL) {
            return;
        }
        f->sidechainCheckTime = now;
        name = f->sidechainName;
    }

    obs_source_t *source = obs_get_source_by_name(name.c_str());
    if (!source) {
        return;
    }
    if (source == obs_filter_get_parent(f->context)) {
        obs_source_release(source);
        return;
    }

    bool attach = false;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        if (!f->sidechainWeak && f->sidechainName == name) {
            f->sidechainWeak = obs_source_get_weak_source(source);
            attach = true;
        }
    }
    if (attach) {
        clearSidechainBuffers(f);
        obs_source_add_audio_capture_callback(source, sidechainCapture, f);
        auto plugin = std::atomic_load(&f->plugin);
        f->sidechainActive.store(plugin && plugin->isSidechainEnabled(), std::memory_order_relaxed);
        blogau(LOG_INFO, "sidechain source: '%s'", name.c_str());
    }
    obs_source_release(source);
}

// ---------------------------------------------------------------------------------------------------------------------
// Properties

static bool editorClicked(obs_properties_t *props, obs_property_t *property, void *data)
{
    UNUSED_PARAMETER(props);
    UNUSED_PARAMETER(property);
    auto *f = static_cast<AUFilter *>(data);
    auto plugin = std::atomic_load(&f->plugin);
    if (!plugin) {
        return false;
    }

    if (plugin->isEditorVisible()) {
        plugin->hideEditor();
    } else {
        obs_source_t *parent = obs_filter_get_parent(f->context);
        std::string title = plugin->name();
        if (parent) {
            title = std::string(obs_source_get_name(parent)) + " - " + title;
        }
        plugin->showEditor(title);
    }
    return false;
}

struct SidechainSourceList {
    obs_property_t *list;
    obs_source_t *parent;
};

static bool addSidechainSource(void *data, obs_source_t *source)
{
    auto *info = static_cast<SidechainSourceList *>(data);
    if (source == info->parent || !(obs_source_get_output_flags(source) & OBS_SOURCE_AUDIO)) {
        return true;
    }
    const char *name = obs_source_get_name(source);
    obs_property_list_add_string(info->list, name, name);
    return true;
}

static obs_properties_t *auFilterProperties(void *data)
{
    auto *f = static_cast<AUFilter *>(data);
    auto plugin = std::atomic_load(&f->plugin);

    std::string id, name, error, sidechainName;
    bool loading;
    {
        std::lock_guard<std::mutex> lock(f->mutex);
        id = f->auId;
        name = f->auName;
        error = f->loadError;
        loading = f->loading;
        sidechainName = f->sidechainName;
    }

    obs_properties_t *props = obs_properties_create();

    obs_property_t *list =
        obs_properties_add_list(props, S_PLUGIN, T_("AudioUnit.Plugin"), OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(list, T_("AudioUnit.Select"), "");
    bool found = id.empty();
    for (const auto &component : installedEffects()) {
        obs_property_list_add_string(list, component.display.c_str(), component.id.c_str());
        found = found || component.id == id;
    }
    if (!found) {
        std::string missing = (name.empty() ? id : name) + " " + T_("AudioUnit.NotInstalled");
        obs_property_list_add_string(list, missing.c_str(), id.c_str());
    }

    obs_property_t *editor = obs_properties_add_button2(props, S_EDITOR, T_("AudioUnit.Editor"), editorClicked, f);
    obs_property_set_visible(editor, plugin != nullptr);

    obs_properties_add_bool(props, S_OUT_OF_PROCESS, T_("AudioUnit.OutOfProcess"));

    obs_property_t *sidechain = obs_properties_add_list(props, S_SIDECHAIN, T_("AudioUnit.SidechainSource"),
                                                        OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
    obs_property_list_add_string(sidechain, T_("AudioUnit.None"), "none");
    SidechainSourceList sources = {sidechain, obs_filter_get_parent(f->context)};
    obs_enum_sources(addSidechainSource, &sources);
    if (!sidechainName.empty() && obs_property_list_item_count(sidechain) > 0) {
        bool listed = false;
        for (size_t i = 0; i < obs_property_list_item_count(sidechain); ++i) {
            listed = listed || sidechainName == obs_property_list_item_string(sidechain, i);
        }
        if (!listed) {
            obs_property_list_add_string(sidechain, sidechainName.c_str(), sidechainName.c_str());
        }
    }
    obs_property_set_visible(sidechain, plugin && plugin->hasSidechainBus());

    std::string status;
    enum obs_text_info_type statusType = OBS_TEXT_INFO_NORMAL;
    if (loading) {
        status = T_("AudioUnit.Loading");
    } else if (!error.empty()) {
        status = std::string(T_("AudioUnit.Failed")) + "\n" + error;
        statusType = OBS_TEXT_INFO_ERROR;
    } else if (plugin) {
        char buf[256];
        snprintf(buf, sizeof(buf), T_("AudioUnit.Status"), plugin->isV3() ? 3 : 2,
                 plugin->isOutOfProcess() ? T_("AudioUnit.Status.OutOfProcess") : T_("AudioUnit.Status.InProcess"),
                 plugin->pluginChannels(), plugin->latencySeconds() * 1000.0);
        status = buf;
        if (plugin->pluginChannels() < f->channels) {
            status += "\n";
            status += T_("AudioUnit.Status.PartialChannels");
        }
    }
    if (!status.empty()) {
        obs_property_t *info = obs_properties_add_text(props, S_STATUS, status.c_str(), OBS_TEXT_INFO);
        obs_property_text_set_info_type(info, statusType);
    }

    return props;
}

// ---------------------------------------------------------------------------------------------------------------------
// Module

static void logFromPlugin(const char *message)
{
    blog(LOG_INFO, "%s", message);
}

bool obs_module_load(void)
{
    AUPlugin::setLogFunction(logFromPlugin);

    struct obs_source_info info = {};
    info.id = "audio_unit_filter";
    info.type = OBS_SOURCE_TYPE_FILTER;
    info.output_flags = OBS_SOURCE_AUDIO;
    info.get_name = auFilterName;
    info.create = auFilterCreate;
    info.destroy = auFilterDestroy;
    info.update = auFilterUpdate;
    info.save = auFilterSave;
    info.get_defaults = auFilterDefaults;
    info.get_properties = auFilterProperties;
    info.filter_audio = auFilterAudio;
    info.video_tick = auFilterTick;
    obs_register_source(&info);
    return true;
}
