#include "WgcScreenCapture.h"
#include <algorithm>
#include <cstring>
#include <memory>
#include <sstream>

#ifndef WDA_EXCLUDEFROMCAPTURE
#define WDA_EXCLUDEFROMCAPTURE 0x00000011
#endif

#ifndef PW_RENDERFULLCONTENT
#define PW_RENDERFULLCONTENT 0x00000002
#endif

namespace rocknroll::media {

namespace {

constexpr uint32_t kMaxCaptureWidth = 1920;
constexpr uint32_t kMaxCaptureHeight = 1080;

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

BOOL CALLBACK CollectMonitorProc(HMONITOR hMon, HDC, LPRECT, LPARAM lParam) {
    auto* list = reinterpret_cast<std::vector<CaptureSourceInfo>*>(lParam);
    MONITORINFOEXW mi{};
    mi.cbSize = sizeof(mi);
    if (!GetMonitorInfoW(hMon, &mi)) {
        return TRUE;
    }
    CaptureSourceInfo info;
    info.kind = L"monitor";
    wchar_t idBuf[32]{};
    swprintf_s(idBuf, L"0x%llx", static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(hMon)));
    info.id = idBuf;
    info.title = (mi.dwFlags & MONITORINFOF_PRIMARY) ? L"Primary Display" : mi.szDevice;
    info.width = static_cast<uint32_t>(std::max<LONG>(0, mi.rcMonitor.right - mi.rcMonitor.left));
    info.height = static_cast<uint32_t>(std::max<LONG>(0, mi.rcMonitor.bottom - mi.rcMonitor.top));
    list->push_back(std::move(info));
    return TRUE;
}

BOOL CALLBACK CollectWindowProc(HWND hwnd, LPARAM lParam) {
    auto* list = reinterpret_cast<std::vector<CaptureSourceInfo>*>(lParam);
    if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) {
        return TRUE;
    }
    LONG_PTR exStyle = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if ((exStyle & WS_EX_TOOLWINDOW) != 0) {
        return TRUE;
    }
    int titleLen = GetWindowTextLengthW(hwnd);
    if (titleLen <= 0 || titleLen > 256) {
        return TRUE;
    }
    std::wstring title(static_cast<size_t>(titleLen) + 1, L'\0');
    int copied = GetWindowTextW(hwnd, title.data(), titleLen + 1);
    if (copied <= 0) {
        return TRUE;
    }
    title.resize(static_cast<size_t>(copied));

    RECT rc{};
    if (!GetWindowRect(hwnd, &rc)) {
        return TRUE;
    }
    uint32_t w = static_cast<uint32_t>(std::max<LONG>(0, rc.right - rc.left));
    uint32_t h = static_cast<uint32_t>(std::max<LONG>(0, rc.bottom - rc.top));
    if (w < 64 || h < 64) {
        return TRUE;
    }

    CaptureSourceInfo info;
    info.kind = L"window";
    wchar_t idBuf[32]{};
    swprintf_s(idBuf, L"0x%llx", static_cast<unsigned long long>(reinterpret_cast<uintptr_t>(hwnd)));
    info.id = idBuf;
    info.title = std::move(title);
    info.width = w;
    info.height = h;
    list->push_back(std::move(info));
    return TRUE;
}

void BgraToI420Bt709(
    const uint8_t* bgra,
    uint32_t width,
    uint32_t height,
    uint8_t* yOut,
    uint8_t* uOut,
    uint8_t* vOut) {
    const uint32_t halfW = width / 2;
    const size_t strideBytes = static_cast<size_t>(width) * 4;

    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t* srcRow = bgra + static_cast<size_t>(row) * strideBytes;
        uint8_t* yRow = yOut + static_cast<size_t>(row) * width;
        for (uint32_t col = 0; col < width; ++col) {
            int b = srcRow[col * 4 + 0];
            int g = srcRow[col * 4 + 1];
            int r = srcRow[col * 4 + 2];
            int y = ((54 * r + 183 * g + 18 * b + 128) >> 8) + 16;
            yRow[col] = static_cast<uint8_t>(std::clamp(y, 16, 235));
        }
    }

    for (uint32_t row = 0; row + 1 < height; row += 2) {
        const uint8_t* r0 = bgra + static_cast<size_t>(row) * strideBytes;
        const uint8_t* r1 = r0 + strideBytes;
        uint8_t* uRow = uOut + static_cast<size_t>(row / 2) * halfW;
        uint8_t* vRow = vOut + static_cast<size_t>(row / 2) * halfW;

        for (uint32_t col = 0; col + 1 < width; col += 2) {
            size_t c0 = static_cast<size_t>(col) * 4;
            size_t c1 = c0 + 4;
            int b = (r0[c0 + 0] + r0[c1 + 0] + r1[c0 + 0] + r1[c1 + 0] + 2) >> 2;
            int g = (r0[c0 + 1] + r0[c1 + 1] + r1[c0 + 1] + r1[c1 + 1] + 2) >> 2;
            int r = (r0[c0 + 2] + r0[c1 + 2] + r1[c0 + 2] + r1[c1 + 2] + 2) >> 2;
            int u = ((-29 * r - 99 * g + 128 * b + 128) >> 8) + 128;
            int v = ((128 * r - 116 * g - 12 * b + 128) >> 8) + 128;
            uRow[col / 2] = static_cast<uint8_t>(std::clamp(u, 16, 240));
            vRow[col / 2] = static_cast<uint8_t>(std::clamp(v, 16, 240));
        }
    }
}

}  // namespace

