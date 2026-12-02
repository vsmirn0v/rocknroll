#include "MediaFoundationCamera.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <mferror.h>
#include <sstream>

namespace rocknroll::media {

namespace {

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

inline uint8_t ClampU8(int v) {
    return static_cast<uint8_t>((std::clamp)(v, 0, 255));
}

void Nv12ToI420(
    const uint8_t* src,
    uint32_t width,
    uint32_t height,
    uint32_t srcStride,
    uint8_t* yOut,
    uint8_t* uOut,
    uint8_t* vOut) {
    for (uint32_t row = 0; row < height; ++row) {
        std::memcpy(
            yOut + static_cast<size_t>(row) * width,
            src + static_cast<size_t>(row) * srcStride,
            width);
    }
    const uint8_t* uvSrc = src + static_cast<size_t>(height) * srcStride;
    const uint32_t halfW = width / 2;
    const uint32_t halfH = height / 2;
    for (uint32_t row = 0; row < halfH; ++row) {
        const uint8_t* s = uvSrc + static_cast<size_t>(row) * srcStride;
        uint8_t* uDst = uOut + static_cast<size_t>(row) * halfW;
        uint8_t* vDst = vOut + static_cast<size_t>(row) * halfW;
        for (uint32_t col = 0; col < halfW; ++col) {
            uDst[col] = s[col * 2 + 0];
            vDst[col] = s[col * 2 + 1];
        }
    }
}

void Yuy2ToI420(
    const uint8_t* src,
    uint32_t width,
    uint32_t height,
    uint32_t srcStride,
    uint8_t* yOut,
    uint8_t* uOut,
    uint8_t* vOut) {
    const uint32_t halfW = width / 2;
    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t* s = src + static_cast<size_t>(row) * srcStride;
        uint8_t* yDst = yOut + static_cast<size_t>(row) * width;
        for (uint32_t col = 0; col < halfW; ++col) {
            yDst[col * 2 + 0] = s[col * 4 + 0];
            yDst[col * 2 + 1] = s[col * 4 + 2];
        }
    }
    for (uint32_t row = 0; row + 1 < height; row += 2) {
        const uint8_t* r0 = src + static_cast<size_t>(row) * srcStride;
        const uint8_t* r1 = src + static_cast<size_t>(row + 1) * srcStride;
        uint8_t* uDst = uOut + static_cast<size_t>(row / 2) * halfW;
        uint8_t* vDst = vOut + static_cast<size_t>(row / 2) * halfW;
        for (uint32_t col = 0; col < halfW; ++col) {
            uDst[col] = static_cast<uint8_t>((static_cast<int>(r0[col * 4 + 1]) + r1[col * 4 + 1] + 1) >> 1);
            vDst[col] = static_cast<uint8_t>((static_cast<int>(r0[col * 4 + 3]) + r1[col * 4 + 3] + 1) >> 1);
        }
    }
}

void Rgb32ToI420Bt709(
    const uint8_t* src,
    uint32_t width,
    uint32_t height,
    int32_t stride,
    uint8_t* yOut,
    uint8_t* uOut,
    uint8_t* vOut) {
    const uint32_t absStride = stride < 0 ? static_cast<uint32_t>(-stride) : static_cast<uint32_t>(stride);
    const uint32_t halfW = width / 2;
    auto rowPtr = [&](uint32_t r) -> const uint8_t* {
        uint32_t srcRow = stride < 0 ? (height - 1 - r) : r;
        return src + static_cast<size_t>(srcRow) * absStride;
    };
    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t* s = rowPtr(row);
        uint8_t* yDst = yOut + static_cast<size_t>(row) * width;
        for (uint32_t col = 0; col < width; ++col) {
            int b = s[col * 4 + 0];
            int g = s[col * 4 + 1];
            int r = s[col * 4 + 2];
            yDst[col] = ClampU8(((54 * r + 183 * g + 18 * b + 128) >> 8) + 16);
        }
    }
    for (uint32_t row = 0; row + 1 < height; row += 2) {
        const uint8_t* r0 = rowPtr(row);
        const uint8_t* r1 = rowPtr(row + 1);
        uint8_t* uDst = uOut + static_cast<size_t>(row / 2) * halfW;
        uint8_t* vDst = vOut + static_cast<size_t>(row / 2) * halfW;
        for (uint32_t col = 0; col + 1 < width; col += 2) {
            size_t c0 = static_cast<size_t>(col) * 4;
            size_t c1 = c0 + 4;
            int b = (r0[c0 + 0] + r0[c1 + 0] + r1[c0 + 0] + r1[c1 + 0] + 2) >> 2;
            int g = (r0[c0 + 1] + r0[c1 + 1] + r1[c0 + 1] + r1[c1 + 1] + 2) >> 2;
            int r = (r0[c0 + 2] + r0[c1 + 2] + r1[c0 + 2] + r1[c1 + 2] + 2) >> 2;
            uDst[col / 2] = ClampU8(((-29 * r - 99 * g + 128 * b + 128) >> 8) + 128);
            vDst[col / 2] = ClampU8(((128 * r - 116 * g - 12 * b + 128) >> 8) + 128);
        }
    }
}

}  // namespace

