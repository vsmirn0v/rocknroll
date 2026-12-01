#include "D3D11VideoRenderer.h"
#include <algorithm>
#include <condition_variable>
#include <memory>
#include <queue>
#include <thread>

namespace rocknroll::media {

namespace {

// WinUI 3 Microsoft.UI.Xaml.Controls.SwapChainPanel native interop interface GUID.
struct __declspec(uuid("63aad0b8-7c24-40ff-85a8-640d944cc325")) IRnrSwapChainPanelNative : public IUnknown {
    virtual HRESULT STDMETHODCALLTYPE SetSwapChain(IDXGISwapChain* swapChain) = 0;
};

uint8_t ClampByte(int v) {
    return static_cast<uint8_t>(std::clamp(v, 0, 255));
}

void ConvertI420ToBgraBT709(
    const uint8_t* yPlane,
    const uint8_t* uPlane,
    const uint8_t* vPlane,
    int yStride,
    int uStride,
    int vStride,
    uint32_t width,
    uint32_t height,
    std::vector<uint8_t>& outBgra) {
    outBgra.resize(static_cast<size_t>(width) * height * 4);
    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t* yRow = yPlane + static_cast<size_t>(row) * yStride;
        const uint8_t* uRow = uPlane + static_cast<size_t>(row / 2) * uStride;
        const uint8_t* vRow = vPlane + static_cast<size_t>(row / 2) * vStride;
        uint8_t* dst = outBgra.data() + static_cast<size_t>(row) * width * 4;

        for (uint32_t col = 0; col < width; ++col) {
            int y = static_cast<int>(yRow[col]) - 16;
            int u = static_cast<int>(uRow[col / 2]) - 128;
            int v = static_cast<int>(vRow[col / 2]) - 128;
            if (y < 0) y = 0;

            // BT.709 limited-range YUV -> RGB integer coefficients (scaled by 256)
            int c = 298 * y;
            int r = (c + 459 * v + 128) >> 8;
            int g = (c - 54 * u - 136 * v + 128) >> 8;
            int b = (c + 541 * u + 128) >> 8;

            size_t px = static_cast<size_t>(col) * 4;
            dst[px + 0] = ClampByte(b);
            dst[px + 1] = ClampByte(g);
            dst[px + 2] = ClampByte(r);
            dst[px + 3] = 255;
        }
    }
}

/// Dedicated serialized sink teardown worker mirroring NativeVideoTrackSinkQueue (`379590a8`).
class AsyncRendererDestroyQueue {
public:
    static AsyncRendererDestroyQueue& Instance() {
        static AsyncRendererDestroyQueue instance;
        return instance;
    }

    void Enqueue(std::unique_ptr<D3D11VideoRenderer> renderer) {
        if (!renderer) return;
        std::lock_guard<std::mutex> lock(queueMutex_);
        if (!worker_.joinable()) {
            worker_ = std::thread([this]() { Run(); });
            worker_.detach();
        }
        queue_.push(renderer.release());
        cv_.notify_one();
    }

private:
    AsyncRendererDestroyQueue() = default;

    void Run() {
        for (;;) {
            D3D11VideoRenderer* target = nullptr;
            {
                std::unique_lock<std::mutex> lock(queueMutex_);
                cv_.wait(lock, [this]() { return !queue_.empty(); });
                target = queue_.front();
                queue_.pop();
            }
            delete target;
        }
    }

    std::mutex queueMutex_;
    std::condition_variable cv_;
    std::queue<D3D11VideoRenderer*> queue_;
    std::thread worker_;
};

}  // namespace

D3D11VideoRenderer::~D3D11VideoRenderer() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (panelUnknown_) {
        Microsoft::WRL::ComPtr<IRnrSwapChainPanelNative> nativePanel;
        if (SUCCEEDED(panelUnknown_.As(&nativePanel)) && nativePanel) {
            nativePanel->SetSwapChain(nullptr);
        }
    }
    swapChain_.Reset();
    panelUnknown_.Reset();
    context_.Reset();
    device_.Reset();
}

bool D3D11VideoRenderer::Initialize(IUnknown* swapChainPanelNative) {
    std::lock_guard<std::mutex> lock(mutex_);
    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
    D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_0 };

    HRESULT hr = D3D11CreateDevice(
        nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
        levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
        &device_, nullptr, &context_);
    if (FAILED(hr)) {
        hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_WARP, nullptr, flags,
            levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
            &device_, nullptr, &context_);
    }
    if (FAILED(hr)) {
        return false;
    }

    panelUnknown_ = swapChainPanelNative;
    return EnsureSwapChainSize(640, 360);
}

