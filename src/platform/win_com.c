// COM slot helpers for interfaces declared by hand in Zig (@cImport only provides the
// vtables; calling them needs `->lpVtbl->Method` indirection, which we wrap in C).
#include "win_com.h"
#include <math.h>
#include <wincodec.h>
#include "win_mf.h"

// ----- DXGI ---------------------------------------------------------------
HRESULT fwp_dxgi_create_factory(IDXGIFactory2 **out) {
    IDXGIFactory2 *f = NULL;
    HRESULT hr = CreateDXGIFactory1(&IID_IDXGIFactory2, (void **)&f);
    *out = f;
    return hr;
}

HRESULT fwp_dxgi_adapter_luid(IDXGIAdapter1 *adapter, LUID *out) {
    DXGI_ADAPTER_DESC1 desc;
    HRESULT hr = adapter->lpVtbl->GetDesc1(adapter, &desc);
    if (SUCCEEDED(hr)) *out = desc.AdapterLuid;
    return hr;
}

HRESULT fwp_dxgi_factory_enum_adapters1(IDXGIFactory2 *factory, UINT index, IDXGIAdapter1 **out) {
    return factory->lpVtbl->EnumAdapters1(factory, index, out);
}

HRESULT fwp_dxgi_factory_adapter_for_output(IDXGIFactory2 *factory, HMONITOR monitor, IDXGIAdapter1 **out) {
    IDXGIAdapter1 *adapter = NULL;
    for (UINT i = 0; factory->lpVtbl->EnumAdapters1(factory, i, &adapter) == S_OK; i++) {
        for (UINT j = 0;; j++) {
            IDXGIOutput *output = NULL;
            if (adapter->lpVtbl->EnumOutputs(adapter, j, &output) != S_OK) break;
            DXGI_OUTPUT_DESC desc;
            HRESULT dhr = output->lpVtbl->GetDesc(output, &desc);
            output->lpVtbl->Release(output);
            if (SUCCEEDED(dhr) && desc.Monitor == monitor) {
                *out = adapter;
                return S_OK;
            }
        }
        adapter->lpVtbl->Release(adapter);
    }
    *out = NULL;
    return E_FAIL;
}

HRESULT fwp_dxgi_swapchain_create(IDXGIFactory2 *factory, ID3D11Device *device, HWND hwnd,
                                  UINT width, UINT height, DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out) {
    desc->Width = width;
    desc->Height = height;
    desc->Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc->SampleDesc.Count = 1;
    desc->SampleDesc.Quality = 0;
    desc->BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc->BufferCount = 2;
    desc->Scaling = DXGI_SCALING_STRETCH;
    desc->SwapEffect = DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL;
    desc->AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    desc->Flags = 0;
    return factory->lpVtbl->CreateSwapChainForHwnd(factory, (IUnknown *)device, hwnd, desc, NULL, NULL, out);
}

HRESULT fwp_dxgi_swapchain_present(IDXGISwapChain1 *swap, UINT sync_interval) {
    return swap->lpVtbl->Present(swap, sync_interval, 0);
}

HRESULT fwp_dxgi_swapchain_buffer(IDXGISwapChain1 *swap, UINT index, REFIID iid, void **out) {
    return swap->lpVtbl->GetBuffer(swap, index, iid, out);
}

HRESULT fwp_dxgi_swapchain_resize(IDXGISwapChain1 *swap, UINT width, UINT height) {
    return swap->lpVtbl->ResizeBuffers(swap, 0, width, height, DXGI_FORMAT_UNKNOWN, 0);
}

void fwp_dxgi_swapchain_release(IDXGISwapChain1 *swap) { if (swap) swap->lpVtbl->Release(swap); }

// ----- D3D11 --------------------------------------------------------------
HRESULT fwp_d3d11_create_device(IDXGIAdapter1 *adapter, ID3D11Device **device, ID3D11DeviceContext **context) {
    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
#if defined(_DEBUG)
    flags |= D3D11_CREATE_DEVICE_DEBUG;
#endif
    D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0, D3D_FEATURE_LEVEL_10_1 };
    D3D_FEATURE_LEVEL got;
    return D3D11CreateDevice((IDXGIAdapter *)adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL, flags, levels,
                             sizeof(levels) / sizeof(levels[0]), D3D11_SDK_VERSION, device, &got, context);
}

HRESULT fwp_d3d11_create_texture2d(ID3D11Device *device, const D3D11_TEXTURE2D_DESC *desc,
                                   const D3D11_SUBRESOURCE_DATA *initial, ID3D11Texture2D **out) {
    return device->lpVtbl->CreateTexture2D(device, desc, initial, out);
}

HRESULT fwp_d3d11_create_shader_resource_view(ID3D11Device *device, ID3D11Resource *res,
                                              const D3D11_SHADER_RESOURCE_VIEW_DESC *desc, ID3D11ShaderResourceView **out) {
    return device->lpVtbl->CreateShaderResourceView(device, res, desc, out);
}

HRESULT fwp_d3d11_create_render_target_view(ID3D11Device *device, ID3D11Resource *res,
                                            const D3D11_RENDER_TARGET_VIEW_DESC *desc, ID3D11RenderTargetView **out) {
    return device->lpVtbl->CreateRenderTargetView(device, res, desc, out);
}

HRESULT fwp_d3d11_create_blend_state(ID3D11Device *device, const D3D11_BLEND_DESC *desc, ID3D11BlendState **out) {
    return device->lpVtbl->CreateBlendState(device, desc, out);
}

HRESULT fwp_d3d11_create_rasterizer_state(ID3D11Device *device, const D3D11_RASTERIZER_DESC *desc, ID3D11RasterizerState **out) {
    return device->lpVtbl->CreateRasterizerState(device, desc, out);
}

HRESULT fwp_d3d11_create_sampler_state(ID3D11Device *device, const D3D11_SAMPLER_DESC *desc, ID3D11SamplerState **out) {
    return device->lpVtbl->CreateSamplerState(device, desc, out);
}

HRESULT fwp_d3d11_create_buffer(ID3D11Device *device, const D3D11_BUFFER_DESC *desc, const D3D11_SUBRESOURCE_DATA *initial, ID3D11Buffer **out) {
    return device->lpVtbl->CreateBuffer(device, desc, initial, out);
}

