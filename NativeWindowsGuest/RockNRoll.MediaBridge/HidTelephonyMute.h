#pragma once
#include <cstdint>
#include <functional>

namespace rocknroll::media {

/// HID Telephony Usage Page (0x0B) hardware headset mute button and LED sync.
class HidTelephonyMute {
public:
    static constexpr uint16_t kTelephonyUsagePage = 0x0B;
    static constexpr uint16_t kPhoneMuteUsageId = 0x2F;
    static constexpr uint16_t kMuteLedUsageId = 0x09;

    HidTelephonyMute() = default;
    ~HidTelephonyMute() = default;

    bool Start(std::function<void(bool muted)> onHardwareMuteChanged);
    bool SetHeadsetMuteLed(bool muted);
    void Stop();
    static int CountTelephonyDevices();

private:
    std::function<void(bool)> callback_;
    bool running_ = false;
};

}  // namespace rocknroll::media

extern "C" {
__declspec(dllexport) int __stdcall rnr_hid_telephony_device_count();
__declspec(dllexport) int __stdcall rnr_hid_telephony_set_mute_led(int muted);
}
