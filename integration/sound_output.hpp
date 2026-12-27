// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <windows.h>
#include <SDL_audio.h>
#include <SDL.h>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace qr {

// Desktop owner thread only, including construction, polling and destruction.
// The host keeps its verified, dedicated SDL module loaded for this lifetime.
// Device labels stay local. Never forward a driver error or a label to a log.
class SoundOutput {
    using Clock = std::chrono::steady_clock;
    static constexpr int rate = 48000;

    [[noreturn]] static void fail() { throw std::runtime_error("SOUND_OUTPUT"); }

    template<class T>
    static T resolve(HMODULE module, const char *symbol) {
        if (!module) fail();
        const auto address = GetProcAddress(module, symbol);
        if (!address) fail();
        T fn;
        static_assert(sizeof fn == sizeof address);
        std::memcpy(&fn, &address, sizeof fn);
        return fn;
    }

    const HMODULE module_;
    static constexpr int output = 0; // SDL playback, never capture.
    decltype(&SDL_QuitSubSystem) quit_ = resolve<decltype(quit_)>(module_, "SDL_QuitSubSystem");
    decltype(&SDL_GetNumAudioDevices) count_ = resolve<decltype(count_)>(module_, "SDL_GetNumAudioDevices");
    decltype(&SDL_GetAudioDeviceName) name_ = resolve<decltype(name_)>(module_, "SDL_GetAudioDeviceName");
    decltype(&SDL_OpenAudioDevice) open_ = resolve<decltype(open_)>(module_, "SDL_OpenAudioDevice");
    decltype(&SDL_CloseAudioDevice) close_ = resolve<decltype(close_)>(module_, "SDL_CloseAudioDevice");
    decltype(&SDL_QueueAudio) queue_ = resolve<decltype(queue_)>(module_, "SDL_QueueAudio");
    decltype(&SDL_GetQueuedAudioSize) queued_ = resolve<decltype(queued_)>(module_, "SDL_GetQueuedAudioSize");
    decltype(&SDL_PauseAudioDevice) pause_ = resolve<decltype(pause_)>(module_, "SDL_PauseAudioDevice");
    decltype(&SDL_GetAudioDeviceStatus) status_ = resolve<decltype(status_)>(module_, "SDL_GetAudioDeviceStatus");
    SDL_AudioDeviceID device_ = 0;
    Clock::time_point deadline_{};

public:
    explicit SoundOutput(HMODULE module) : module_(module) {
        const auto ready = resolve<decltype(&SDL_SetMainReady)>(module, "SDL_SetMainReady");
        const auto hint = resolve<decltype(&SDL_SetHintWithPriority)>(module, "SDL_SetHintWithPriority");
        const auto init = resolve<decltype(&SDL_InitSubSystem)>(module, "SDL_InitSubSystem");
        ready();
        // Audio can initialize SDL events internally. The host owns signals.
        if (!hint(SDL_HINT_NO_SIGNAL_HANDLERS, "1", SDL_HINT_OVERRIDE) || init(SDL_INIT_AUDIO) != 0)
            fail();
    }

    SoundOutput(const SoundOutput &) = delete;
    SoundOutput &operator=(const SoundOutput &) = delete;

    ~SoundOutput() {
        stop();
        quit_(SDL_INIT_AUDIO);
    }

    std::vector<std::string> devices() const {
        const int count = count_(output);
        if (count < 0 || count > 256) fail();
        std::vector<std::string> names;
        for (int i = 0; i < count; ++i) {
            const char *raw = name_(i, output);
            if (!raw || !*raw) fail();
            std::string label(raw);
            if (label.size() > 1024 ||
                !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, raw, -1, nullptr, 0) ||
                std::any_of(label.begin(), label.end(), [](unsigned char c) { return c < 32 || c == 127; }) ||
                std::find(names.begin(), names.end(), label) != names.end()) fail();
            names.push_back(label);
        }
        return names;
    }

    // Interleaved signed 16-bit stereo. Each 250 ms pulse has a smooth
    // raised-cosine envelope, followed by 100 ms of silence for separation
    // and device drain. Maximum peak is 2048 at 100 percent.
    static std::vector<int16_t> samples(int percent) {
        if (percent < 1 || percent > 100) fail();
        constexpr int pulse = rate / 4, slot = pulse + rate / 10;
        constexpr double pi = 3.141592653589793;
        std::vector<int16_t> pcm(4 * slot);
        for (int i = 0; i < pulse; ++i) {
            const double fade = std::sin(pi * i / (pulse - 1));
            const double wave = std::sin(2 * pi * 500 * i / rate);
            const auto value = static_cast<int16_t>(std::lround(2048 * percent / 100.0 * fade * fade * wave));
            pcm[2 * i] = value;
            pcm[2 * (slot + i) + 1] = value;
        }
        return pcm;
    }

    void test(const std::string &name, int percent) {
        stop();
        const auto pcm = samples(percent);
        if (!name.empty()) {
            const auto names = devices();
            if (std::find(names.begin(), names.end(), name) == names.end()) fail();
        }
        SDL_AudioSpec desired{};
        desired.freq = rate;
        desired.channels = 2;
        desired.format = AUDIO_S16SYS;
        desired.samples = 512;
        // Open paused, require SDL to preserve the application PCM format,
        // and queue a copy before allowing playback. No borrowed callback data.
        device_ = open_(name.empty() ? nullptr : name.c_str(), output, &desired, nullptr, 0);
        if (!device_) fail();
        if (queue_(device_, pcm.data(), static_cast<Uint32>(pcm.size() * sizeof(int16_t))) != 0) {
            stop();
            fail();
        }
        deadline_ = Clock::now() + std::chrono::seconds(3);
        pause_(device_, 0);
    }

    void stop() noexcept {
        if (!device_) return;
        pause_(device_, 1);
        close_(device_);
        device_ = 0;
    }

    // Poll each desktop frame. Queue drain includes the silent tail.
    bool playing() {
        if (!device_) return false;
        const auto bytes = queued_(device_);
        if (status_(device_) != SDL_AUDIO_PLAYING || (bytes && Clock::now() >= deadline_)) {
            stop();
            fail();
        }
        if (bytes) return true;
        stop();
        return false;
    }
};

} // namespace qr
