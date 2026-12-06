#pragma once
// Opaque owner of the shared device/factory; defined in win_com.c so the Zig side
// never needs to mirror the C struct layout.
struct ID2D1Device;
struct ID2D1Factory1;
#include <windows.h>
#include <unknwn.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <d2d1.h>
#include <d2d1_1.h>
#include <dwrite.h>
#include <dwmapi.h>

void fwp_release(IUnknown *obj);

// Desktop integration (WorkerW parent trick) and monitor geometry.
HWND fwp_find_workerw(void);
BOOL fwp_attach_to_desktop(HWND hwnd);
BOOL fwp_cover_monitor(HWND hwnd, HMONITOR monitor);
HMONITOR fwp_monitor_at_point(POINT pt);
HMONITOR fwp_primary_monitor(void);
int fwp_enum_monitors(HMONITOR *out, int max);
BOOL fwp_monitor_rect(HMONITOR monitor, RECT *out);
BOOL fwp_virtual_desktop_rect(RECT *out);
void fwp_show_no_activate(HWND hwnd, BOOL show);
/// Normal, activatable window (the control panel). The desktop layer uses the
/// no-activate variant so Explorer keeps focus.
void fwp_show_window(HWND hwnd);
BOOL fwp_is_composition_enabled(void);
void fwp_apply_immersive_dark(HWND hwnd, BOOL dark);
void fwp_extend_frame(HWND hwnd);
void fwp_set_hwnd_icon(HWND hwnd, HINSTANCE inst, int resource);
LRESULT fwp_def_window_proc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam);
HINSTANCE fwp_instance(void);
/// Attaches to the parent console (GUI subsystem binaries have no console of their
/// own) and rebinds stdout/stderr so the diagnostic CLI can print.
void fwp_attach_console(void);

/// Low/high 16-bit halves of an LPARAM (WS_SIZE dimensions, wheel delta).
static inline int fwp_loword(LPARAM v) { return (int)(short)LOWORD(v); }
static inline int fwp_hiword(WPARAM v) { return (int)(short)HIWORD(v); }

/// Runs a command detached (SW_HIDE), used by the updater to launch the swap script.
/// Returns FALSE when the shell refused to start it.
BOOL fwp_run_hidden(const WCHAR *file, const WCHAR *args);

/// %APPDATA% (roaming) as UTF-8, 0-terminated. Returns FALSE if unavailable.
BOOL fwp_appdata_path(char *out, DWORD out_len);

/// Reads HKCU/HKLM\Software\Valve\Steam\SteamPath (UTF-8 into out, 0-terminated).
BOOL fwp_steam_path_from_registry(char *out, DWORD out_len);
BOOL fwp_peek_message(MSG *msg);
BOOL fwp_translate_dispatch(MSG *msg);
void fwp_wait_message(void);
UINT fwp_register_window_class(const WCHAR *name, WNDPROC proc);
HWND fwp_create_window(const WCHAR *class_name, const WCHAR *title, DWORD style, DWORD ex_style, int x, int y, int w, int h);
HICON fwp_load_icon_amber(UINT size);
void fwp_set_cursor(int cursor_id);

HRESULT fwp_dxgi_create_factory(IDXGIFactory2 **out);
HRESULT fwp_dxgi_adapter_luid(IDXGIAdapter1 *adapter, LUID *out);
HRESULT fwp_dxgi_factory_enum_adapters1(IDXGIFactory2 *factory, UINT index, IDXGIAdapter1 **out);
HRESULT fwp_dxgi_factory_adapter_for_output(IDXGIFactory2 *factory, HMONITOR monitor, IDXGIAdapter1 **out);
HRESULT fwp_d2d_create_factory_shared(ID2D1Factory1 **out);
HRESULT fwp_dxgi_swapchain_create(IDXGIFactory2 *factory, ID3D11Device *device, HWND hwnd,
                                  UINT width, UINT height, DXGI_SWAP_CHAIN_DESC1 *desc, IDXGISwapChain1 **out);
HRESULT fwp_dxgi_swapchain_present(IDXGISwapChain1 *swap, UINT sync_interval);
HRESULT fwp_dxgi_swapchain_buffer(IDXGISwapChain1 *swap, UINT index, REFIID iid, void **out);
HRESULT fwp_dxgi_swapchain_resize(IDXGISwapChain1 *swap, UINT width, UINT height);
void fwp_dxgi_swapchain_release(IDXGISwapChain1 *swap);
HRESULT fwp_d3d11_create_device(IDXGIAdapter1 *adapter, ID3D11Device **device, ID3D11DeviceContext **context);
HRESULT fwp_d3d11_create_texture2d(ID3D11Device *device, const D3D11_TEXTURE2D_DESC *desc,
                                   const D3D11_SUBRESOURCE_DATA *initial, ID3D11Texture2D **out);
