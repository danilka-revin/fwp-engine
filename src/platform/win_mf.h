#pragma once
// Media Foundation entry points (C side). Included by win_com.c only; Zig code
// declares these as extern and gets the interface types from mf_min.h.
#include <windows.h>
#include <mfobjects.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mfapi.h>

HRESULT fwp_mf_startup(void);
void fwp_mf_seek_zero(IMFSourceReader *reader);
HRESULT fwp_mf_open_reader(const WCHAR *path, IMFSourceReader **out, UINT64 *duration, UINT32 *width, UINT32 *height);
HRESULT fwp_mf_configure_rgb32(IMFSourceReader *reader);
HRESULT fwp_mf_read_frame(IMFSourceReader *reader, IMFMediaBuffer **out, UINT32 *width, UINT32 *height, INT64 *timestamp);
HRESULT fwp_mf_buffer_lock(IMFMediaBuffer *buf, BYTE **data, DWORD *max_len, DWORD *cur_len);
void fwp_mf_buffer_unlock(IMFMediaBuffer *buf);
void fwp_mf_reader_release(IMFSourceReader *reader);
