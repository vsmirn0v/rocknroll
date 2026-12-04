#pragma once
#include <cstdint>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <mutex>
#include <vector>
#include <wrl/client.h>

namespace rocknroll::media {

/// D3D11 SwapChainPanel video renderer (with WARP fallback), BT.709 I420->BGRA upload,
/// and raw-buffer snapshot extraction without OS screen-pixel capture.
class D3D11VideoRenderer {
public:
    D3D11VideoRenderer() = default;
    ~D3D11VideoRenderer();

    bool Initialize(IUnknown* swapChainPanelNative);
    bool PresentI420Frame(const uint8_t* y, const uint8_t* u, const uint8_t* v,
                          int yStride, int uStride, int vStride,
                          uint32_t width, uint32_t height);
    bool Resize(uint32_t width, uint32_t height);
    bool Clear();
    bool CaptureRawSnapshotBGRA(std::vector<uint8_t>& outBytes, uint32_t& outWidth, uint32_t& outHeight) const;

private:
    bool CreateDeviceLocked();
    bool EnsureSwapChainSize(uint32_t width, uint32_t height);
    bool PresentBgraBytesLocked(const uint8_t* bgra, uint32_t width, uint32_t height);
    bool PresentCachedBgraLocked();

    mutable std::mutex mutex_;
    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context_;
    Microsoft::WRL::ComPtr<IDXGISwapChain1> swapChain_;
    Microsoft::WRL::ComPtr<IUnknown> panelUnknown_;
    std::vector<uint8_t> bgraBuffer_;
    uint32_t frameWidth_ = 0;
    uint32_t frameHeight_ = 0;
    uint32_t swapChainWidth_ = 0;
    uint32_t swapChainHeight_ = 0;
};

}  // namespace rocknroll::media

extern "C" {
__declspec(dllexport) int __stdcall rnr_media_bridge_version();
__declspec(dllexport) void* __stdcall rnr_renderer_create(void* swapChainPanelNative);
__declspec(dllexport) int __stdcall rnr_renderer_present_i420(
    void* handle,
    const uint8_t* y,
    const uint8_t* u,
    const uint8_t* v,
    int yStride,
    int uStride,
    int vStride,
    uint32_t width,
    uint32_t height);
__declspec(dllexport) int __stdcall rnr_renderer_resize(void* handle, uint32_t width, uint32_t height);
__declspec(dllexport) int __stdcall rnr_renderer_clear(void* handle);
__declspec(dllexport) void __stdcall rnr_renderer_destroy_async(void* handle);
}