HRESULT fwp_d3d11_create_vertex_shader(ID3D11Device *device, const void *bytecode, SIZE_T len, ID3D11VertexShader **out) {
    return device->lpVtbl->CreateVertexShader(device, bytecode, len, NULL, out);
}

HRESULT fwp_d3d11_create_pixel_shader(ID3D11Device *device, const void *bytecode, SIZE_T len, ID3D11PixelShader **out) {
    return device->lpVtbl->CreatePixelShader(device, bytecode, len, NULL, out);
}

HRESULT fwp_d3d11_create_input_layout(ID3D11Device *device, const D3D11_INPUT_ELEMENT_DESC *elements, UINT count,
                                      const void *bytecode, SIZE_T len, ID3D11InputLayout **out) {
    return device->lpVtbl->CreateInputLayout(device, elements, count, bytecode, len, out);
}

void fwp_d3d11_set_rtv(ID3D11DeviceContext *ctx, ID3D11RenderTargetView *rtv, ID3D11DepthStencilView *dsv) {
    ctx->lpVtbl->OMSetRenderTargets(ctx, 1, &rtv, dsv);
}

void fwp_d3d11_clear_rtv(ID3D11DeviceContext *ctx, ID3D11RenderTargetView *rtv, const FLOAT color[4]) {
    if (rtv) ctx->lpVtbl->ClearRenderTargetView(ctx, rtv, color);
}

void fwp_d3d11_set_vs(ID3D11DeviceContext *ctx, ID3D11VertexShader *vs) {
    ctx->lpVtbl->VSSetShader(ctx, vs, NULL, 0);
}

void fwp_d3d11_set_ps(ID3D11DeviceContext *ctx, ID3D11PixelShader *ps) {
    ctx->lpVtbl->PSSetShader(ctx, ps, NULL, 0);
}

void fwp_d3d11_set_input_layout(ID3D11DeviceContext *ctx, ID3D11InputLayout *layout) {
    ctx->lpVtbl->IASetInputLayout(ctx, layout);
}

void fwp_d3d11_ia_set_vertex_buffers(ID3D11DeviceContext *ctx, UINT count, ID3D11Buffer *const *buffers, const UINT *strides, const UINT *offsets) {
    ctx->lpVtbl->IASetVertexBuffers(ctx, 0, count, buffers, strides, offsets);
}

void fwp_d3d11_ia_set_index_buffer(ID3D11DeviceContext *ctx, ID3D11Buffer *buffer, DXGI_FORMAT format, UINT offset) {
    ctx->lpVtbl->IASetIndexBuffer(ctx, buffer, format, offset);
}

void fwp_d3d11_ia_set_topology(ID3D11DeviceContext *ctx, D3D11_PRIMITIVE_TOPOLOGY topology) {
    ctx->lpVtbl->IASetPrimitiveTopology(ctx, topology);
}

void fwp_d3d11_draw(ID3D11DeviceContext *ctx, UINT vertex_count, UINT start) {
    ctx->lpVtbl->Draw(ctx, vertex_count, start);
}

void fwp_d3d11_draw_indexed(ID3D11DeviceContext *ctx, UINT index_count, UINT start, INT base_vertex) {
    ctx->lpVtbl->DrawIndexed(ctx, index_count, start, base_vertex);
}

void fwp_d3d11_ps_set_shader_resources(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11ShaderResourceView *const *srvs) {
    ctx->lpVtbl->PSSetShaderResources(ctx, start, count, srvs);
}

void fwp_d3d11_ps_set_samplers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11SamplerState *const *samplers) {
    ctx->lpVtbl->PSSetSamplers(ctx, start, count, samplers);
}

void fwp_d3d11_ps_set_constant_buffers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11Buffer *const *buffers) {
    ctx->lpVtbl->PSSetConstantBuffers(ctx, start, count, buffers);
}

void fwp_d3d11_vs_set_constant_buffers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11Buffer *const *buffers) {
    ctx->lpVtbl->VSSetConstantBuffers(ctx, start, count, buffers);
}

void fwp_d3d11_om_set_blend_state(ID3D11DeviceContext *ctx, ID3D11BlendState *state, const FLOAT blend_factor[4], UINT sample_mask, BOOL enable) {
    ctx->lpVtbl->OMSetBlendState(ctx, state, blend_factor, sample_mask);
    (void)enable;
}

void fwp_d3d11_rs_set_state(ID3D11DeviceContext *ctx, ID3D11RasterizerState *state) {
    ctx->lpVtbl->RSSetState(ctx, state);
}

void fwp_d3d11_flush(ID3D11DeviceContext *ctx) { ctx->lpVtbl->Flush(ctx); }

HRESULT fwp_d3d11_map(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT subresource, D3D11_MAP type, UINT flags, D3D11_MAPPED_SUBRESOURCE *out) {
    return ctx->lpVtbl->Map(ctx, res, subresource, type, flags, out);
}

void fwp_d3d11_unmap(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT subresource) {
    ctx->lpVtbl->Unmap(ctx, res, subresource);
}

void fwp_d3d11_set_viewport(ID3D11DeviceContext *ctx, FLOAT width, FLOAT height) {
    D3D11_VIEWPORT vp;
    vp.TopLeftX = 0;
    vp.TopLeftY = 0;
    vp.Width = width;
    vp.Height = height;
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;
    ctx->lpVtbl->RSSetViewports(ctx, 1, &vp);
}

void fwp_d3d11_update_subresource(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT sub, const D3D11_BOX *box,
                                  const void *data, UINT row_pitch, UINT depth_pitch) {
    ctx->lpVtbl->UpdateSubresource(ctx, res, sub, box, data, row_pitch, depth_pitch);
}

// ----- Desktop integration -------------------------------------------------

HWND fwp_find_workerw(void) {
    HWND progman = FindWindowW(L"Progman", NULL);
    if (progman == NULL) return NULL;
    // 0x052C = WM_SPAWN_WORKER; makes Explorer create the WorkerW behind the icons.
    DWORD_PTR result = 0;
    SendMessageTimeoutW(progman, 0x052C, 0, 0, SMTO_NORMAL, 1000, &result);
    HWND worker = NULL;
    HWND child = FindWindowExW(NULL, NULL, L"WorkerW", NULL);
    while (child != NULL) {
        HWND shell = FindWindowExW(child, NULL, L"SHELLDLL_DefView", NULL);
        if (shell == NULL) {
            worker = child;
        } else {
            worker = NULL;
        }
        child = FindWindowExW(NULL, child, L"WorkerW", NULL);
    }
    return worker;
}