MediaFoundationCamera::~MediaFoundationCamera() {
    Close();
}

std::vector<CameraDeviceInfo> MediaFoundationCamera::EnumerateDevices() {
    std::vector<CameraDeviceInfo> out;
    HRESULT coHr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    bool shouldUninit = (coHr == S_OK || coHr == S_FALSE);

    bool mfOk = SUCCEEDED(MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET));
    if (mfOk) {
        Microsoft::WRL::ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(MFCreateAttributes(&attrs, 1)) && attrs) {
            if (SUCCEEDED(attrs->SetGUID(
                    MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                    MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID))) {
                IMFActivate** devices = nullptr;
                UINT32 count = 0;
                if (SUCCEEDED(MFEnumDeviceSources(attrs.Get(), &devices, &count)) && devices) {
                    for (UINT32 i = 0; i < count; ++i) {
                        if (!devices[i]) continue;
                        CameraDeviceInfo info;
                        LPWSTR rawLink = nullptr;
                        UINT32 linkLen = 0;
                        if (SUCCEEDED(devices[i]->GetAllocatedString(
                                MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK,
                                &rawLink,
                                &linkLen)) && rawLink) {
                            info.id = rawLink;
                            CoTaskMemFree(rawLink);
                        }
                        LPWSTR rawName = nullptr;
                        UINT32 nameLen = 0;
                        if (SUCCEEDED(devices[i]->GetAllocatedString(
                                MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME,
                                &rawName,
                                &nameLen)) && rawName) {
                            info.name = rawName;
                            CoTaskMemFree(rawName);
                        }
                        if (info.name.empty()) {
                            info.name = info.id.empty() ? L"Camera" : info.id;
                        }
                        if (!info.id.empty()) {
                            out.push_back(std::move(info));
                        }
                        devices[i]->Release();
                    }
                    CoTaskMemFree(devices);
                }
            }
        }
        MFShutdown();
    }

    if (shouldUninit) {
        CoUninitialize();
    }
    return out;
}

