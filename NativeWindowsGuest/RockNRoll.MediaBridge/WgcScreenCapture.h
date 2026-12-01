#pragma once
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <cstdint>
#include <mutex>
#include <string>
#include <vector>
#include <windows.h>

namespace rocknroll::media {

struct CaptureSourceInfo {
    std::wstring kind;
    std::wstring id;
    std::wstring title;
    uint32_t width = 0;
    uint32_t height = 0;
};

/// Monitor/HWND enumeration, capture exclusion, and live BT.709 I420 frame capture.
class WgcScreenCapture {
public:
    WgcScreenCapture() = default;
    ~WgcScreenCapture();

    bool StartMonitorCapture(HMONITOR monitor);
    bool StartWindowCapture(HWND window);
    void Stop();
    bool IsActive() const { return active_; }
    bool CaptureFrameI420(
        uint8_t* yOut,
        int yCap,
        uint8_t* uOut,
        int uCap,
        uint8_t* vOut,
        int vCap,
        uint32_t* outWidth,
        uint32_t* outHeight);
    static std::vector<CaptureSourceInfo> EnumerateSources();

private:
    bool EnsureDib(uint32_t width, uint32_t height);
    void ReleaseDib();

    mutable std::mutex mutex_;
    bool active_ = false;
    bool isWindow_ = false;
    HMONITOR monitor_ = nullptr;
    HWND window_ = nullptr;
    uint32_t currentWidth_ = 0;
    uint32_t currentHeight_ = 0;
    HDC memDc_ = nullptr;
    HBITMAP dib_ = nullptr;
    void* dibBits_ = nullptr;
    uint32_t dibWidth_ = 0;
    uint32_t dibHeight_ = 0;
};

}  // namespace rocknroll::media

extern "C" {
__declspec(dllexport) int __stdcall rnr_wgc_list_sources_json(wchar_t* outBuf, int outBufChars);
__declspec(dllexport) int __stdcall rnr_exclude_window_from_capture(void* hwnd);
__declspec(dllexport) void* __stdcall rnr_wgc_capture_create(int isWindow, void* targetHandle);
__declspec(dllexport) int __stdcall rnr_wgc_capture_frame_i420(
    void* handle,
    uint8_t* yOut,
    int yCap,
    uint8_t* uOut,
    int uCap,
    uint8_t* vOut,
    int vCap,
    uint32_t* outWidth,
    uint32_t* outHeight);
__declspec(dllexport) void __stdcall rnr_wgc_capture_destroy(void* handle);
}
