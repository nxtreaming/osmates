// What IntegrationTests.Windows' graphics step runs on the desktop (ADR-0114): the DXGI adapters, then a Direct3D 9Ex,
// 11 and 12 device, each clearing a topmost 240 x 240 window of its own colour, red, green and blue, from the left. One
// JSON line per finding; --hold keeps the windows for that many seconds.
// SetProcessDpiAwarenessContext is Windows 10 1703's.
#define _WIN32_WINNT 0x0A00
#define COBJMACROS
#define WIDL_C_INLINE_WRAPPERS
#define INITGUID
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dxgi1_4.h>
#include <d3d9.h>
#include <d3d11.h>
#include <d3d12.h>

static void json_wide(const WCHAR *w, char *out, size_t size) {
    char narrow[512];
    WideCharToMultiByte(CP_UTF8, 0, w, -1, narrow, sizeof narrow, NULL, NULL);
    size_t j = 0;
    for (size_t i = 0; narrow[i] && j + 2 < size; i++) {
        if (narrow[i] == '"' || narrow[i] == '\\') out[j++] = '\\';
        out[j++] = narrow[i];
    }
    out[j] = 0;
}

static void json_narrow(const char *n, char *out, size_t size) {
    size_t j = 0;
    for (size_t i = 0; n[i] && j + 2 < size; i++) {
        if (n[i] == '"' || n[i] == '\\') out[j++] = '\\';
        out[j++] = n[i];
    }
    out[j] = 0;
}

static const char *level_name(D3D_FEATURE_LEVEL l) {
    switch (l) {
    case D3D_FEATURE_LEVEL_12_2: return "12_2";
    case D3D_FEATURE_LEVEL_12_1: return "12_1";
    case D3D_FEATURE_LEVEL_12_0: return "12_0";
    case D3D_FEATURE_LEVEL_11_1: return "11_1";
    case D3D_FEATURE_LEVEL_11_0: return "11_0";
    case D3D_FEATURE_LEVEL_10_1: return "10_1";
    case D3D_FEATURE_LEVEL_10_0: return "10_0";
    case D3D_FEATURE_LEVEL_9_3: return "9_3";
    case D3D_FEATURE_LEVEL_9_2: return "9_2";
    case D3D_FEATURE_LEVEL_9_1: return "9_1";
    default: return "other";
    }
}

static LRESULT CALLBACK proc(HWND h, UINT m, WPARAM w, LPARAM l) { return DefWindowProcW(h, m, w, l); }

static HWND window_at(int x, int y, const WCHAR *title) {
    HWND h = CreateWindowExW(WS_EX_TOPMOST, L"osmates-graphics-probe", title, WS_POPUP | WS_VISIBLE, x, y, 240, 240,
                             NULL, NULL, GetModuleHandleW(NULL), NULL);
    ShowWindow(h, SW_SHOWNOACTIVATE);
    UpdateWindow(h);
    return h;
}

static void print_adapter(const char *api, IDXGIAdapter1 *a) {
    DXGI_ADAPTER_DESC1 d;
    char desc[600];
    if (FAILED(IDXGIAdapter1_GetDesc1(a, &d))) return;
    json_wide(d.Description, desc, sizeof desc);
    printf("{\"api\":\"%s\",\"adapter\":\"%s\",\"vendor\":\"%04X\",\"device\":\"%04X\",\"subsys\":\"%08X\","
           "\"flags\":%u,\"dedicatedVideo\":%llu,\"dedicatedSystem\":%llu,\"sharedSystem\":%llu}\n",
           api, desc, d.VendorId, d.DeviceId, d.SubSysId, (unsigned)d.Flags,
           (unsigned long long)d.DedicatedVideoMemory, (unsigned long long)d.DedicatedSystemMemory,
           (unsigned long long)d.SharedSystemMemory);
}