BOOL fwp_attach_to_desktop(HWND hwnd) {
    HWND worker = fwp_find_workerw();
    if (worker == NULL) return FALSE;
    return SetParent(hwnd, worker) != NULL;
}

BOOL fwp_cover_monitor(HWND hwnd, HMONITOR monitor) {
    MONITORINFO mi;
    mi.cbSize = sizeof(mi);
    if (!GetMonitorInfoW(monitor, &mi)) return FALSE;
    return SetWindowPos(hwnd, HWND_BOTTOM, mi.rcMonitor.left, mi.rcMonitor.top,
                        mi.rcMonitor.right - mi.rcMonitor.left, mi.rcMonitor.bottom - mi.rcMonitor.top,
                        SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

HMONITOR fwp_monitor_at_point(POINT pt) {
    return MonitorFromPoint(pt, MONITOR_DEFAULTTONEAREST);
}

HMONITOR fwp_primary_monitor(void) {
    POINT zero = { 0, 0 };
    return MonitorFromPoint(zero, MONITOR_DEFAULTTOPRIMARY);
}

static BOOL CALLBACK fwp_monitor_cb(HMONITOR monitor, HDC hdc, LPRECT rect, LPARAM data) {
    (void)hdc;
    (void)rect;
    struct { HMONITOR *out; int max; int count; } *acc = (void *)data;
    if (acc->count < acc->max) {
        acc->out[acc->count] = monitor;
    }
    acc->count++;
    return TRUE;
}

int fwp_enum_monitors(HMONITOR *out, int max) {
    struct { HMONITOR *out; int max; int count; } acc = { out, max, 0 };
    EnumDisplayMonitors(NULL, NULL, fwp_monitor_cb, (LPARAM)&acc);
    return acc.count < max ? acc.count : max;
}

BOOL fwp_monitor_rect(HMONITOR monitor, RECT *out) {
    MONITORINFO mi;
    mi.cbSize = sizeof(mi);
    if (!GetMonitorInfoW(monitor, &mi)) return FALSE;
    *out = mi.rcMonitor;
    return TRUE;
}

BOOL fwp_virtual_desktop_rect(RECT *out) {
    return GetWindowRect(GetDesktopWindow(), out);
}

void fwp_show_no_activate(HWND hwnd, BOOL show) {
    ShowWindow(hwnd, show ? SW_SHOWNOACTIVATE : SW_HIDE);
}

void fwp_show_window(HWND hwnd) {
    ShowWindow(hwnd, SW_SHOW);
    UpdateWindow(hwnd);
    SetForegroundWindow(hwnd);
}

BOOL fwp_is_composition_enabled(void) {
    BOOL enabled = FALSE;
    if (SUCCEEDED(DwmIsCompositionEnabled(&enabled))) return enabled;
    return FALSE;
}

void fwp_apply_immersive_dark(HWND hwnd, BOOL dark) {
    fwp_dwm_dark_mode(hwnd, dark);
}

void fwp_extend_frame(HWND hwnd) {
    MARGINS m = { -1, -1, -1, -1 };
    DwmExtendFrameIntoClientArea(hwnd, &m);
}

void fwp_attach_console(void) {
    if (GetConsoleWindow() != NULL) SetConsoleOutputCP(CP_UTF8);
    if (!AttachConsole(ATTACH_PARENT_PROCESS)) {
        if (GetConsoleWindow() != NULL) SetConsoleOutputCP(CP_UTF8);
        return;
    }
    SetConsoleOutputCP(CP_UTF8);
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (out == NULL || out == INVALID_HANDLE_VALUE) {
        HANDLE file = CreateFileW(L"CONOUT$", GENERIC_WRITE, FILE_SHARE_WRITE, NULL,
                                 OPEN_EXISTING, 0, NULL);
        if (file != INVALID_HANDLE_VALUE) SetStdHandle(STD_OUTPUT_HANDLE, file);
    }
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    if (err == NULL || err == INVALID_HANDLE_VALUE) {
        HANDLE file = CreateFileW(L"CONOUT$", GENERIC_WRITE, FILE_SHARE_WRITE, NULL,
                                 OPEN_EXISTING, 0, NULL);
        if (file != INVALID_HANDLE_VALUE) SetStdHandle(STD_ERROR_HANDLE, file);
    }
}

// --- application icon -------------------------------------------------------
// Drawn at runtime: an ember on graphite. No .ico asset and no windres step
// (zig has no resource compiler), so the exe stays a single file.

static void fwp_put_px(BYTE *px, int w, int x, int y, float r, float g, float b, float a) {
    if (x < 0 || y < 0 || x >= w) return;
    BYTE *p = px + ((size_t)y * (size_t)w + (size_t)x) * 4;
    float ia = 1.0f - a;
    p[0] = (BYTE)(b * a * 255.0f + p[0] * ia); // BGRA in a DIB
    p[1] = (BYTE)(g * a * 255.0f + p[1] * ia);
    p[2] = (BYTE)(r * a * 255.0f + p[2] * ia);
    p[3] = (BYTE)(a * 255.0f + p[3] * ia);
}

HICON fwp_load_icon_amber(UINT size) {
    if (size < 16 || size > 256) size = 64;
    const int w = (int)size, h = (int)size;
    BITMAPV5HEADER bh;
    ZeroMemory(&bh, sizeof(bh));
    bh.bV5Size = sizeof(bh);
    bh.bV5Width = w;
    bh.bV5Height = -h; // top-down
    bh.bV5Planes = 1;
    bh.bV5BitCount = 32;
    bh.bV5Compression = BI_BITFIELDS;
    bh.bV5RedMask = 0x00FF0000;
    bh.bV5GreenMask = 0x0000FF00;
    bh.bV5BlueMask = 0x000000FF;
    bh.bV5AlphaMask = 0xFF000000;

    HDC screen = GetDC(NULL);
    void *bits = NULL;
    HBITMAP color = CreateDIBSection(screen, (BITMAPINFO *)&bh, DIB_RGB_COLORS, &bits, NULL, 0);
    HBITMAP mask = CreateBitmap(w, h, 1, 1, NULL);
    if (!color || !mask || !bits) {
        if (color) DeleteObject(color);
        if (mask) DeleteObject(mask);
        ReleaseDC(NULL, screen);
        return NULL;
    }
    BYTE *px = (BYTE *)bits;
    ZeroMemory(px, (size_t)w * (size_t)h * 4);

    // Graphite rounded square + radial ember glow in the middle.
    const float cx = w * 0.5f, cy = h * 0.5f;
    const float radius = w * 0.36f;
    const float corner = w * 0.22f;
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            float pxf = (float)x + 0.5f, pyf = (float)y + 0.5f;
            // signed distance to a rounded rectangle
            float dx = fabsf(pxf - cx) - (w * 0.5f - corner);
            float dy = fabsf(pyf - cy) - (h * 0.5f - corner);
            float outside = sqrtf(fmaxf(dx, 0.0f) * fmaxf(dx, 0.0f) + fmaxf(dy, 0.0f) * fmaxf(dy, 0.0f));
            float inside = fminf(fmaxf(dx, dy), 0.0f);
            float sd = outside + inside - corner;
            float shape = fminf(fmaxf(0.5f - sd, 0.0f), 1.0f);
            float d = sqrtf((pxf - cx) * (pxf - cx) + (pyf - cy) * (pyf - cy));
            float glow = fminf(fmaxf(1.0f - (d - radius * 0.35f) / (radius * 0.75f), 0.0f), 1.0f);
            glow = glow * glow * 0.55f;
            float core = fminf(fmaxf(1.0f - d / (radius * 0.5f), 0.0f), 1.0f);
            float r = 0.09f + glow * 0.85f + core * 0.15f;
            float g = 0.10f + glow * 0.52f + core * 0.22f;
            float b = 0.12f + glow * 0.10f + core * 0.05f;
            if (r > 1.0f) r = 1.0f;
            if (g > 1.0f) g = 1.0f;
            if (b > 1.0f) b = 1.0f;
            fwp_put_px(px, w, x, y, r, g, b, shape);
        }
    }

    ICONINFO ii;
    ZeroMemory(&ii, sizeof(ii));
    ii.fIcon = TRUE;
    ii.hbmMask = mask;
    ii.hbmColor = color;
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(color);
    DeleteObject(mask);
    ReleaseDC(NULL, screen);
    return icon;
}

