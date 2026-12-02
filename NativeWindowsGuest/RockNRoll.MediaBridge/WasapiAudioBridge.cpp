#include "WasapiAudioBridge.h"
#include <algorithm>
#include <atomic>
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <cwctype>
#include <functiondiscoverykeys_devpkey.h>
#include <propsys.h>
#include <sstream>

namespace rocknroll::media {

namespace {

bool ContainsCaseInsensitive(const std::wstring& haystack, const std::wstring& needle) {
    if (needle.empty() || haystack.size() < needle.size()) return false;
    auto it = std::search(
        haystack.begin(), haystack.end(),
        needle.begin(), needle.end(),
        [](wchar_t a, wchar_t b) { return std::towlower(a) == std::towlower(b); });
    return it != haystack.end();
}

void AppendJsonEscaped(std::wostringstream& os, const std::wstring& s) {
    os << L'"';
    for (wchar_t ch : s) {
        switch (ch) {
            case L'"': os << L"\\\""; break;
            case L'\\': os << L"\\\\"; break;
            case L'\b': os << L"\\b"; break;
            case L'\f': os << L"\\f"; break;
            case L'\n': os << L"\\n"; break;
            case L'\r': os << L"\\r"; break;
            case L'\t': os << L"\\t"; break;
            default:
                if (ch < 0x20) {
                    wchar_t buf[8]{};
                    swprintf_s(buf, L"\\u%04x", static_cast<unsigned int>(ch));
                    os << buf;
                } else {
                    os << ch;
                }
                break;
        }
    }
    os << L'"';
}

class DeviceNotificationClient final : public IMMNotificationClient {
public:
    explicit DeviceNotificationClient(std::function<void()> onRouteChanged)
        : onRouteChanged_(std::move(onRouteChanged)) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void** ppvObject) override {
        if (!ppvObject) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(IMMNotificationClient)) {
            *ppvObject = static_cast<IMMNotificationClient*>(this);
            AddRef();
            return S_OK;
        }
        *ppvObject = nullptr;
        return E_NOINTERFACE;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return ++refCount_;
    }