HRESULT fwp_d3d11_create_shader_resource_view(ID3D11Device *device, ID3D11Resource *res,
                                              const D3D11_SHADER_RESOURCE_VIEW_DESC *desc, ID3D11ShaderResourceView **out);
HRESULT fwp_d3d11_create_render_target_view(ID3D11Device *device, ID3D11Resource *res,
                                            const D3D11_RENDER_TARGET_VIEW_DESC *desc, ID3D11RenderTargetView **out);
HRESULT fwp_d3d11_create_blend_state(ID3D11Device *device, const D3D11_BLEND_DESC *desc, ID3D11BlendState **out);
HRESULT fwp_d3d11_create_rasterizer_state(ID3D11Device *device, const D3D11_RASTERIZER_DESC *desc, ID3D11RasterizerState **out);
HRESULT fwp_d3d11_create_sampler_state(ID3D11Device *device, const D3D11_SAMPLER_DESC *desc, ID3D11SamplerState **out);
HRESULT fwp_d3d11_create_buffer(ID3D11Device *device, const D3D11_BUFFER_DESC *desc, const D3D11_SUBRESOURCE_DATA *initial, ID3D11Buffer **out);
HRESULT fwp_d3d11_create_vertex_shader(ID3D11Device *device, const void *bytecode, SIZE_T len, ID3D11VertexShader **out);
HRESULT fwp_d3d11_create_pixel_shader(ID3D11Device *device, const void *bytecode, SIZE_T len, ID3D11PixelShader **out);
HRESULT fwp_d3d11_create_input_layout(ID3D11Device *device, const D3D11_INPUT_ELEMENT_DESC *elements, UINT count,
                                      const void *bytecode, SIZE_T len, ID3D11InputLayout **out);
void fwp_d3d11_set_rtv(ID3D11DeviceContext *ctx, ID3D11RenderTargetView *rtv, ID3D11DepthStencilView *dsv);
void fwp_d3d11_clear_rtv(ID3D11DeviceContext *ctx, ID3D11RenderTargetView *rtv, const FLOAT color[4]);
void fwp_d3d11_set_vs(ID3D11DeviceContext *ctx, ID3D11VertexShader *vs);
void fwp_d3d11_set_ps(ID3D11DeviceContext *ctx, ID3D11PixelShader *ps);
void fwp_d3d11_set_input_layout(ID3D11DeviceContext *ctx, ID3D11InputLayout *layout);
void fwp_d3d11_ia_set_vertex_buffers(ID3D11DeviceContext *ctx, UINT count, ID3D11Buffer *const *buffers, const UINT *strides, const UINT *offsets);
void fwp_d3d11_ia_set_index_buffer(ID3D11DeviceContext *ctx, ID3D11Buffer *buffer, DXGI_FORMAT format, UINT offset);
void fwp_d3d11_ia_set_topology(ID3D11DeviceContext *ctx, D3D11_PRIMITIVE_TOPOLOGY topology);
void fwp_d3d11_draw(ID3D11DeviceContext *ctx, UINT vertex_count, UINT start);
void fwp_d3d11_draw_indexed(ID3D11DeviceContext *ctx, UINT index_count, UINT start, INT base_vertex);
void fwp_d3d11_ps_set_shader_resources(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11ShaderResourceView *const *srvs);
void fwp_d3d11_ps_set_samplers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11SamplerState *const *samplers);
void fwp_d3d11_ps_set_constant_buffers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11Buffer *const *buffers);
void fwp_d3d11_vs_set_constant_buffers(ID3D11DeviceContext *ctx, UINT start, UINT count, ID3D11Buffer *const *buffers);
void fwp_d3d11_om_set_blend_state(ID3D11DeviceContext *ctx, ID3D11BlendState *state, const FLOAT blend_factor[4], UINT sample_mask, BOOL enable);
void fwp_d3d11_rs_set_state(ID3D11DeviceContext *ctx, ID3D11RasterizerState *state);
void fwp_d3d11_set_viewport(ID3D11DeviceContext *ctx, FLOAT width, FLOAT height);
void fwp_d3d11_flush(ID3D11DeviceContext *ctx);
HRESULT fwp_d3d11_map(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT subresource, D3D11_MAP type, UINT flags, D3D11_MAPPED_SUBRESOURCE *out);
void fwp_d3d11_unmap(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT subresource);
void fwp_d3d11_update_subresource(ID3D11DeviceContext *ctx, ID3D11Resource *res, UINT sub, const D3D11_BOX *box,
                                  const void *data, UINT row_pitch, UINT depth_pitch);