void fwp_set_hwnd_icon(HWND hwnd, HINSTANCE inst, int resource) {
    HICON icon = LoadIconW(inst, MAKEINTRESOURCEW(resource));
    if (icon) {
        SendMessageW(hwnd, WM_SETICON, ICON_BIG, (LPARAM)icon);
        SendMessageW(hwnd, WM_SETICON, ICON_SMALL, (LPARAM)icon);
    }
}

LRESULT fwp_def_window_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    return DefWindowProcW(hwnd, msg, wparam, lparam);
}

BOOL fwp_run_hidden(const WCHAR *file, const WCHAR *args) {
    HINSTANCE r = ShellExecuteW(NULL, NULL, file, args, NULL, SW_HIDE);
    return (INT_PTR)r > 32;
}

BOOL fwp_appdata_path(char *out, DWORD out_len) {
    WCHAR buf[1024];
    DWORD n = GetEnvironmentVariableW(L"APPDATA", buf, (DWORD)(sizeof(buf) / sizeof(buf[0])));
    if (n == 0 || n >= sizeof(buf) / sizeof(buf[0])) return FALSE;
    return WideCharToMultiByte(CP_UTF8, 0, buf, -1, out, (int)out_len, NULL, NULL) > 0;
}

BOOL fwp_steam_path_from_registry(char *out, DWORD out_len) {
    HKEY key = NULL;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, L"Software\\Valve\\Steam", 0, KEY_READ, &key) == ERROR_SUCCESS) {
        WCHAR buf[1024];
        DWORD size = sizeof(buf);
        DWORD type = 0;
        LSTATUS st = RegQueryValueExW(key, L"SteamPath", NULL, &type, (BYTE *)buf, &size);
        RegCloseKey(key);
        if (st == ERROR_SUCCESS && type == REG_SZ) {
            int n = WideCharToMultiByte(CP_UTF8, 0, buf, -1, out, (int)out_len, NULL, NULL);
            return n > 0;
        }
    }
    if (RegOpenKeyExW(HKEY_LOCAL_MACHINE, L"SOFTWARE\WOW6432Node\Valve\Steam", 0, KEY_READ, &key) == ERROR_SUCCESS) {
        WCHAR buf[1024];
        DWORD size = sizeof(buf);
        DWORD type = 0;
        LSTATUS st = RegQueryValueExW(key, L"InstallPath", NULL, &type, (BYTE *)buf, &size);
        RegCloseKey(key);
        if (st == ERROR_SUCCESS && type == REG_SZ) {
            int n = WideCharToMultiByte(CP_UTF8, 0, buf, -1, out, (int)out_len, NULL, NULL);
            return n > 0;
        }
    }
    return FALSE;
}

HINSTANCE fwp_instance(void) {
    return GetModuleHandleW(NULL);
}

BOOL fwp_peek_message(MSG *msg) {
    return PeekMessageW(msg, NULL, 0, 0, PM_REMOVE);
}

BOOL fwp_translate_dispatch(MSG *msg) {
    TranslateMessage(msg);
    DispatchMessageW(msg);
    return TRUE;
}

void fwp_wait_message(void) {
    MSG msg;
    GetMessageW(&msg, NULL, 0, 0);
    TranslateMessage(&msg);
    DispatchMessageW(&msg);
}

UINT fwp_register_window_class(const WCHAR *name, WNDPROC proc) {
    WNDCLASSEXW wc;
    memset(&wc, 0, sizeof(wc));
    wc.cbSize = sizeof(wc);
    wc.style = CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS;
    wc.lpfnWndProc = proc;
    wc.hInstance = GetModuleHandleW(NULL);
    wc.hCursor = LoadCursorW(NULL, IDC_ARROW);
    wc.hbrBackground = NULL;
    wc.lpszClassName = name;
    wc.hIcon = LoadIconW(wc.hInstance, MAKEINTRESOURCEW(1));
    if (!wc.hIcon) wc.hIcon = fwp_load_icon_amber(64);
    wc.hIconSm = wc.hIcon;
    return RegisterClassExW(&wc);
}

HWND fwp_create_window(const WCHAR *class_name, const WCHAR *title, DWORD style, DWORD ex_style,
                       int x, int y, int w, int h) {
    return CreateWindowExW(ex_style, class_name, title, style, x, y, w, h, NULL, NULL,
                           GetModuleHandleW(NULL), NULL);
}