bool D3D11VideoRenderer::EnsureSwapChainSize(uint32_t width, uint32_t height) {
    if (!device_ || width == 0 || height == 0) return false;
    if (!panelUnknown_) {
        width_ = width;
        height_ = height;
        return true;
    }

    if (swapChain_) {
        if (width_ == width && height_ == height) {
            return true;
        }
        HRESULT hr = swapChain_->ResizeBuffers(2, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, 0);
        if (SUCCEEDED(hr)) {
            width_ = width;
            height_ = height;
            return true;
        }
        swapChain_.Reset();
    }

    Microsoft::WRL::ComPtr<IDXGIDevice> dxgiDevice;
    Microsoft::WRL::ComPtr<IDXGIAdapter> dxgiAdapter;
    Microsoft::WRL::ComPtr<IDXGIFactory2> dxgiFactory;
    if (FAILED(device_.As(&dxgiDevice)) ||
        FAILED(dxgiDevice->GetAdapter(&dxgiAdapter)) ||
        FAILED(dxgiAdapter->GetParent(IID_PPV_ARGS(&dxgiFactory)))) {
        return false;
    }

    DXGI_SWAP_CHAIN_DESC1 desc{};
    desc.Width = width;
    desc.Height = height;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.Stereo = FALSE;
    desc.SampleDesc.Count = 1;
    desc.SampleDesc.Quality = 0;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_STRETCH;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;

    HRESULT hr = dxgiFactory->CreateSwapChainForComposition(device_.Get(), &desc, nullptr, &swapChain_);
    if (FAILED(hr)) {
        return false;
    }

    Microsoft::WRL::ComPtr<IRnrSwapChainPanelNative> nativePanel;
    if (SUCCEEDED(panelUnknown_.As(&nativePanel)) && nativePanel) {
        hr = nativePanel->SetSwapChain(swapChain_.Get());
        if (FAILED(hr)) {
            swapChain_.Reset();
            return false;
        }
    }

    width_ = width;
    height_ = height;
    return true;
}

bool D3D11VideoRenderer::Resize(uint32_t width, uint32_t height) {
    std::lock_guard<std::mutex> lock(mutex_);
    return EnsureSwapChainSize(width, height);
}

bool D3D11VideoRenderer::PresentI420Frame(
    const uint8_t* y,
    const uint8_t* u,
    const uint8_t* v,
    int yStride,
    int uStride,
    int vStride,
    uint32_t width,
    uint32_t height) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!device_ || !context_ || !y || !u || !v || width == 0 || height == 0) return false;
    if (yStride < static_cast<int>(width) || uStride < static_cast<int>((width + 1) / 2) ||
        vStride < static_cast<int>((width + 1) / 2)) {
        return false;
    }

    ConvertI420ToBgraBT709(y, u, v, yStride, uStride, vStride, width, height, bgraBuffer_);
    if (!EnsureSwapChainSize(width, height)) {
        return false;
    }

    if (swapChain_) {
        Microsoft::WRL::ComPtr<ID3D11Texture2D> backBuffer;
        if (SUCCEEDED(swapChain_->GetBuffer(0, IID_PPV_ARGS(&backBuffer))) && backBuffer) {
            context_->UpdateSubresource(backBuffer.Get(), 0, nullptr, bgraBuffer_.data(), width * 4, 0);
            swapChain_->Present(1, 0);
        }
    }
    return true;
}

bool D3D11VideoRenderer::CaptureRawSnapshotBGRA(
    std::vector<uint8_t>& outBytes,
    uint32_t& outWidth,
    uint32_t& outHeight) const {
    std::lock_guard<std::mutex> lock(mutex_);
    if (width_ == 0 || height_ == 0 || bgraBuffer_.empty()) return false;
    outWidth = width_;
    outHeight = height_;
    outBytes = bgraBuffer_;
    return true;
}

}  // namespace rocknroll::media

extern "C" {

__declspec(dllexport) int __stdcall rnr_media_bridge_version() {
    return 3;
}

__declspec(dllexport) void* __stdcall rnr_renderer_create(void* swapChainPanelNative) {
    auto renderer = std::make_unique<rocknroll::media::D3D11VideoRenderer>();
    if (!renderer->Initialize(static_cast<IUnknown*>(swapChainPanelNative))) {
        return nullptr;
    }
    return renderer.release();
}

__declspec(dllexport) int __stdcall rnr_renderer_present_i420(
    void* handle,
    const uint8_t* y,
    const uint8_t* u,
    const uint8_t* v,
    int yStride,
    int uStride,
    int vStride,
    uint32_t width,
    uint32_t height) {
    if (!handle) return 0;
    auto* renderer = static_cast<rocknroll::media::D3D11VideoRenderer*>(handle);
    return renderer->PresentI420Frame(y, u, v, yStride, uStride, vStride, width, height) ? 1 : 0;
}

__declspec(dllexport) int __stdcall rnr_renderer_resize(void* handle, uint32_t width, uint32_t height) {
    if (!handle) return 0;
    auto* renderer = static_cast<rocknroll::media::D3D11VideoRenderer*>(handle);
    return renderer->Resize(width, height) ? 1 : 0;
}

__declspec(dllexport) void __stdcall rnr_renderer_destroy_async(void* handle) {
    if (!handle) return;
    std::unique_ptr<rocknroll::media::D3D11VideoRenderer> owned(
        static_cast<rocknroll::media::D3D11VideoRenderer*>(handle));
    rocknroll::media::AsyncRendererDestroyQueue::Instance().Enqueue(std::move(owned));
}

}
