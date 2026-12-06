#pragma once
// Media Foundation interfaces without the GUID table.
//
// rpcndr.h expands EXTERN_GUID into real __declspec(selectany) definitions. Each Zig
// @cImport turns those into symbols in the Zig object file, which then clash with the
// same definitions in win_com.obj at link time. Zig only needs the interface *types*,
// so declare the GUIDs instead of defining them (this is what C code can do too, see
// t2.c in the build probes).
#include <windows.h>
#include <rpc.h>
#include <rpcndr.h>
#undef EXTERN_GUID
#define EXTERN_GUID(g, ...) extern const GUID g;
#include <mfobjects.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mfapi.h>