static void adapter_of(const char *api, IUnknown *device) {
    IDXGIDevice *dx = NULL;
    IDXGIAdapter *a = NULL;
    IDXGIAdapter1 *a1 = NULL;
    if (SUCCEEDED(IUnknown_QueryInterface(device, &IID_IDXGIDevice, (void **)&dx)) &&
        SUCCEEDED(IDXGIDevice_GetAdapter(dx, &a)) &&
        SUCCEEDED(IDXGIAdapter_QueryInterface(a, &IID_IDXGIAdapter1, (void **)&a1)))
        print_adapter(api, a1);
    if (a1) IDXGIAdapter1_Release(a1);
    if (a) IDXGIAdapter_Release(a);
    if (dx) IDXGIDevice_Release(dx);
}

static IDirect3DDevice9Ex *d9dev;
static void d3d9ex(void) {
    IDirect3D9Ex *d9 = NULL;
    HRESULT hr = Direct3DCreate9Ex(D3D_SDK_VERSION, &d9);
    if (FAILED(hr)) {
        printf("{\"api\":\"d3d9ex\",\"create9ex\":\"0x%08lX\"}\n", (unsigned long)hr);
        return;
    }
    D3DADAPTER_IDENTIFIER9 id;
    char desc[600] = "", drv[600] = "";
    HRESULT idhr = IDirect3D9Ex_GetAdapterIdentifier(d9, D3DADAPTER_DEFAULT, 0, &id);
    if (SUCCEEDED(idhr)) {
        json_narrow(id.Description, desc, sizeof desc);
        json_narrow(id.Driver, drv, sizeof drv);
    }
    D3DCAPS9 caps;
    HRESULT capshr = IDirect3D9Ex_GetDeviceCaps(d9, D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, &caps);
    HWND h = window_at(100, 100, L"d3d9ex");
    D3DPRESENT_PARAMETERS pp;
    memset(&pp, 0, sizeof pp);
    pp.Windowed = TRUE;
    pp.SwapEffect = D3DSWAPEFFECT_DISCARD;
    pp.hDeviceWindow = h;
    pp.BackBufferFormat = D3DFMT_UNKNOWN;
    pp.BackBufferWidth = 240;
    pp.BackBufferHeight = 240;
    pp.BackBufferCount = 1;
    const char *vp = "hardware";
    hr = IDirect3D9Ex_CreateDeviceEx(d9, D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, h, D3DCREATE_HARDWARE_VERTEXPROCESSING,
                                     &pp, NULL, &d9dev);
    HRESULT hwhr = hr;
    if (FAILED(hr)) {
        vp = "software";
        hr = IDirect3D9Ex_CreateDeviceEx(d9, D3DADAPTER_DEFAULT, D3DDEVTYPE_HAL, h,
                                         D3DCREATE_SOFTWARE_VERTEXPROCESSING, &pp, NULL, &d9dev);
    }
    HRESULT clearhr = E_FAIL, presenthr = E_FAIL;
    if (SUCCEEDED(hr)) {
        clearhr = IDirect3DDevice9Ex_Clear(d9dev, 0, NULL, D3DCLEAR_TARGET, D3DCOLOR_XRGB(255, 0, 0), 1.0f, 0);
        presenthr = IDirect3DDevice9Ex_PresentEx(d9dev, NULL, NULL, NULL, NULL, 0);
    }
    printf("{\"api\":\"d3d9ex\",\"adapters\":%u,\"identifier\":\"0x%08lX\",\"adapter\":\"%s\",\"driver\":\"%s\","
           "\"vendor\":\"%04lX\",\"device\":\"%04lX\",\"halCaps\":\"0x%08lX\",\"createHardwareVP\":\"0x%08lX\","
           "\"create\":\"0x%08lX\",\"vertexProcessing\":\"%s\",\"clear\":\"0x%08lX\",\"present\":\"0x%08lX\"}\n",
           IDirect3D9Ex_GetAdapterCount(d9), (unsigned long)idhr, desc, drv,
           SUCCEEDED(idhr) ? (unsigned long)id.VendorId : 0UL, SUCCEEDED(idhr) ? (unsigned long)id.DeviceId : 0UL,
           (unsigned long)capshr, (unsigned long)hwhr, (unsigned long)hr, SUCCEEDED(hr) ? vp : "none",
           (unsigned long)clearhr, (unsigned long)presenthr);
}