void fwp_set_cursor(int cursor_id) {
    SetCursor(LoadCursorW(NULL, MAKEINTRESOURCEW(cursor_id)));
}

// ----- WIC -----------------------------------------------------------------

HRESULT fwp_wic_load_bgra(const WCHAR *path, UINT max_dim, BYTE **pixels, UINT *width, UINT *height, UINT *stride) {
    IWICImagingFactory *factory = NULL;
    IWICBitmapDecoder *decoder = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *converter = NULL;
    IWICBitmapScaler *scaler = NULL;
    IWICBitmapSource *source = NULL;
    UINT w = 0, h = 0;
    HRESULT hr = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, (void **)&factory);
    if (FAILED(hr)) return hr;
    hr = factory->lpVtbl->CreateDecoderFromFilename(factory, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand, &decoder);
    if (FAILED(hr)) goto done;
    hr = decoder->lpVtbl->GetFrame(decoder, 0, &frame);
    if (FAILED(hr)) goto done;
    hr = frame->lpVtbl->GetSize(frame, &w, &h);
    if (FAILED(hr) || w == 0 || h == 0) { hr = E_FAIL; goto done; }
    source = (IWICBitmapSource *)frame;
    source->lpVtbl->AddRef(source);
    if (max_dim > 0 && (w > max_dim || h > max_dim)) {
        FLOAT scale = (FLOAT)max_dim / (FLOAT)(w > h ? w : h);
        UINT tw = (UINT)(w * scale), th = (UINT)(h * scale);
        if (tw == 0) tw = 1;
        if (th == 0) th = 1;
        hr = factory->lpVtbl->CreateBitmapScaler(factory, &scaler);
        if (SUCCEEDED(hr)) hr = scaler->lpVtbl->Initialize(scaler, source, tw, th, WICBitmapInterpolationModeFant);
        if (SUCCEEDED(hr)) {
            source->lpVtbl->Release(source);
            source = (IWICBitmapSource *)scaler;
            source->lpVtbl->AddRef(source);
        }
        w = tw;
        h = th;
    }
    hr = factory->lpVtbl->CreateFormatConverter(factory, &converter);
    if (FAILED(hr)) goto done;
    hr = converter->lpVtbl->Initialize(converter, source, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom);
    if (FAILED(hr)) goto done;
    {
        UINT stride_bytes = w * 4;
        BYTE *buf = (BYTE *)CoTaskMemAlloc((SIZE_T)stride_bytes * h);
        if (buf == NULL) { hr = E_OUTOFMEMORY; goto done; }
        hr = converter->lpVtbl->CopyPixels(converter, NULL, stride_bytes, stride_bytes * h, buf);
        if (FAILED(hr)) { CoTaskMemFree(buf); goto done; }
        *pixels = buf;
        *width = w;
        *height = h;
        *stride = stride_bytes;
    }
done:
    if (source) source->lpVtbl->Release(source);
    if (converter) converter->lpVtbl->Release(converter);
    if (scaler) scaler->lpVtbl->Release(scaler);
    if (frame) frame->lpVtbl->Release(frame);
    if (decoder) decoder->lpVtbl->Release(decoder);
    if (factory) factory->lpVtbl->Release(factory);
    return hr;
}

HRESULT fwp_d3d11_immediate_context(ID3D11Device *device, ID3D11DeviceContext **out) {
    device->lpVtbl->GetImmediateContext(device, out);
    return S_OK;
}

// ----- D2D1 ---------------------------------------------------------------
// mingw's d2d1_1.h puts the D2D1.1 vtables next to the D2D1 ones but nests the older
// method tables (Base/Base.Base/...) inside them; the calls below therefore reach
// through the correct nesting level explicitly.
HRESULT fwp_d2d_create_factory(ID2D1Factory1 **out) {
    ID2D1Factory *f = NULL;
    HRESULT hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &IID_ID2D1Factory1, NULL, (void **)&f);
    *out = (ID2D1Factory1 *)f;
    return hr;
}

HRESULT fwp_d2d_create_device_context(ID3D11Device *device, ID2D1Factory1 *factory, ID2D1DeviceContext **out) {
    IDXGIDevice *dxgi_device = NULL;
    ID2D1Device *d2d_device = NULL;
    HRESULT hr = device->lpVtbl->QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi_device);
    if (FAILED(hr)) return hr;
    hr = factory->lpVtbl->CreateDevice(factory, dxgi_device, &d2d_device);
    dxgi_device->lpVtbl->Release(dxgi_device);
    if (FAILED(hr)) return hr;
    hr = d2d_device->lpVtbl->CreateDeviceContext(d2d_device, D2D1_DEVICE_CONTEXT_OPTIONS_NONE, out);
    d2d_device->lpVtbl->Base.Base.Release((IUnknown *)d2d_device);
    return hr;
}

HRESULT fwp_d2d_create_device(ID2D1Factory1 *factory, ID3D11Device *device, ID2D1Device **out) {
    IDXGIDevice *dxgi_device = NULL;
    HRESULT hr = device->lpVtbl->QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi_device);
    if (FAILED(hr)) return hr;
    hr = factory->lpVtbl->CreateDevice(factory, dxgi_device, out);
    dxgi_device->lpVtbl->Release(dxgi_device);
    return hr;
}

HRESULT fwp_d2d_device_create_context(ID2D1Device *device, ID2D1DeviceContext **out) {
    return device->lpVtbl->CreateDeviceContext(device, D2D1_DEVICE_CONTEXT_OPTIONS_NONE, out);
}

HRESULT fwp_d2d_create_bitmap_from_texture(ID2D1DeviceContext *ctx, ID3D11Texture2D *texture, ID2D1Bitmap1 **out) {
    IDXGISurface *surface = NULL;
    HRESULT hr = texture->lpVtbl->QueryInterface(texture, &IID_IDXGISurface, (void **)&surface);
    if (FAILED(hr)) return hr;
    D2D1_BITMAP_PROPERTIES1 props;
    props.pixelFormat.format = DXGI_FORMAT_B8G8R8A8_UNORM;
    props.pixelFormat.alphaMode = D2D1_ALPHA_MODE_IGNORE;
    props.dpiX = 96.0f;
    props.dpiY = 96.0f;
    props.bitmapOptions = D2D1_BITMAP_OPTIONS_NONE;
    props.colorContext = NULL;
    hr = ctx->lpVtbl->CreateBitmapFromDxgiSurface(ctx, surface, &props, out);
    surface->lpVtbl->Release(surface);
    return hr;
}