WgcScreenCapture::~WgcScreenCapture() {
    Stop();
}

void WgcScreenCapture::ReleaseDib() {
    if (dib_) {
        DeleteObject(dib_);
        dib_ = nullptr;
    }
    if (memDc_) {
        DeleteDC(memDc_);
        memDc_ = nullptr;
    }
    dibBits_ = nullptr;
    dibWidth_ = 0;
    dibHeight_ = 0;
}

bool WgcScreenCapture::EnsureDib(uint32_t width, uint32_t height) {
    if (memDc_ && dib_ && dibBits_ && dibWidth_ == width && dibHeight_ == height) {
        return true;
    }
    ReleaseDib();

    HDC screenDc = GetDC(nullptr);
    memDc_ = CreateCompatibleDC(screenDc);
    if (!memDc_) {
        if (screenDc) ReleaseDC(nullptr, screenDc);
        return false;
    }

    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = static_cast<LONG>(width);
    bmi.bmiHeader.biHeight = -static_cast<LONG>(height);  // top-down BGRA
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    dib_ = CreateDIBSection(memDc_, &bmi, DIB_RGB_COLORS, &dibBits_, nullptr, 0);
    if (screenDc) ReleaseDC(nullptr, screenDc);
    if (!dib_ || !dibBits_) {
        ReleaseDib();
        return false;
    }

    SelectObject(memDc_, dib_);
    SetStretchBltMode(memDc_, COLORONCOLOR);
    dibWidth_ = width;
    dibHeight_ = height;
    return true;
}

bool WgcScreenCapture::StartMonitorCapture(HMONITOR monitor) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!monitor) return false;
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(monitor, &info)) return false;
    isWindow_ = false;
    monitor_ = monitor;
    window_ = nullptr;
    currentWidth_ = static_cast<uint32_t>(std::max<LONG>(2, info.rcMonitor.right - info.rcMonitor.left));
    currentHeight_ = static_cast<uint32_t>(std::max<LONG>(2, info.rcMonitor.bottom - info.rcMonitor.top));
    active_ = true;
    return true;
}

bool WgcScreenCapture::StartWindowCapture(HWND window) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!window || !IsWindow(window)) return false;
    RECT rc{};
    if (GetWindowRect(window, &rc)) {
        currentWidth_ = static_cast<uint32_t>(std::max<LONG>(2, rc.right - rc.left));
        currentHeight_ = static_cast<uint32_t>(std::max<LONG>(2, rc.bottom - rc.top));
    }
    isWindow_ = true;
    window_ = window;
    monitor_ = nullptr;
    active_ = true;
    return true;
}

void WgcScreenCapture::Stop() {
    std::lock_guard<std::mutex> lock(mutex_);
    active_ = false;
    ReleaseDib();
}