static ID3D11DeviceContext *d11ctx;
static ID3D11RenderTargetView *d11rtv;
static IDXGISwapChain *d11sc;
static void d3d11(void) {
    HWND h = window_at(400, 100, L"d3d11");
    DXGI_SWAP_CHAIN_DESC sd;
    memset(&sd, 0, sizeof sd);
    sd.BufferCount = 2;
    sd.BufferDesc.Width = 240;
    sd.BufferDesc.Height = 240;
    sd.BufferDesc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    sd.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    sd.OutputWindow = h;
    sd.SampleDesc.Count = 1;
    sd.Windowed = TRUE;
    sd.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_12_1, D3D_FEATURE_LEVEL_12_0, D3D_FEATURE_LEVEL_11_1,
                                  D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1, D3D_FEATURE_LEVEL_10_0,
                                  D3D_FEATURE_LEVEL_9_3,  D3D_FEATURE_LEVEL_9_2,  D3D_FEATURE_LEVEL_9_1};
    ID3D11Device *dev = NULL;
    D3D_FEATURE_LEVEL got = 0;
    HRESULT hr = D3D11CreateDeviceAndSwapChain(NULL, D3D_DRIVER_TYPE_HARDWARE, NULL, 0, levels, 9, D3D11_SDK_VERSION,
                                               &sd, &d11sc, &dev, &got, &d11ctx);
    HRESULT clearhr = E_FAIL, presenthr = E_FAIL;
    if (SUCCEEDED(hr)) {
        ID3D11Texture2D *tex = NULL;
        if (SUCCEEDED(IDXGISwapChain_GetBuffer(d11sc, 0, &IID_ID3D11Texture2D, (void **)&tex)) &&
            SUCCEEDED(ID3D11Device_CreateRenderTargetView(dev, (ID3D11Resource *)tex, NULL, &d11rtv))) {
            float green[4] = {0, 1, 0, 1};
            ID3D11DeviceContext_OMSetRenderTargets(d11ctx, 1, &d11rtv, NULL);
            ID3D11DeviceContext_ClearRenderTargetView(d11ctx, d11rtv, green);
            clearhr = S_OK;
            presenthr = IDXGISwapChain_Present(d11sc, 1, 0);
        }
        if (tex) ID3D11Texture2D_Release(tex);
    }
    printf("{\"api\":\"d3d11\",\"create\":\"0x%08lX\",\"level\":\"%s\",\"clear\":\"0x%08lX\",\"present\":\"0x%08lX\"}\n",
           (unsigned long)hr, SUCCEEDED(hr) ? level_name(got) : "none", (unsigned long)clearhr,
           (unsigned long)presenthr);
    if (SUCCEEDED(hr)) adapter_of("d3d11-device", (IUnknown *)dev);
}