HRESULT fwp_d2d_create_bitmap_from_dxgi(ID2D1DeviceContext *ctx, IDXGISurface *surface, ID2D1Bitmap1 **out) {
    D2D1_BITMAP_PROPERTIES1 props = { 0 };
    props.pixelFormat.format = DXGI_FORMAT_B8G8R8A8_UNORM;
    props.pixelFormat.alphaMode = D2D1_ALPHA_MODE_IGNORE;
    props.bitmapOptions = D2D1_BITMAP_OPTIONS_TARGET | D2D1_BITMAP_OPTIONS_CANNOT_DRAW;
    props.dpiX = 96.0f;
    props.dpiY = 96.0f;
    return ctx->lpVtbl->CreateBitmapFromDxgiSurface(ctx, surface, &props, out);
}

HRESULT fwp_d2d_create_sample_bitmap(ID2D1DeviceContext *ctx, const void *pixels, UINT width, UINT height, UINT stride, ID2D1Bitmap1 **out) {
    D2D1_BITMAP_PROPERTIES1 props = { 0 };
    props.pixelFormat.format = DXGI_FORMAT_B8G8R8A8_UNORM;
    props.pixelFormat.alphaMode = D2D1_ALPHA_MODE_PREMULTIPLIED;
    props.bitmapOptions = D2D1_BITMAP_OPTIONS_NONE;
    props.dpiX = 96.0f;
    props.dpiY = 96.0f;
    return ctx->lpVtbl->CreateBitmap(ctx, (D2D1_SIZE_U){ width, height }, pixels, stride, &props, out);
}

struct ID2D1Image;
void fwp_d2d_set_target(ID2D1DeviceContext *ctx, ID2D1Bitmap1 *target) {
    ctx->lpVtbl->SetTarget(ctx, (struct ID2D1Image *)target);
}

void fwp_d2d_set_scale(ID2D1DeviceContext *ctx, FLOAT scale) {
    D2D1_MATRIX_3X2_F m;
    m._11 = scale;
    m._12 = 0.0f;
    m._21 = 0.0f;
    m._22 = scale;
    m._31 = 0.0f;
    m._32 = 0.0f;
    ctx->lpVtbl->Base.SetTransform((ID2D1RenderTarget *)ctx, &m);
}

HRESULT fwp_dxgi_device_from_d2d(ID2D1DeviceContext *ctx, ID3D11Device **out) {
    (void)ctx;
    // D2D device contexts do not hand out their DXGI device directly in mingw's C
    // headers; create a standalone device on the same adapter instead (shared LUID).
    IDXGIFactory2 *factory = NULL;
    IDXGIAdapter1 *adapter = NULL;
    ID3D11Device *device = NULL;
    ID3D11DeviceContext *context = NULL;
    HRESULT hr = fwp_dxgi_create_factory(&factory);
    if (FAILED(hr)) return hr;
    hr = fwp_dxgi_factory_enum_adapters1(factory, 0, &adapter);
    factory->lpVtbl->Release(factory);
    if (FAILED(hr)) return hr;
    hr = fwp_d3d11_create_device(adapter, &device, &context);
    adapter->lpVtbl->Release(adapter);
    if (SUCCEEDED(hr)) {
        context->lpVtbl->Release(context);
        *out = device;
    }
    return hr;
}

// mingw does not define IID_IDWriteFactory in an import library, so use the literal.
static const IID FWP_IID_IDWriteFactory = { 0xb859ee5a, 0xd838, 0x4b5b, { 0xa2, 0xe8, 0x1a, 0xdc, 0x7d, 0x93, 0xdb, 0x48 } };

HRESULT fwp_dwrite_create_factory(IDWriteFactory **out) {
    return DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, &FWP_IID_IDWriteFactory, (IUnknown **)out);
}

HRESULT fwp_dwrite_create_text_format(IDWriteFactory *f, const WCHAR *family, FLOAT size, int weight,
                                      IDWriteTextFormat **out) {
    return f->lpVtbl->CreateTextFormat(f, family, NULL, (DWRITE_FONT_WEIGHT)weight, DWRITE_FONT_STYLE_NORMAL,
                                       DWRITE_FONT_STRETCH_NORMAL, size, L"en-us", out);
}

void fwp_dwrite_set_alignment(IDWriteTextFormat *fmt, int text_alignment, int paragraph_alignment) {
    fmt->lpVtbl->SetTextAlignment(fmt, (DWRITE_TEXT_ALIGNMENT)text_alignment);
    fmt->lpVtbl->SetParagraphAlignment(fmt, (DWRITE_PARAGRAPH_ALIGNMENT)paragraph_alignment);
}

void fwp_d2d_begin_draw(ID2D1DeviceContext *ctx) {
    ctx->lpVtbl->Base.BeginDraw((ID2D1RenderTarget *)ctx);
}

HRESULT fwp_d2d_end_draw(ID2D1DeviceContext *ctx) {
    return ctx->lpVtbl->Base.EndDraw((ID2D1RenderTarget *)ctx, NULL, NULL);
}

void fwp_d2d_clear(ID2D1DeviceContext *ctx, D2D1_COLOR_F color) {
    ctx->lpVtbl->Base.Clear((ID2D1RenderTarget *)ctx, &color);
}

void fwp_d2d_draw_bitmap(ID2D1DeviceContext *ctx, ID2D1Bitmap1 *bmp, D2D1_RECT_F dest, D2D1_RECT_F src, FLOAT opacity) {
    ctx->lpVtbl->Base.DrawBitmap((ID2D1RenderTarget *)ctx, (ID2D1Bitmap *)bmp, &dest, opacity,
                                 D2D1_BITMAP_INTERPOLATION_MODE_LINEAR, &src);
}

void fwp_d2d_fill_rect(ID2D1DeviceContext *ctx, D2D1_RECT_F rect, FLOAT radius, ID2D1SolidColorBrush *brush) {
    ID2D1RenderTarget *rt = (ID2D1RenderTarget *)ctx;
    if (radius <= 0.5f) {
        rt->lpVtbl->FillRectangle(rt, &rect, (ID2D1Brush *)brush);
    } else {
        D2D1_ROUNDED_RECT rr = { rect, radius, radius };
        rt->lpVtbl->FillRoundedRectangle(rt, &rr, (ID2D1Brush *)brush);
    }
}