bool WgcScreenCapture::CaptureFrameI420(
    uint8_t* yOut,
    int yCap,
    uint8_t* uOut,
    int uCap,
    uint8_t* vOut,
    int vCap,
    uint32_t* outWidth,
    uint32_t* outHeight) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!active_ || !yOut || !uOut || !vOut || !outWidth || !outHeight) {
        return false;
    }

    RECT srcRect{};
    if (isWindow_) {
        if (!window_ || !IsWindow(window_) || !GetWindowRect(window_, &srcRect)) {
            return false;
        }
    } else {
        MONITORINFOEXW mi{};
        mi.cbSize = sizeof(mi);
        if (!monitor_ || !GetMonitorInfoW(monitor_, &mi)) {
            return false;
        }
        srcRect = mi.rcMonitor;
    }

    uint32_t srcW = static_cast<uint32_t>(std::max<LONG>(2, srcRect.right - srcRect.left));
    uint32_t srcH = static_cast<uint32_t>(std::max<LONG>(2, srcRect.bottom - srcRect.top));

    uint32_t dstW = srcW;
    uint32_t dstH = srcH;
    if (dstW > kMaxCaptureWidth || dstH > kMaxCaptureHeight) {
        double scale = (std::min)(
            static_cast<double>(kMaxCaptureWidth) / static_cast<double>(dstW),
            static_cast<double>(kMaxCaptureHeight) / static_cast<double>(dstH));
        dstW = (std::max)(2u, static_cast<uint32_t>(dstW * scale));
        dstH = (std::max)(2u, static_cast<uint32_t>(dstH * scale));
    }
    dstW &= ~1u;
    dstH &= ~1u;
    if (dstW < 2 || dstH < 2) return false;

    const size_t yNeed = static_cast<size_t>(dstW) * dstH;
    const size_t uvNeed = static_cast<size_t>(dstW / 2) * (dstH / 2);
    if (static_cast<size_t>(yCap) < yNeed || static_cast<size_t>(uCap) < uvNeed || static_cast<size_t>(vCap) < uvNeed) {
        return false;
    }

    if (!EnsureDib(dstW, dstH)) {
        return false;
    }

    std::memset(dibBits_, 0, yNeed * 4);
    if (isWindow_) {
        HDC winDc = GetWindowDC(window_);
        if (winDc) {
            if (dstW == srcW && dstH == srcH) {
                if (!PrintWindow(window_, memDc_, PW_RENDERFULLCONTENT)) {
                    BitBlt(memDc_, 0, 0, static_cast<int>(dstW), static_cast<int>(dstH), winDc, 0, 0, SRCCOPY);
                }
            } else {
                StretchBlt(
                    memDc_, 0, 0, static_cast<int>(dstW), static_cast<int>(dstH),
                    winDc, 0, 0, static_cast<int>(srcW), static_cast<int>(srcH), SRCCOPY);
            }
            ReleaseDC(window_, winDc);
        }
    } else {
        HDC screenDc = GetDC(nullptr);
        if (screenDc) {
            if (dstW == srcW && dstH == srcH) {
                BitBlt(
                    memDc_, 0, 0, static_cast<int>(dstW), static_cast<int>(dstH),
                    screenDc, srcRect.left, srcRect.top, SRCCOPY);
            } else {
                StretchBlt(
                    memDc_, 0, 0, static_cast<int>(dstW), static_cast<int>(dstH),
                    screenDc, srcRect.left, srcRect.top, static_cast<int>(srcW), static_cast<int>(srcH), SRCCOPY);
            }
            ReleaseDC(nullptr, screenDc);
        }
    }

    BgraToI420Bt709(static_cast<const uint8_t*>(dibBits_), dstW, dstH, yOut, uOut, vOut);
    *outWidth = dstW;
    *outHeight = dstH;
    return true;
}

std::vector<CaptureSourceInfo> WgcScreenCapture::EnumerateSources() {
    std::vector<CaptureSourceInfo> sources;
    EnumDisplayMonitors(nullptr, nullptr, CollectMonitorProc, reinterpret_cast<LPARAM>(&sources));
    EnumWindows(CollectWindowProc, reinterpret_cast<LPARAM>(&sources));
    return sources;
}

}  // namespace rocknroll::media

extern "C" {

__declspec(dllexport) int __stdcall rnr_wgc_list_sources_json(wchar_t* outBuf, int outBufChars) {
    if (!outBuf || outBufChars <= 0) return -1;
    outBuf[0] = L'\0';
    auto sources = rocknroll::media::WgcScreenCapture::EnumerateSources();
    std::wostringstream os;
    os << L'[';
    for (size_t i = 0; i < sources.size(); ++i) {
        if (i > 0) os << L',';
        os << L"{\"kind\":";
        rocknroll::media::AppendJsonEscaped(os, sources[i].kind);
        os << L",\"id\":";
        rocknroll::media::AppendJsonEscaped(os, sources[i].id);
        os << L",\"title\":";
        rocknroll::media::AppendJsonEscaped(os, sources[i].title);
        os << L",\"width\":" << sources[i].width;
        os << L",\"height\":" << sources[i].height << L'}';
    }
    os << L']';

    std::wstring json = os.str();
    int toCopy = static_cast<int>(std::min<size_t>(json.size(), static_cast<size_t>(outBufChars - 1)));
    wmemcpy(outBuf, json.c_str(), static_cast<size_t>(toCopy));
    outBuf[toCopy] = L'\0';
    return toCopy;
}

__declspec(dllexport) int __stdcall rnr_exclude_window_from_capture(void* hwnd) {
    HWND target = static_cast<HWND>(hwnd);
    if (!target || !IsWindow(target)) return 0;
    return SetWindowDisplayAffinity(target, WDA_EXCLUDEFROMCAPTURE) ? 1 : 0;
}

__declspec(dllexport) void* __stdcall rnr_wgc_capture_create(int isWindow, void* targetHandle) {
    auto cap = std::make_unique<rocknroll::media::WgcScreenCapture>();
    bool ok = isWindow != 0
        ? cap->StartWindowCapture(static_cast<HWND>(targetHandle))
        : cap->StartMonitorCapture(static_cast<HMONITOR>(targetHandle));
    if (!ok) {
        return nullptr;
    }
    return cap.release();
}

__declspec(dllexport) int __stdcall rnr_wgc_capture_frame_i420(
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
    auto* cap = static_cast<rocknroll::media::WgcScreenCapture*>(handle);
    return cap->CaptureFrameI420(yOut, yCap, uOut, uCap, vOut, vCap, outWidth, outHeight) ? 1 : 0;
}

__declspec(dllexport) void __stdcall rnr_wgc_capture_destroy(void* handle) {
    if (!handle) return;
    delete static_cast<rocknroll::media::WgcScreenCapture*>(handle);
}

}