static void d3d12(IDXGIFactory4 *factory) {
    ID3D12Device *dev = NULL;
    HRESULT hr = D3D12CreateDevice(NULL, D3D_FEATURE_LEVEL_11_0, &IID_ID3D12Device, (void **)&dev);
    if (FAILED(hr)) {
        printf("{\"api\":\"d3d12\",\"create\":\"0x%08lX\"}\n", (unsigned long)hr);
        return;
    }
    D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_12_2, D3D_FEATURE_LEVEL_12_1, D3D_FEATURE_LEVEL_12_0,
                                  D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
    D3D12_FEATURE_DATA_FEATURE_LEVELS fl = {5, levels, 0};
    HRESULT flhr = ID3D12Device_CheckFeatureSupport(dev, D3D12_FEATURE_FEATURE_LEVELS, &fl, sizeof fl);
    LUID luid = ID3D12Device_GetAdapterLuid(dev);
    IDXGIAdapter1 *a = NULL;
    if (factory && SUCCEEDED(IDXGIFactory4_EnumAdapterByLuid(factory, luid, &IID_IDXGIAdapter1, (void **)&a))) {
        print_adapter("d3d12-device", a);
        IDXGIAdapter1_Release(a);
    }
    HWND h = window_at(700, 100, L"d3d12");
    ID3D12CommandQueue *queue = NULL;
    D3D12_COMMAND_QUEUE_DESC qd;
    memset(&qd, 0, sizeof qd);
    qd.Type = D3D12_COMMAND_LIST_TYPE_DIRECT;
    HRESULT step = ID3D12Device_CreateCommandQueue(dev, &qd, &IID_ID3D12CommandQueue, (void **)&queue);
    const char *failed = "queue";
    IDXGISwapChain1 *sc = NULL;
    ID3D12DescriptorHeap *heap = NULL;
    ID3D12Resource *buffer = NULL;
    ID3D12CommandAllocator *alloc = NULL;
    ID3D12GraphicsCommandList *list = NULL;
    ID3D12Fence *fence = NULL;
    HRESULT presenthr = E_FAIL;
    if (SUCCEEDED(step)) {
        IDXGIFactory2 *f2 = NULL;
        failed = "swapchain";
        DXGI_SWAP_CHAIN_DESC1 d;
        memset(&d, 0, sizeof d);
        d.Width = 240;
        d.Height = 240;
        d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        d.SampleDesc.Count = 1;
        d.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        d.BufferCount = 2;
        d.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
        step = IDXGIFactory4_QueryInterface(factory, &IID_IDXGIFactory2, (void **)&f2);
        if (SUCCEEDED(step)) step = IDXGIFactory2_CreateSwapChainForHwnd(f2, (IUnknown *)queue, h, &d, NULL, NULL, &sc);
        if (f2) IDXGIFactory2_Release(f2);
    }
    if (SUCCEEDED(step)) {
        failed = "heap";
        D3D12_DESCRIPTOR_HEAP_DESC hd;
        memset(&hd, 0, sizeof hd);
        hd.Type = D3D12_DESCRIPTOR_HEAP_TYPE_RTV;
        hd.NumDescriptors = 1;
        step = ID3D12Device_CreateDescriptorHeap(dev, &hd, &IID_ID3D12DescriptorHeap, (void **)&heap);
    }
    if (SUCCEEDED(step)) {
        failed = "buffer";
        step = IDXGISwapChain1_GetBuffer(sc, 0, &IID_ID3D12Resource, (void **)&buffer);
    }
    D3D12_CPU_DESCRIPTOR_HANDLE rtv;
    if (SUCCEEDED(step)) {
        rtv = ID3D12DescriptorHeap_GetCPUDescriptorHandleForHeapStart(heap);
        ID3D12Device_CreateRenderTargetView(dev, buffer, NULL, rtv);
        failed = "allocator";
        step = ID3D12Device_CreateCommandAllocator(dev, D3D12_COMMAND_LIST_TYPE_DIRECT, &IID_ID3D12CommandAllocator,
                                                   (void **)&alloc);
    }
    if (SUCCEEDED(step)) {
        failed = "list";
        step = ID3D12Device_CreateCommandList(dev, 0, D3D12_COMMAND_LIST_TYPE_DIRECT, alloc, NULL,
                                              &IID_ID3D12GraphicsCommandList, (void **)&list);
    }
    if (SUCCEEDED(step)) {
        D3D12_RESOURCE_BARRIER b;
        memset(&b, 0, sizeof b);
        b.Type = D3D12_RESOURCE_BARRIER_TYPE_TRANSITION;
        b.Transition.pResource = buffer;
        b.Transition.Subresource = D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES;
        b.Transition.StateBefore = D3D12_RESOURCE_STATE_PRESENT;
        b.Transition.StateAfter = D3D12_RESOURCE_STATE_RENDER_TARGET;
        ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &b);
        float blue[4] = {0, 0, 1, 1};
        ID3D12GraphicsCommandList_ClearRenderTargetView(list, rtv, blue, 0, NULL);
        b.Transition.StateBefore = D3D12_RESOURCE_STATE_RENDER_TARGET;
        b.Transition.StateAfter = D3D12_RESOURCE_STATE_PRESENT;
        ID3D12GraphicsCommandList_ResourceBarrier(list, 1, &b);
        failed = "close";
        step = ID3D12GraphicsCommandList_Close(list);
    }
    if (SUCCEEDED(step)) {
        ID3D12CommandList *lists[] = {(ID3D12CommandList *)list};
        ID3D12CommandQueue_ExecuteCommandLists(queue, 1, lists);
        presenthr = IDXGISwapChain1_Present(sc, 1, 0);
        failed = "fence";
        step = ID3D12Device_CreateFence(dev, 0, D3D12_FENCE_FLAG_NONE, &IID_ID3D12Fence, (void **)&fence);
        if (SUCCEEDED(step)) {
            HANDLE e = CreateEventW(NULL, FALSE, FALSE, NULL);
            ID3D12CommandQueue_Signal(queue, fence, 1);
            ID3D12Fence_SetEventOnCompletion(fence, 1, e);
            WaitForSingleObject(e, 5000);
            CloseHandle(e);
            failed = "none";
        }
    }
    printf("{\"api\":\"d3d12\",\"create\":\"0x0\",\"levels\":\"0x%08lX\",\"level\":\"%s\",\"failedAt\":\"%s\","
           "\"step\":\"0x%08lX\",\"present\":\"0x%08lX\"}\n",
           (unsigned long)flhr, SUCCEEDED(flhr) ? level_name(fl.MaxSupportedFeatureLevel) : "none", failed,
           (unsigned long)step, (unsigned long)presenthr);
}