bool MediaFoundationCamera::Open(const wchar_t* symbolicLinkOrNull) {
    std::lock_guard<std::mutex> lock(mutex_);
    Close();

    if (FAILED(MFStartup(MF_VERSION, MFSTARTUP_NOSOCKET))) {
        return false;
    }
    mfStarted_ = true;

    Microsoft::WRL::ComPtr<IMFAttributes> attrs;
    if (FAILED(MFCreateAttributes(&attrs, 2)) || !attrs) {
        Close();
        return false;
    }
    attrs->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);

    Microsoft::WRL::ComPtr<IMFMediaSource> mediaSource;
    if (symbolicLinkOrNull && symbolicLinkOrNull[0] != L'\0') {
        attrs->SetString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, symbolicLinkOrNull);
        if (FAILED(MFCreateDeviceSource(attrs.Get(), &mediaSource))) {
            Close();
            return false;
        }
    } else {
        IMFActivate** devices = nullptr;
        UINT32 count = 0;
        if (FAILED(MFEnumDeviceSources(attrs.Get(), &devices, &count)) || !devices || count == 0) {
            if (devices) CoTaskMemFree(devices);
            Close();
            return false;
        }
        HRESULT actHr = devices[0]->ActivateObject(IID_PPV_ARGS(&mediaSource));
        for (UINT32 i = 0; i < count; ++i) {
            if (devices[i]) devices[i]->Release();
        }
        CoTaskMemFree(devices);
        if (FAILED(actHr) || !mediaSource) {
            Close();
            return false;
        }
    }

    Microsoft::WRL::ComPtr<IMFAttributes> readerAttrs;
    MFCreateAttributes(&readerAttrs, 1);
    if (readerAttrs) {
        readerAttrs->SetUINT32(MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
    }
    if (FAILED(MFCreateSourceReaderFromMediaSource(mediaSource.Get(), readerAttrs.Get(), &reader_)) || !reader_) {
        Close();
        return false;
    }

    const GUID candidates[] = {MFVideoFormat_NV12, MFVideoFormat_YUY2, MFVideoFormat_RGB32};
    const PixelFormatKind kinds[] = {PixelFormatKind::Nv12, PixelFormatKind::Yuy2, PixelFormatKind::Rgb32};
    bool configured = false;
    for (size_t i = 0; i < 3; ++i) {
        Microsoft::WRL::ComPtr<IMFMediaType> reqType;
        if (FAILED(MFCreateMediaType(&reqType)) || !reqType) continue;
        reqType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
        reqType->SetGUID(MF_MT_SUBTYPE, candidates[i]);
        if (SUCCEEDED(reader_->SetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM), nullptr, reqType.Get()))) {
            formatKind_ = kinds[i];
            configured = true;
            break;
        }
    }

    Microsoft::WRL::ComPtr<IMFMediaType> curType;
    if (!configured || FAILED(reader_->GetCurrentMediaType(static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM), &curType)) || !curType) {
        Close();
        return false;
    }

    UINT32 w = 0;
    UINT32 h = 0;
    if (FAILED(MFGetAttributeSize(curType.Get(), MF_MT_FRAME_SIZE, &w, &h)) || w < 2 || h < 2) {
        Close();
        return false;
    }
    width_ = w & ~1u;
    height_ = h & ~1u;

    UINT32 strideU32 = 0;
    if (SUCCEEDED(curType->GetUINT32(MF_MT_DEFAULT_STRIDE, &strideU32)) && strideU32 != 0) {
        defaultStride_ = static_cast<int32_t>(strideU32);
    } else {
        defaultStride_ = (formatKind_ == PixelFormatKind::Nv12) ? static_cast<int32_t>(width_)
            : (formatKind_ == PixelFormatKind::Yuy2) ? static_cast<int32_t>(width_ * 2)
            : static_cast<int32_t>(width_ * 4);
    }

    opened_ = true;
    return true;
}

void MediaFoundationCamera::Close() {
    reader_.Reset();
    opened_ = false;
    width_ = 0;
    height_ = 0;
    if (mfStarted_) {
        MFShutdown();
        mfStarted_ = false;
    }
}

