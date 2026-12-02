#pragma once
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <cstdint>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mutex>
#include <string>
#include <vector>
#include <windows.h>
#include <wrl/client.h>

namespace rocknroll::media {

struct CameraDeviceInfo {
    std::wstring id;
    std::wstring name;
};

/// Media Foundation IMFSourceReader webcam capture producing BT.709 I420 frames.
class MediaFoundationCamera {
public:
    MediaFoundationCamera() = default;
    ~MediaFoundationCamera();

    bool Open(const wchar_t* symbolicLinkOrNull);
    void Close();
    bool ReadFrameI420(
        uint8_t* yOut,
        int yCap,
        uint8_t* uOut,
        int uCap,
        uint8_t* vOut,
        int vCap,
        uint32_t* outWidth,
        uint32_t* outHeight);
    static std::vector<CameraDeviceInfo> EnumerateDevices();

private:
    enum class PixelFormatKind {
        Nv12,
        Yuy2,
        Rgb32,
    };

    mutable std::mutex mutex_;
    Microsoft::WRL::ComPtr<IMFSourceReader> reader_;
    bool mfStarted_ = false;
    bool opened_ = false;
    uint32_t width_ = 0;
    uint32_t height_ = 0;
    int32_t defaultStride_ = 0;
    PixelFormatKind formatKind_ = PixelFormatKind::Nv12;
};

}  // namespace rocknroll::media

extern "C" {
__declspec(dllexport) int __stdcall rnr_camera_list_devices_json(wchar_t* outBuf, int outBufChars);
__declspec(dllexport) void* __stdcall rnr_camera_capture_create(const wchar_t* symbolicLinkOrNull);
__declspec(dllexport) int __stdcall rnr_camera_capture_frame_i420(
    void* handle,
    uint8_t* yOut,
    int yCap,
    uint8_t* uOut,
    int uCap,
    uint8_t* vOut,
    int vCap,
    uint32_t* outWidth,
    uint32_t* outHeight);
__declspec(dllexport) void __stdcall rnr_camera_capture_destroy(void* handle);
}