int main(int argc, char **argv) {
    int hold = argc > 2 && strcmp(argv[1], "--hold") == 0 ? atoi(argv[2]) : 0;
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WNDCLASSW wc;
    memset(&wc, 0, sizeof wc);
    wc.lpfnWndProc = proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.lpszClassName = L"osmates-graphics-probe";
    wc.hbrBackground = (HBRUSH)GetStockObject(BLACK_BRUSH);
    RegisterClassW(&wc);
#if defined(_M_ARM64EC)
    const char *code = "arm64ec";
#elif defined(_M_ARM64)
    const char *code = "arm64";
#elif defined(_M_X64)
    const char *code = "x64";
#else
    const char *code = "other";
#endif
    printf("{\"probe\":\"graphics\",\"code\":\"%s\"}\n", code);
    IDXGIFactory4 *factory = NULL;
    HRESULT fhr = CreateDXGIFactory1(&IID_IDXGIFactory4, (void **)&factory);
    if (SUCCEEDED(fhr)) {
        IDXGIAdapter1 *a = NULL;
        for (UINT i = 0; IDXGIFactory4_EnumAdapters1(factory, i, &a) != DXGI_ERROR_NOT_FOUND; i++) {
            print_adapter("dxgi", a);
            IDXGIAdapter1_Release(a);
        }
    } else {
        printf("{\"api\":\"dxgi\",\"factory\":\"0x%08lX\"}\n", (unsigned long)fhr);
    }
    fflush(stdout);
    d3d9ex();
    fflush(stdout);
    d3d11();
    fflush(stdout);
    d3d12(factory);
    fflush(stdout);
    ULONGLONG end = GetTickCount64() + (ULONGLONG)hold * 1000;
    ULONGLONG next = 0;
    while (GetTickCount64() < end) {
        MSG m;
        while (PeekMessageW(&m, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&m);
            DispatchMessageW(&m);
        }
        if (GetTickCount64() >= next) {
            next = GetTickCount64() + 500;
            if (d9dev) {
                IDirect3DDevice9Ex_Clear(d9dev, 0, NULL, D3DCLEAR_TARGET, D3DCOLOR_XRGB(255, 0, 0), 1.0f, 0);
                IDirect3DDevice9Ex_PresentEx(d9dev, NULL, NULL, NULL, NULL, 0);
            }
            if (d11rtv) {
                float green[4] = {0, 1, 0, 1};
                ID3D11DeviceContext_ClearRenderTargetView(d11ctx, d11rtv, green);
                IDXGISwapChain_Present(d11sc, 1, 0);
            }
        }
        Sleep(15);
    }
    printf("{\"probe\":\"graphics\",\"done\":true}\n");
    return 0;
}