bool MediaFoundationCamera::ReadFrameI420(
    uint8_t* yOut,
    int yCap,
    uint8_t* uOut,
    int uCap,
    uint8_t* vOut,
    int vCap,
    uint32_t* outWidth,
    uint32_t* outHeight) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!opened_ || !reader_ || !yOut || !uOut || !vOut || !outWidth || !outHeight) {
        return false;
    }

    const size_t yNeed = static_cast<size_t>(width_) * height_;
    const size_t uvNeed = static_cast<size_t>(width_ / 2) * (height_ / 2);
    if (static_cast<size_t>(yCap) < yNeed || static_cast<size_t>(uCap) < uvNeed || static_cast<size_t>(vCap) < uvNeed) {
        return false;
    }

    DWORD streamIndex = 0;
    DWORD flags = 0;
    LONGLONG ts = 0;
    Microsoft::WRL::ComPtr<IMFSample> sample;
    HRESULT hr = reader_->ReadSample(
        static_cast<DWORD>(MF_SOURCE_READER_FIRST_VIDEO_STREAM),
        0,
        &streamIndex,
        &flags,
        &ts,
        &sample);
    if (FAILED(hr) || !sample) {
        return false;
    }

    Microsoft::WRL::ComPtr<IMFMediaBuffer> buffer;
    if (FAILED(sample->ConvertToContiguousBuffer(&buffer)) || !buffer) {
        return false;
    }

    BYTE* data = nullptr;
    DWORD curLen = 0;
    if (FAILED(buffer->Lock(&data, nullptr, &curLen)) || !data) {
        return false;
    }

    bool converted = false;
    uint32_t stride = defaultStride_ < 0 ? static_cast<uint32_t>(-defaultStride_) : static_cast<uint32_t>(defaultStride_);
    if (formatKind_ == PixelFormatKind::Nv12 && curLen >= static_cast<DWORD>(stride * height_ * 3 / 2)) {
        Nv12ToI420(data, width_, height_, stride, yOut, uOut, vOut);
        converted = true;
    } else if (formatKind_ == PixelFormatKind::Yuy2 && curLen >= static_cast<DWORD>(stride * height_)) {
        Yuy2ToI420(data, width_, height_, stride, yOut, uOut, vOut);
        converted = true;
    } else if (formatKind_ == PixelFormatKind::Rgb32 && curLen >= static_cast<DWORD>(stride * height_)) {
        Rgb32ToI420Bt709(data, width_, height_, defaultStride_, yOut, uOut, vOut);
        converted = true;
    }

    buffer->Unlock();
    if (!converted) {
        return false;
    }
    *outWidth = width_;
    *outHeight = height_;
    return true;
}

}  // namespace rocknroll::media

extern "C" {

__declspec(dllexport) int __stdcall rnr_camera_list_devices_json(wchar_t* outBuf, int outBufChars) {
    if (!outBuf || outBufChars <= 0) return -1;
    outBuf[0] = L'\0';
    auto devices = rocknroll::media::MediaFoundationCamera::EnumerateDevices();
    std::wostringstream os;
    os << L'[';
    for (size_t i = 0; i < devices.size(); ++i) {
        if (i > 0) os << L',';
        os << L"{\"id\":";
        rocknroll::media::AppendJsonEscaped(os, devices[i].id);
        os << L",\"name\":";
        rocknroll::media::AppendJsonEscaped(os, devices[i].name);
        os << L'}';
    }
    os << L']';

    std::wstring json = os.str();
    int toCopy = static_cast<int>((std::min)(json.size(), static_cast<size_t>(outBufChars - 1)));
    wmemcpy(outBuf, json.c_str(), static_cast<size_t>(toCopy));
    outBuf[toCopy] = L'\0';
    return toCopy;
}

__declspec(dllexport) void* __stdcall rnr_camera_capture_create(const wchar_t* symbolicLinkOrNull) {
    auto cam = std::make_unique<rocknroll::media::MediaFoundationCamera>();
    if (!cam->Open(symbolicLinkOrNull)) {
        return nullptr;
    }
    return cam.release();
}

__declspec(dllexport) int __stdcall rnr_camera_capture_frame_i420(
    void* handle,
    uint8_t* yOut,
    int yCap,
    uint8_t* uOut,
    int uCap,
    uint8_t* vOut,
    int vCap,
    uint32_t* outWidth,
    uint32_t* outHeight) {
    if (!handle) return 0;
    auto* cam = static_cast<rocknroll::media::MediaFoundationCamera*>(handle);
    return cam->ReadFrameI420(yOut, yCap, uOut, uCap, vOut, vCap, outWidth, outHeight) ? 1 : 0;
}

__declspec(dllexport) void __stdcall rnr_camera_capture_destroy(void* handle) {
    if (!handle) return;
    delete static_cast<rocknroll::media::MediaFoundationCamera*>(handle);
}

}