HRESULT fwp_d3d11_immediate_context(ID3D11Device *device, ID3D11DeviceContext **out);
HRESULT fwp_d2d_create_device(ID2D1Factory1 *factory, ID3D11Device *device, ID2D1Device **out);
HRESULT fwp_d2d_device_create_context(ID2D1Device *device, ID2D1DeviceContext **out);
HRESULT fwp_d2d_create_bitmap_from_texture(ID2D1DeviceContext *ctx, ID3D11Texture2D *texture, ID2D1Bitmap1 **out);
HRESULT fwp_d2d_create_device_context(ID3D11Device *device, ID2D1Factory1 *factory, ID2D1DeviceContext **out);
HRESULT fwp_d2d_create_factory(ID2D1Factory1 **out);
HRESULT fwp_d2d_create_bitmap_from_dxgi(ID2D1DeviceContext *ctx, IDXGISurface *surface, ID2D1Bitmap1 **out);
HRESULT fwp_d2d_create_sample_bitmap(ID2D1DeviceContext *ctx, const void *pixels, UINT width, UINT height, UINT stride, ID2D1Bitmap1 **out);
void fwp_d2d_set_target(ID2D1DeviceContext *ctx, ID2D1Bitmap1 *target);
void fwp_d2d_set_scale(ID2D1DeviceContext *ctx, FLOAT scale);
HRESULT fwp_dxgi_device_from_d2d(ID2D1DeviceContext *ctx, ID3D11Device **out);
HRESULT fwp_dxgi_swapchain_resize(IDXGISwapChain1 *swap, UINT width, UINT height);
void fwp_dwrite_set_alignment(IDWriteTextFormat *fmt, int text_alignment, int paragraph_alignment);
HRESULT fwp_wic_load_bgra(const WCHAR *path, UINT max_dim, BYTE **pixels, UINT *width, UINT *height, UINT *stride);
void fwp_d2d_begin_draw(ID2D1DeviceContext *ctx);
HRESULT fwp_d2d_end_draw(ID2D1DeviceContext *ctx);
void fwp_d2d_clear(ID2D1DeviceContext *ctx, D2D1_COLOR_F color);
void fwp_d2d_draw_bitmap(ID2D1DeviceContext *ctx, ID2D1Bitmap1 *bmp, D2D1_RECT_F dest, D2D1_RECT_F src, FLOAT opacity);
void fwp_d2d_fill_rect(ID2D1DeviceContext *ctx, D2D1_RECT_F rect, FLOAT radius, ID2D1SolidColorBrush *brush);
void fwp_d2d_draw_rect(ID2D1DeviceContext *ctx, D2D1_RECT_F rect, FLOAT radius, ID2D1SolidColorBrush *brush, FLOAT width);
void fwp_d2d_draw_text(ID2D1DeviceContext *ctx, const WCHAR *text, UINT len, IDWriteTextFormat *fmt, D2D1_RECT_F rect, ID2D1SolidColorBrush *brush);
void fwp_d2d_push_clip(ID2D1DeviceContext *ctx, D2D1_RECT_F rect);
void fwp_d2d_pop_clip(ID2D1DeviceContext *ctx);
HRESULT fwp_d2d_create_solid_brush(ID2D1DeviceContext *ctx, D2D1_COLOR_F color, ID2D1SolidColorBrush **out);
void fwp_d2d_brush_set_color(ID2D1SolidColorBrush *brush, D2D1_COLOR_F color);
HRESULT fwp_d2d_create_linear_gradient(ID2D1DeviceContext *ctx, D2D1_GRADIENT_STOP *stops, UINT count,
                                       ID2D1LinearGradientBrush **out);
void fwp_d2d_linear_gradient_set_points(ID2D1LinearGradientBrush *b, D2D1_POINT_2F a, D2D1_POINT_2F c);
HRESULT fwp_dwrite_create_factory(IDWriteFactory **out);
HRESULT fwp_dwrite_create_text_format(IDWriteFactory *f, const WCHAR *family, FLOAT size, int weight,
                                      IDWriteTextFormat **out);
HRESULT fwp_dwm_dark_mode(HWND hwnd, BOOL dark);
HRESULT fwp_dwm_mica(HWND hwnd, BOOL enable);
HRESULT fwp_dwm_cloak(HWND hwnd, BOOL cloak);
HRESULT fwp_dwm_border_color(HWND hwnd, COLORREF color);
HRESULT fwp_dwm_set_attr(HWND hwnd, DWORD attr, const void *data, DWORD size);
void fwp_set_window_pos_bottom(HWND hwnd);
void fwp_set_window_pos_top(HWND hwnd);
// ID3DBlob is \`struct ID3D10Blob\` in d3dcommon.h; using that name keeps the ABI
// identical to the D3DCompile signature without including d3dcompiler.h here.
struct ID3D10Blob;
HRESULT fwp_d3d_compile(const char *src, SIZE_T src_len, const char *name, const void *macros, void *include,
                        const char *entry, const char *target, UINT flags1, UINT flags2,
                        struct ID3D10Blob **shader, struct ID3D10Blob **errors);
void fwp_d3d_blob_bytes(struct ID3D10Blob *blob, const void **data, SIZE_T *size);
void fwp_d3d_blob_error_text(struct ID3D10Blob *blob, char *dst, UINT dst_len);
