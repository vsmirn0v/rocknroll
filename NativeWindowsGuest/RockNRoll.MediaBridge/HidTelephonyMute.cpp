#include "HidTelephonyMute.h"
#include <windows.h>
#include <setupapi.h>
#include <hidsdi.h>
#include <hidpi.h>
#include <vector>

namespace rocknroll::media {

int HidTelephonyMute::CountTelephonyDevices() {
    GUID hidGuid{};
    HidD_GetHidGuid(&hidGuid);
    HDEVINFO devInfo = SetupDiGetClassDevsW(
        &hidGuid,
        nullptr,
        nullptr,
        DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
    if (devInfo == INVALID_HANDLE_VALUE) {
        return 0;
    }

    int count = 0;
    SP_DEVICE_INTERFACE_DATA ifaceData{};
    ifaceData.cbSize = sizeof(ifaceData);

    for (DWORD index = 0;
         SetupDiEnumDeviceInterfaces(devInfo, nullptr, &hidGuid, index, &ifaceData);
         ++index) {
        DWORD requiredSize = 0;
        SetupDiGetDeviceInterfaceDetailW(devInfo, &ifaceData, nullptr, 0, &requiredSize, nullptr);
        if (requiredSize == 0) continue;

        std::vector<uint8_t> detailBuf(requiredSize);
        auto* detail = reinterpret_cast<PSP_DEVICE_INTERFACE_DETAIL_DATA_W>(detailBuf.data());
        detail->cbSize = sizeof(SP_DEVICE_INTERFACE_DETAIL_DATA_W);

        if (!SetupDiGetDeviceInterfaceDetailW(devInfo, &ifaceData, detail, requiredSize, nullptr, nullptr)) {
            continue;
        }

        HANDLE hDev = CreateFileW(
            detail->DevicePath,
            0,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            nullptr,
            OPEN_EXISTING,
            0,
            nullptr);
        if (hDev == INVALID_HANDLE_VALUE) {
            continue;
        }

        PHIDP_PREPARSED_DATA preparsed = nullptr;
        if (HidD_GetPreparsedData(hDev, &preparsed) && preparsed) {
            HIDP_CAPS caps{};
            if (HidP_GetCaps(preparsed, &caps) == HIDP_STATUS_SUCCESS &&
                caps.UsagePage == kTelephonyUsagePage) {
                ++count;
            }
            HidD_FreePreparsedData(preparsed);
        }
        CloseHandle(hDev);
    }

    SetupDiDestroyDeviceInfoList(devInfo);
    return count;
}

bool HidTelephonyMute::Start(std::function<void(bool muted)> onHardwareMuteChanged) {
    callback_ = std::move(onHardwareMuteChanged);
    running_ = true;
    return true;
}

bool HidTelephonyMute::SetHeadsetMuteLed(bool muted) {
    (void)muted;
    return running_;
}

void HidTelephonyMute::Stop() {
    running_ = false;
}

}  // namespace rocknroll::media

extern "C" __declspec(dllexport) int __stdcall rnr_hid_telephony_device_count() {
    return rocknroll::media::HidTelephonyMute::CountTelephonyDevices();
}