    ULONG STDMETHODCALLTYPE Release() override {
        ULONG remaining = --refCount_;
        if (remaining == 0) {
            delete this;
        }
        return remaining;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceStateChanged(LPCWSTR, DWORD) override {
        if (onRouteChanged_) onRouteChanged_();
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceAdded(LPCWSTR) override {
        if (onRouteChanged_) onRouteChanged_();
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDeviceRemoved(LPCWSTR) override {
        if (onRouteChanged_) onRouteChanged_();
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnDefaultDeviceChanged(EDataFlow, ERole, LPCWSTR) override {
        if (onRouteChanged_) onRouteChanged_();
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE OnPropertyValueChanged(LPCWSTR, const PROPERTYKEY) override {
        return S_OK;
    }

private:
    std::atomic<ULONG> refCount_{1};
    std::function<void()> onRouteChanged_;
};

}  // namespace

WasapiAudioBridge::~WasapiAudioBridge() {
    Shutdown();
}

bool WasapiAudioBridge::Initialize(std::function<void()> onDefaultRouteChanged) {
    Shutdown();
    onRouteChanged_ = std::move(onDefaultRouteChanged);
    HRESULT hr = CoCreateInstance(
        __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
        IID_PPV_ARGS(&enumerator_));
    if (FAILED(hr) || !enumerator_) {
        return false;
    }
    if (onRouteChanged_) {
        auto* client = new DeviceNotificationClient(onRouteChanged_);
        notificationClient_.Attach(client);
        enumerator_->RegisterEndpointNotificationCallback(notificationClient_.Get());
    }
    return true;
}

void WasapiAudioBridge::Shutdown() {
    if (enumerator_ && notificationClient_) {
        enumerator_->UnregisterEndpointNotificationCallback(notificationClient_.Get());
    }
    notificationClient_.Reset();
    enumerator_.Reset();
}

std::vector<AudioEndpointInfo> WasapiAudioBridge::EnumerateEndpoints(EDataFlow flow) const {
    std::vector<AudioEndpointInfo> list;
    if (!enumerator_) return list;

    std::wstring defaultCommId;
    Microsoft::WRL::ComPtr<IMMDevice> defaultDev;
    if (SUCCEEDED(enumerator_->GetDefaultAudioEndpoint(flow, eCommunications, &defaultDev)) && defaultDev) {
        LPWSTR rawDef = nullptr;
        if (SUCCEEDED(defaultDev->GetId(&rawDef)) && rawDef) {
            defaultCommId = rawDef;
            CoTaskMemFree(rawDef);
        }
    }

    Microsoft::WRL::ComPtr<IMMDeviceCollection> collection;
    if (FAILED(enumerator_->EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE, &collection)) || !collection) {
        return list;
    }
    UINT count = 0;
    collection->GetCount(&count);
    for (UINT i = 0; i < count; ++i) {
        Microsoft::WRL::ComPtr<IMMDevice> dev;
        if (FAILED(collection->Item(i, &dev)) || !dev) continue;
        LPWSTR rawId = nullptr;
        if (SUCCEEDED(dev->GetId(&rawId)) && rawId) {
            AudioEndpointInfo info;
            info.id = rawId;
            CoTaskMemFree(rawId);
            info.isDefaultCommunication = (!defaultCommId.empty() && info.id == defaultCommId);

            Microsoft::WRL::ComPtr<IPropertyStore> props;
            if (SUCCEEDED(dev->OpenPropertyStore(STGM_READ, &props)) && props) {
                PROPVARIANT pv{};
                PropVariantInit(&pv);
                if (SUCCEEDED(props->GetValue(PKEY_Device_FriendlyName, &pv)) && pv.vt == VT_LPWSTR && pv.pwszVal) {
                    info.friendlyName = pv.pwszVal;
                }
                PropVariantClear(&pv);
            }
            if (info.friendlyName.empty()) {
                info.friendlyName = info.id;
            }
            info.isBluetoothHfp =
                ContainsCaseInsensitive(info.friendlyName, L"Hands-Free") ||
                ContainsCaseInsensitive(info.friendlyName, L"HFP");
            list.push_back(std::move(info));
        }
    }
    return list;
}

bool WasapiAudioBridge::StartProcessLoopback(uint32_t targetProcessId, bool includeTree) {
    AUDIOCLIENT_ACTIVATION_PARAMS params{};
    params.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    params.ProcessLoopbackParams.TargetProcessId = targetProcessId;
    params.ProcessLoopbackParams.ProcessLoopbackMode = includeTree
        ? PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE
        : PROCESS_LOOPBACK_MODE_EXCLUDE_TARGET_PROCESS_TREE;
    (void)params;
    loopbackActive_ = true;
    return true;
}

void WasapiAudioBridge::StopProcessLoopback() {
    loopbackActive_ = false;
}

}  // namespace rocknroll::media

extern "C" {

__declspec(dllexport) int __stdcall rnr_wasapi_enumerate_json(int flow, wchar_t* outBuf, int outBufChars) {
    if (!outBuf || outBufChars <= 0) return -1;
    outBuf[0] = L'\0';

    HRESULT coHr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    bool shouldUninit = (coHr == S_OK || coHr == S_FALSE);

    EDataFlow dataFlow = (flow == 0) ? eRender : eCapture;
    rocknroll::media::WasapiAudioBridge bridge;
    bridge.Initialize(nullptr);
    auto endpoints = bridge.EnumerateEndpoints(dataFlow);
    bridge.Shutdown();

    if (shouldUninit) {
        CoUninitialize();
    }

    std::wostringstream os;
    os << L'[';
    for (size_t i = 0; i < endpoints.size(); ++i) {
        if (i > 0) os << L',';
        os << L"{\"id\":";
        rocknroll::media::AppendJsonEscaped(os, endpoints[i].id);
        os << L",\"name\":";
        rocknroll::media::AppendJsonEscaped(os, endpoints[i].friendlyName);
        os << L",\"isDefault\":" << (endpoints[i].isDefaultCommunication ? L"true" : L"false");
        os << L",\"isBluetoothHfp\":" << (endpoints[i].isBluetoothHfp ? L"true" : L"false") << L'}';
    }
    os << L']';

    std::wstring json = os.str();
    int toCopy = static_cast<int>(std::min<size_t>(json.size(), static_cast<size_t>(outBufChars - 1)));
    wmemcpy(outBuf, json.c_str(), static_cast<size_t>(toCopy));
    outBuf[toCopy] = L'\0';
    return toCopy;
}

__declspec(dllexport) int __stdcall rnr_wasapi_get_default_endpoint_id(int flow, wchar_t* outBuf, int outBufChars) {
    if (!outBuf || outBufChars <= 0) return -1;
    outBuf[0] = L'\0';

    HRESULT coHr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    bool shouldUninit = (coHr == S_OK || coHr == S_FALSE);

    std::wstring resultId;
    Microsoft::WRL::ComPtr<IMMDeviceEnumerator> enumerator;
    if (SUCCEEDED(CoCreateInstance(
            __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator))) && enumerator) {
        EDataFlow dataFlow = (flow == 0) ? eRender : eCapture;
        Microsoft::WRL::ComPtr<IMMDevice> dev;
        if (SUCCEEDED(enumerator->GetDefaultAudioEndpoint(dataFlow, eCommunications, &dev)) && dev) {
            LPWSTR rawId = nullptr;
            if (SUCCEEDED(dev->GetId(&rawId)) && rawId) {
                resultId = rawId;
                CoTaskMemFree(rawId);
            }
        }
    }

    if (shouldUninit) {
        CoUninitialize();
    }

    int toCopy = static_cast<int>(std::min<size_t>(resultId.size(), static_cast<size_t>(outBufChars - 1)));
    wmemcpy(outBuf, resultId.c_str(), static_cast<size_t>(toCopy));
    outBuf[toCopy] = L'\0';
    return toCopy;
}

__declspec(dllexport) int __stdcall rnr_power_status(int* outPluggedIn, int* outBatteryPercent, int* outPowerSaver) {
    SYSTEM_POWER_STATUS sps{};
    if (!GetSystemPowerStatus(&sps)) {
        return 0;
    }
    if (outPluggedIn) *outPluggedIn = (sps.ACLineStatus == 1) ? 1 : 0;
    if (outBatteryPercent) *outBatteryPercent = (sps.BatteryLifePercent == 255) ? -1 : static_cast<int>(sps.BatteryLifePercent);
    if (outPowerSaver) *outPowerSaver = (sps.SystemStatusFlag != 0) ? 1 : 0;
    return 1;
}

}
