#pragma once
#include <functional>
#include <mmdeviceapi.h>
#include <string>
#include <vector>
#include <wrl/client.h>

namespace rocknroll::media {

struct AudioEndpointInfo {
    std::wstring id;
    std::wstring friendlyName;
    bool isDefaultCommunication = false;
    bool isBluetoothHfp = false;
};

/// WASAPI endpoint enumeration, IMMNotificationClient default-route recovery,
/// and process loopback capture (`AUDIOCLIENT_PROCESS_LOOPBACK_PARAMS` on Build 19041+).
class WasapiAudioBridge {
public:
    WasapiAudioBridge() = default;
    ~WasapiAudioBridge();

    bool Initialize(std::function<void()> onDefaultRouteChanged);
    void Shutdown();
    std::vector<AudioEndpointInfo> EnumerateEndpoints(EDataFlow flow) const;
    bool StartProcessLoopback(uint32_t targetProcessId, bool includeTree);
    void StopProcessLoopback();

private:
    Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator_;
    Microsoft::WRL::ComPtr<IMMNotificationClient> notificationClient_;
    std::function<void()> onRouteChanged_;
    bool loopbackActive_ = false;
};

}  // namespace rocknroll::media

extern "C" {
__declspec(dllexport) int __stdcall rnr_wasapi_enumerate_json(int flow, wchar_t* outBuf, int outBufChars);
__declspec(dllexport) int __stdcall rnr_wasapi_get_default_endpoint_id(int flow, wchar_t* outBuf, int outBufChars);
__declspec(dllexport) int __stdcall rnr_power_status(int* outPluggedIn, int* outBatteryPercent, int* outPowerSaver);
}