void fwp_d2d_draw_rect(ID2D1DeviceContext *ctx, D2D1_RECT_F rect, FLOAT radius, ID2D1SolidColorBrush *brush, FLOAT width) {
    ID2D1RenderTarget *rt = (ID2D1RenderTarget *)ctx;
    if (radius <= 0.5f) {
        rt->lpVtbl->DrawRectangle(rt, &rect, (ID2D1Brush *)brush, width, NULL);
    } else {
        D2D1_ROUNDED_RECT rr = { rect, radius, radius };
        rt->lpVtbl->DrawRoundedRectangle(rt, &rr, (ID2D1Brush *)brush, width, NULL);
    }
}

void fwp_d2d_draw_text(ID2D1DeviceContext *ctx, const WCHAR *text, UINT len, IDWriteTextFormat *fmt, D2D1_RECT_F rect, ID2D1SolidColorBrush *brush) {
    ctx->lpVtbl->Base.DrawText((ID2D1RenderTarget *)ctx, text, len, fmt, &rect, (ID2D1Brush *)brush,
                               D2D1_DRAW_TEXT_OPTIONS_CLIP, DWRITE_MEASURING_MODE_NATURAL);
}

void fwp_d2d_push_clip(ID2D1DeviceContext *ctx, D2D1_RECT_F rect) {
    ctx->lpVtbl->Base.PushAxisAlignedClip((ID2D1RenderTarget *)ctx, &rect, D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
}

void fwp_d2d_pop_clip(ID2D1DeviceContext *ctx) {
    ctx->lpVtbl->Base.PopAxisAlignedClip((ID2D1RenderTarget *)ctx);
}

HRESULT fwp_d2d_create_solid_brush(ID2D1DeviceContext *ctx, D2D1_COLOR_F color, ID2D1SolidColorBrush **out) {
    return ctx->lpVtbl->Base.CreateSolidColorBrush((ID2D1RenderTarget *)ctx, &color, NULL, out);
}

void fwp_d2d_brush_set_color(ID2D1SolidColorBrush *brush, D2D1_COLOR_F color) {
    brush->lpVtbl->SetColor(brush, &color);
}

HRESULT fwp_d2d_create_linear_gradient(ID2D1DeviceContext *ctx, D2D1_GRADIENT_STOP *stops, UINT count,
                                       ID2D1LinearGradientBrush **out) {
    ID2D1GradientStopCollection1 *coll = NULL;
    HRESULT hr = ctx->lpVtbl->CreateGradientStopCollection(ctx, stops, count,
                                                           D2D1_COLOR_SPACE_SRGB, D2D1_COLOR_SPACE_SRGB,
                                                           D2D1_BUFFER_PRECISION_8BPC_UNORM,
                                                           D2D1_EXTEND_MODE_CLAMP,
                                                           D2D1_COLOR_INTERPOLATION_MODE_STRAIGHT, &coll);
    if (FAILED(hr)) return hr;
    D2D1_LINEAR_GRADIENT_BRUSH_PROPERTIES props = { { 0, 0 }, { 0, 0 } };
    hr = ctx->lpVtbl->Base.CreateLinearGradientBrush((ID2D1RenderTarget *)ctx, &props, NULL, (ID2D1GradientStopCollection *)coll, out);
    ((IUnknown *)coll)->lpVtbl->Release((IUnknown *)coll);
    return hr;
}

void fwp_d2d_linear_gradient_set_points(ID2D1LinearGradientBrush *b, D2D1_POINT_2F a, D2D1_POINT_2F c) {
    b->lpVtbl->SetStartPoint(b, a);
    b->lpVtbl->SetEndPoint(b, c);
}

// ----- DWM / Win32 --------------------------------------------------------
HRESULT fwp_dwm_set_attr(HWND hwnd, DWORD attr, const void *data, DWORD size) {
    return DwmSetWindowAttribute(hwnd, attr, data, size);
}

HRESULT fwp_dwm_dark_mode(HWND hwnd, BOOL dark) {
    return DwmSetWindowAttribute(hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &dark, sizeof(dark));
}

HRESULT fwp_dwm_mica(HWND hwnd, BOOL enable) {
    // 38 = DWMWA_SYSTEMBACKDROP_TYPE (Win11 22H2+); 2 = Mica, 3 = Acrylic, 4 = Tabbed
    int backdrop = enable ? 2 : 1;
    return DwmSetWindowAttribute(hwnd, 38, &backdrop, sizeof(backdrop));
}

HRESULT fwp_dwm_cloak(HWND hwnd, BOOL cloak) {
    return DwmSetWindowAttribute(hwnd, 13 /* DWMWA_CLOAK */, &cloak, sizeof(cloak));
}

HRESULT fwp_dwm_border_color(HWND hwnd, COLORREF color) {
    return DwmSetWindowAttribute(hwnd, 34 /* DWMWA_BORDER_COLOR */, &color, sizeof(color));
}

void fwp_set_window_pos_bottom(HWND hwnd) {
    SetWindowPos(hwnd, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
}

void fwp_set_window_pos_top(HWND hwnd) {
    SetWindowPos(hwnd, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
}

// ----- Media Foundation ---------------------------------------------------
typedef enum { FWP_MF_READER_FIRST_VIDEO = 0xFFFFFFFC } FWP_MF_STREAMS;
static const GUID FWP_MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING = { 0xfb394f3d, 0xccf1, 0x42ee, { 0xbb, 0xb3, 0xf9, 0xb8, 0x45, 0xd5, 0x68, 0x1d } };
static const GUID FWP_MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS = { 0xa634a91c, 0x822b, 0x41b9, { 0xa4, 0x94, 0x4d, 0xe4, 0x64, 0x36, 0x12, 0xb0 } };

// ----- D3DCompile (loaded at runtime so no link-time d3dcompiler dependency) ----
typedef HRESULT (WINAPI *PFN_D3DCompile)(LPCVOID pSrcData, SIZE_T SrcDataSize, LPCSTR pSourceName,
                                        const void *pDefines, void *pInclude, LPCSTR pEntrypoint,
                                        LPCSTR pTarget, UINT Flags1, UINT Flags2,
                                        struct ID3D10Blob **ppCode, struct ID3D10Blob **ppErrorMsgs);

HRESULT fwp_d3d_compile(const char *src, SIZE_T src_len, const char *name, const void *macros, void *include,
                        const char *entry, const char *target, UINT flags1, UINT flags2,
                        struct ID3D10Blob **shader, struct ID3D10Blob **errors) {
    static PFN_D3DCompile fn = NULL;
    if (fn == NULL) {
        HMODULE mod = LoadLibraryA("d3dcompiler_47.dll");
        if (mod == NULL) return E_FAIL;
        fn = (PFN_D3DCompile)(void *)GetProcAddress(mod, "D3DCompile");
        if (fn == NULL) return E_FAIL;
    }
    return fn(src, src_len, name, macros, include, entry, target, flags1, flags2, shader, errors);
}

void fwp_release(IUnknown *obj) {
    if (obj) obj->lpVtbl->Release(obj);
}

void fwp_mf_seek_zero(IMFSourceReader *reader) {
    PROPVARIANT var;
    PropVariantInit(&var);
    var.vt = VT_I8;
    var.hVal.QuadPart = 0;
    reader->lpVtbl->SetCurrentPosition(reader, &GUID_NULL, &var);
}

void fwp_d3d_blob_bytes(struct ID3D10Blob *blob, const void **data, SIZE_T *size) {
    *data = blob->lpVtbl->GetBufferPointer(blob);
    *size = blob->lpVtbl->GetBufferSize(blob);
}

void fwp_d3d_blob_error_text(struct ID3D10Blob *blob, char *dst, UINT dst_len) {
    const char *src = (const char *)blob->lpVtbl->GetBufferPointer(blob);
    SIZE_T len = blob->lpVtbl->GetBufferSize(blob);
    if (dst_len == 0) return;
    if (len >= dst_len) len = dst_len - 1;
    memcpy(dst, src, len);
    dst[len] = 0;
}

HRESULT fwp_mf_startup(void) {
    return MFStartup(MF_VERSION, MFSTARTUP_LITE);
}

HRESULT fwp_mf_open_reader(const WCHAR *path, IMFSourceReader **out, UINT64 *frame_duration, UINT32 *width, UINT32 *height) {
    IMFAttributes *attrs = NULL;
    IMFSourceReader *reader = NULL;
    IMFMediaType *native = NULL;

    HRESULT hr = MFCreateAttributes(&attrs, 2);
    if (SUCCEEDED(hr))
        hr = attrs->lpVtbl->SetUINT32(attrs, &FWP_MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
    if (SUCCEEDED(hr))
        hr = attrs->lpVtbl->SetUINT32(attrs, &FWP_MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
    if (SUCCEEDED(hr))
        hr = MFCreateSourceReaderFromURL(path, attrs, &reader);
    attrs->lpVtbl->Release(attrs);
    if (FAILED(hr)) return hr;

    // Native type gives the true frame size.
    hr = reader->lpVtbl->GetNativeMediaType(reader, FWP_MF_READER_FIRST_VIDEO, 0, &native);
    if (SUCCEEDED(hr)) {
        UINT64 fs = 0;
        if (SUCCEEDED(native->lpVtbl->GetUINT64(native, &MF_MT_FRAME_SIZE, &fs))) {
            *width = (UINT32)(fs >> 32);
            *height = (UINT32)(fs & 0xFFFFFFFF);
        }
        native->lpVtbl->Release(native);
    }

    IMFMediaType *rgb = NULL;
    MFCreateMediaType(&rgb);
    rgb->lpVtbl->SetGUID(rgb, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    rgb->lpVtbl->SetGUID(rgb, &MF_MT_SUBTYPE, &MFVideoFormat_RGB32);
    hr = reader->lpVtbl->SetCurrentMediaType(reader, FWP_MF_READER_FIRST_VIDEO, NULL, rgb);
    rgb->lpVtbl->Release(rgb);
    if (FAILED(hr)) {
        reader->lpVtbl->Release(reader);
        return hr;
    }

    *frame_duration = 333333; // 30fps fallback, refined from sample timestamps
    *out = reader;
    return S_OK;
}

static HRESULT fwp_read_sample(IMFSourceReader *reader, DWORD *stream_flags_out, LONGLONG *ts_out, IMFSample **sample_out) {
    return reader->lpVtbl->ReadSample(reader, FWP_MF_READER_FIRST_VIDEO, 0, NULL, stream_flags_out, ts_out, sample_out);
}

HRESULT fwp_mf_read_frame(IMFSourceReader *reader, IMFMediaBuffer **out, UINT32 *width, UINT32 *height, INT64 *timestamp) {
    DWORD stream_flags = 0;
    LONGLONG ts = 0;
    IMFSample *sample = NULL;
    IMFMediaBuffer *buffer = NULL;
    HRESULT hr = fwp_read_sample(reader, &stream_flags, &ts, &sample);
    if (FAILED(hr)) return hr;
    if (stream_flags & 0x2 /* MF_SOURCE_READERF_ENDOFSTREAM */) {
        if (sample) sample->lpVtbl->Release(sample);
        return 1;
    }
    if (sample == NULL) return S_FALSE;

    IMFMediaType *type = NULL;
    hr = reader->lpVtbl->GetCurrentMediaType(reader, FWP_MF_READER_FIRST_VIDEO, &type);
    if (SUCCEEDED(hr)) {
        UINT64 fs = 0;
        if (SUCCEEDED(type->lpVtbl->GetUINT64(type, &MF_MT_FRAME_SIZE, &fs))) {
            *width = (UINT32)(fs >> 32);
            *height = (UINT32)(fs & 0xFFFFFFFF);
        }
        type->lpVtbl->Release(type);
    }

    hr = sample->lpVtbl->GetBufferByIndex(sample, 0, &buffer);
    sample->lpVtbl->Release(sample);
    if (FAILED(hr)) return hr;
    *out = buffer;
    *timestamp = ts;
    return S_OK;
}

HRESULT fwp_mf_buffer_lock(IMFMediaBuffer *buf, BYTE **data, DWORD *max_len, DWORD *cur_len) {
    return buf->lpVtbl->Lock(buf, data, max_len, cur_len);
}

void fwp_mf_buffer_unlock(IMFMediaBuffer *buf) { buf->lpVtbl->Unlock(buf); }

void fwp_mf_reader_release(IMFSourceReader *reader) { if (reader) reader->lpVtbl->Release(reader); }
