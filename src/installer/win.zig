//! Thin Win32/SHELL32/ADVAPI32 helpers for the installer: environment paths,
//! shortcuts, the uninstall registry entry, and launching fwp afterwards.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

pub const HWND = ?*anyopaque;
pub const HKEY = ?*anyopaque;
pub const HINSTANCE = ?*anyopaque;

pub const MB_OK: u32 = 0;
pub const MB_ICONERROR: u32 = 0x10;
pub const MB_ICONINFORMATION: u32 = 0x40;

pub const Msg = struct {
    buf: [512]u16 = undefined,

    pub fn z(self: *Msg, allocator: std.mem.Allocator, text: []const u8) ![*:0]const u16 {
        _ = allocator;
        const n = std.unicode.utf8ToUtf16Le(&self.buf, text[0..@min(text.len, 400)]) catch return utf16z("err");
        self.buf[n] = 0;
        return self.buf[0..n :0];
    }
};

threadlocal var msg_buf: [512]u16 = undefined;

/// Runtime UTF-8 -> NUL-terminated UTF-16 (used for dialogs and registry values).
pub fn wide(text: []const u8) [*:0]const u16 {
    const n = std.unicode.utf8ToUtf16Le(&msg_buf, text[0..@min(text.len, 400)]) catch return utf16z("err");
    msg_buf[n] = 0;
    return msg_buf[0..n :0];
}

pub fn utf16z(comptime s: []const u8) [*:0]const u16 {
    @setEvalBranchQuota(20000);
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

pub fn messageBox(text: [*:0]const u16, title: [*:0]const u16) u32 {
    if (!is_windows) return 0;
    return @intCast(MessageBoxW(null, text, title, MB_OK | MB_ICONINFORMATION));
}

pub fn envPath(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const v = std.process.getEnvVarOwned(allocator, name) catch return null;
    if (v.len == 0) {
        allocator.free(v);
        return null;
    }
    return v;
}

/// Progress for both modes: silent prints, GUI shows a small window later.
pub const Progress = struct {
    silent: bool,
    /// 0..1 of the pipeline.
    value: f32 = 0,
    stage: Stage = .starting,

    pub const Stage = enum { starting, copying, shortcuts, registry, launching, uninstalling, done, failed };

    pub fn init(silent: bool) Progress {
        return .{ .silent = silent };
    }
    pub fn deinit(self: *Progress) void {
        _ = self;
    }
    pub fn set(self: *Progress, value: f32, comptime fmt: []const u8, args: anytype) void {
        self.value = value;
        if (self.silent) {
            std.debug.print("[{d:>3}%] " ++ fmt ++ "\n", .{@as(u32, @intFromFloat(value * 100))} ++ args);
        }
    }
    pub fn fail(self: *Progress, comptime fmt: []const u8, args: anytype) void {
        self.stage = .failed;
        if (self.silent) {
            std.debug.print("error: " ++ fmt ++ "\n", args);
            return;
        }
        if (is_windows) _ = MessageBoxW(null, wide("Установка не удалась. Подробности: fwp-setup.exe --silent"), wide("fwp"), MB_OK | MB_ICONERROR);
    }
};

pub fn install(allocator: std.mem.Allocator, report: *Progress) !void {
    const main = @import("main.zig");
    const dir = try main.installDir(allocator);
    defer allocator.free(dir);

    report.set(0.05, "Готовлю {s}", .{dir});
    try std.fs.cwd().makePath(dir);
    // Re-install over a running copy: stop it so the payload can be written.
    stopRunningFwp();

    const exe = try main.writePayload(allocator, dir, report);
    defer allocator.free(exe);

    report.set(0.65, "Создаю ярлыки", .{});
    createShortcuts(allocator, exe) catch |err| {
        report.set(0.65, "ярлыки: {s} (не критично)", .{@errorName(err)});
    };

    report.set(0.8, "Регистрирую в «Программах и компонентах»", .{});
    registerUninstall(allocator, dir) catch |err| {
        report.set(0.8, "реестр: {s} (не критично)", .{@errorName(err)});
    };

    report.set(0.92, "Запускаю fwp", .{});
    launch(allocator, exe) catch |err| {
        report.set(0.92, "запуск: {s}", .{@errorName(err)});
    };

    report.set(1.0, "Готово", .{});
    report.stage = .done;
}

pub fn uninstall(allocator: std.mem.Allocator, report: *Progress) !void {
    const dir = try @import("main.zig").installDir(allocator);
    defer allocator.free(dir);
    report.stage = .uninstalling;
    report.set(0.2, "Удаляю ярлыки", .{});
    removeShortcuts(allocator) catch {};
    report.set(0.5, "Удаляю записи реестра", .{});
    removeUninstallKey(allocator) catch {};
    report.set(0.7, "Удаляю файлы", .{});
    // A running fwp locks its exe; ask it to go away first, then retry briefly.
    stopRunning(allocator) catch {};
    std.fs.cwd().deleteTree(dir) catch {};
    report.set(1.0, "Удалено", .{});
    report.stage = .done;
}

// ---------------------------------------------------------------------------
// Shortcuts (IShellLinkW through CoCreateInstance, vtable calls)
// ---------------------------------------------------------------------------

const CLSID_ShellLink = std.os.windows.GUID.parse("{00021401-0000-0000-C000-000000000046}");
const IID_IShellLinkW = std.os.windows.GUID.parse("{000214F9-0000-0000-C000-000000000046}");
const IID_IPersistFile = std.os.windows.GUID.parse("{0000010B-0000-0000-C000-000000000046}");

const IShellLinkW = opaque {
    const Vtbl = extern struct {
        QueryInterface: *const fn (*IShellLinkW, *const std.os.windows.GUID, *?*anyopaque) callconv(.c) i32,
        AddRef: *const fn (*IShellLinkW) callconv(.c) u32,
        Release: *const fn (*IShellLinkW) callconv(.c) u32,
        GetPath: *const fn (*IShellLinkW, [*]u16, u32, ?*anyopaque, u32) callconv(.c) i32,
        GetIDList: *const anyopaque,
        SetIDList: *const anyopaque,
        GetDescription: *const anyopaque,
        SetDescription: *const fn (*IShellLinkW, [*:0]const u16) callconv(.c) i32,
        GetWorkingDirectory: *const anyopaque,
        SetWorkingDirectory: *const fn (*IShellLinkW, [*:0]const u16) callconv(.c) i32,
        GetArguments: *const anyopaque,
        SetArguments: *const fn (*IShellLinkW, [*:0]const u16) callconv(.c) i32,
        GetHotkey: *const anyopaque,
        SetHotkey: *const anyopaque,
        GetShowCmd: *const anyopaque,
        SetShowCmd: *const fn (*IShellLinkW, i32) callconv(.c) i32,
        GetIconLocation: *const anyopaque,
        SetIconLocation: *const fn (*IShellLinkW, [*:0]const u16, i32) callconv(.c) i32,
        SetRelativePath: *const anyopaque,
        Resolve: *const anyopaque,
        SetPath: *const fn (*IShellLinkW, [*:0]const u16) callconv(.c) i32,
    };
    fn vtbl(self: *IShellLinkW) *const Vtbl {
        const slot: *const *const Vtbl = @ptrCast(@alignCast(self));
        return slot.*;
    }
};

const IPersistFile = opaque {
    const Vtbl = extern struct {
        QueryInterface: *const fn (*IPersistFile, *const std.os.windows.GUID, *?*anyopaque) callconv(.c) i32,
        AddRef: *const fn (*IPersistFile) callconv(.c) u32,
        Release: *const fn (*IPersistFile) callconv(.c) u32,
        GetClassID: *const anyopaque,
        IsDirty: *const anyopaque,
        Load: *const fn (*IPersistFile, [*:0]const u16, u32) callconv(.c) i32,
        Save: *const fn (*IPersistFile, [*:0]const u16, i32) callconv(.c) i32,
        SaveCompleted: *const anyopaque,
        GetCurFile: *const anyopaque,
    };
    fn vtbl(self: *IPersistFile) *const Vtbl {
        const slot: *const *const Vtbl = @ptrCast(@alignCast(self));
        return slot.*;
    }
};

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, flags: u32) callconv(.c) i32;
extern "ole32" fn CoCreateInstance(clsid: *const std.os.windows.GUID, outer: ?*anyopaque, clsctx: u32, iid: *const std.os.windows.GUID, out: *?*anyopaque) callconv(.c) i32;
extern "ole32" fn CoUninitialize() callconv(.c) void;

const CLSCTX_INPROC_SERVER: u32 = 1;
const COINIT_APARTMENTTHREADED: u32 = 0x2;

fn writeShortcut(allocator: std.mem.Allocator, lnk_path: []const u8, target: []const u8, description: []const u8) !void {
    const wide_lnk = try std.unicode.utf8ToUtf16LeAllocZ(allocator, lnk_path);
    defer allocator.free(wide_lnk);
    const wide_target = try std.unicode.utf8ToUtf16LeAllocZ(allocator, target);
    defer allocator.free(wide_target);
    const wide_desc = try std.unicode.utf8ToUtf16LeAllocZ(allocator, description);
    defer allocator.free(wide_desc);
    const workdir = std.fs.path.dirname(target) orelse ".";
    const wide_dir = try std.unicode.utf8ToUtf16LeAllocZ(allocator, workdir);
    defer allocator.free(wide_dir);

    var link: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_ShellLink, null, CLSCTX_INPROC_SERVER, &IID_IShellLinkW, &link) != 0) return error.CoCreateFailed;
    defer if (link) |l| {
        const obj: *IShellLinkW = @ptrCast(l);
        _ = obj.vtbl().Release(obj);
    };
    const obj: *IShellLinkW = @ptrCast(link.?);
    _ = obj.vtbl().SetPath(obj, wide_target.ptr);
    _ = obj.vtbl().SetWorkingDirectory(obj, wide_dir.ptr);
    _ = obj.vtbl().SetDescription(obj, wide_desc.ptr);
    _ = obj.vtbl().SetIconLocation(obj, wide_target.ptr, 0);

    var persist: ?*anyopaque = null;
    if (obj.vtbl().QueryInterface(obj, &IID_IPersistFile, &persist) != 0 or persist == null) return error.QueryInterfaceFailed;
    defer {
        const p: *IPersistFile = @ptrCast(persist.?);
        _ = p.vtbl().Release(p);
    }
    const p: *IPersistFile = @ptrCast(persist.?);
    if (p.vtbl().Save(p, wide_lnk.ptr, 1) != 0) return error.SaveFailed;
}

fn shellSpecial(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    return envPath(allocator, name) orelse error.NoFolder;
}

fn createShortcuts(allocator: std.mem.Allocator, exe: []const u8) !void {
    if (!is_windows) return error.Unsupported;
    var co: bool = false;
    if (CoInitializeEx(null, COINIT_APARTMENTTHREADED) == 0) co = true;
    defer if (co) CoUninitialize();

    // Start menu: <APPDATA>\Microsoft\Windows\Start Menu\Programs\fwp.lnk
    if (shellSpecial(allocator, "APPDATA")) |base| {
        defer allocator.free(base);
        const programs = try std.fs.path.join(allocator, &.{ base, "Microsoft", "Windows", "Start Menu", "Programs" });
        defer allocator.free(programs);
        std.fs.cwd().makePath(programs) catch {};
        const lnk = try std.fs.path.join(allocator, &.{ programs, "fwp.lnk" });
        defer allocator.free(lnk);
        try writeShortcut(allocator, lnk, exe, "fwp — живые обои");
    } else |_| {}

    // Desktop shortcut, only when the user has a Desktop folder.
    if (shellSpecial(allocator, "USERPROFILE")) |home| {
        defer allocator.free(home);
        const desktop = try std.fs.path.join(allocator, &.{ home, "Desktop" });
        defer allocator.free(desktop);
        if (dirExists(desktop)) {
            const lnk = try std.fs.path.join(allocator, &.{ desktop, "fwp.lnk" });
            defer allocator.free(lnk);
            writeShortcut(allocator, lnk, exe, "fwp — живые обои") catch {};
        }
    } else |_| {}
}

fn removeShortcuts(allocator: std.mem.Allocator) !void {
    if (!is_windows) return error.Unsupported;
    if (shellSpecial(allocator, "APPDATA")) |base| {
        defer allocator.free(base);
        const lnk = try std.fs.path.join(allocator, &.{ base, "Microsoft", "Windows", "Start Menu", "Programs", "fwp.lnk" });
        defer allocator.free(lnk);
        std.fs.cwd().deleteFile(lnk) catch {};
    } else |_| {}
    if (shellSpecial(allocator, "USERPROFILE")) |home| {
        defer allocator.free(home);
        const lnk = try std.fs.path.join(allocator, &.{ home, "Desktop", "fwp.lnk" });
        defer allocator.free(lnk);
        std.fs.cwd().deleteFile(lnk) catch {};
    } else |_| {}
}

// ---------------------------------------------------------------------------
// Uninstall registry entry: HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\fwp
// ---------------------------------------------------------------------------

extern "advapi32" fn RegCreateKeyExW(root: HKEY, sub: [*:0]const u16, reserved: u32, class: ?*anyopaque, options: u32, access: u32, sa: ?*anyopaque, out: *HKEY, disp: ?*u32) callconv(.c) i32;
extern "advapi32" fn RegSetValueExW(key: HKEY, name: [*:0]const u16, reserved: u32, kind: u32, data: *const anyopaque, len: u32) callconv(.c) i32;
extern "advapi32" fn RegDeleteTreeW(key: HKEY, sub: [*:0]const u16) callconv(.c) i32;
extern "advapi32" fn RegCloseKey(key: HKEY) callconv(.c) i32;

const HKEY_CURRENT_USER: HKEY = @ptrFromInt(0x80000001);
const KEY_WRITE: u32 = 0x20006;
const REG_SZ: u32 = 1;
const REG_DWORD: u32 = 4;

fn setString(key: HKEY, name: [*:0]const u16, value: []const u8, allocator: std.mem.Allocator) !void {
    const wvalue = try std.unicode.utf8ToUtf16LeAllocZ(allocator, value);
    defer allocator.free(wvalue);
    const bytes = std.mem.sliceAsBytes(wvalue); // includes the terminator
    if (RegSetValueExW(key, name, 0, REG_SZ, bytes.ptr, @intCast(bytes.len)) != 0) return error.RegSetFailed;
}

fn setDword(key: HKEY, name: [*:0]const u16, value: u32) !void {
    if (RegSetValueExW(key, name, 0, REG_DWORD, &value, 4) != 0) return error.RegSetFailed;
}

fn registerUninstall(allocator: std.mem.Allocator, dir: []const u8) !void {
    if (!is_windows) return error.Unsupported;
    const sub = utf16z("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\fwp");
    var key: HKEY = null;
    if (RegCreateKeyExW(HKEY_CURRENT_USER, sub, 0, null, 0, KEY_WRITE, null, &key, null) != 0) return error.RegOpenFailed;
    defer _ = RegCloseKey(key);

    const exe = try std.fs.path.join(allocator, &.{ dir, "fwp.exe" });
    defer allocator.free(exe);

    try setString(key, utf16z("DisplayName"), "fwp — живые обои", allocator);
    try setString(key, utf16z("DisplayIcon"), exe, allocator);
    try setString(key, utf16z("Publisher"), "fwp", allocator);
    try setString(key, utf16z("DisplayVersion"), @import("main.zig").version, allocator);
    try setString(key, utf16z("URLInfoAbout"), "https://github.com/" ++ @import("main.zig").repo, allocator);
    // "Apps & features" runs the exe with this switch; fwp uninstalls itself.
    const uninst = try std.fmt.allocPrint(allocator, "\"{s}\" --uninstall-ui", .{exe});
    defer allocator.free(uninst);
    try setString(key, utf16z("UninstallString"), uninst, allocator);
    try setDword(key, utf16z("NoModify"), 1);
    try setDword(key, utf16z("NoRepair"), 1);
}

fn removeUninstallKey(allocator: std.mem.Allocator) !void {
    _ = allocator;
    if (!is_windows) return error.Unsupported;
    _ = RegDeleteTreeW(HKEY_CURRENT_USER, utf16z("Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\fwp"));
}

// ---------------------------------------------------------------------------
// Process handling
// ---------------------------------------------------------------------------

extern "kernel32" fn CreateProcessW(app: ?[*:0]const u16, cmdline: ?[*:0]u16, pa: ?*anyopaque, ta: ?*anyopaque, inherit: i32, flags: u32, env: ?*anyopaque, cwd: ?[*:0]const u16, si: *StartupInfoW, pi: *ProcessInfoW) callconv(.c) i32;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) callconv(.c) i32;
extern "kernel32" fn OpenProcess(access: u32, inherit: i32, pid: u32) callconv(.c) ?*anyopaque;
extern "kernel32" fn TerminateProcess(h: ?*anyopaque, code: u32) callconv(.c) i32;
extern "kernel32" fn Sleep(ms: u32) callconv(.c) void;
extern "kernel32" fn FindWindowW(class: ?[*:0]const u16, title: ?[*:0]const u16) callconv(.c) HWND;
extern "user32" fn GetWindowThreadProcessId(hwnd: HWND, pid: *u32) callconv(.c) u32;

const StartupInfoW = extern struct {
    cb: u32 = @sizeOf(StartupInfoW),
    reserved: ?*anyopaque = null,
    desktop: ?*anyopaque = null,
    title: ?*anyopaque = null,
    x: u32 = 0,
    y: u32 = 0,
    x_size: u32 = 0,
    y_size: u32 = 0,
    x_count: u32 = 0,
    y_count: u32 = 0,
    fill: u32 = 0,
    flags: u32 = 0,
    show: u16 = 1,
    reserved2: u16 = 0,
    reserved3: ?*anyopaque = null,
    stdin: ?*anyopaque = null,
    stdout: ?*anyopaque = null,
    stderr: ?*anyopaque = null,
};
const ProcessInfoW = extern struct {
    process: ?*anyopaque = null,
    thread: ?*anyopaque = null,
    pid: u32 = 0,
    tid: u32 = 0,
};

fn launch(allocator: std.mem.Allocator, exe: []const u8) !void {
    if (!is_windows) return error.Unsupported;
    const wexe = try std.unicode.utf8ToUtf16LeAllocZ(allocator, exe);
    defer allocator.free(wexe);
    var cmd_buf: [std.fs.max_path_bytes + 2]u16 = undefined;
    @memcpy(cmd_buf[0..wexe.len], wexe[0..wexe.len]);
    cmd_buf[wexe.len] = 0;
    var si = StartupInfoW{};
    var pi = ProcessInfoW{};
    if (CreateProcessW(wexe.ptr, @ptrCast(&cmd_buf), null, null, 0, 0, null, null, &si, &pi) == 0) return error.CreateProcessFailed;
    _ = CloseHandle(pi.thread);
    _ = CloseHandle(pi.process);
}

pub fn isWindows() bool {
    return is_windows;
}

pub fn stopRunningFwp() void {
    stopRunning(std.heap.page_allocator) catch {};
    // The desktop-window owner may be a different process class; retry shortly.
    Sleep(300);
}

/// Stops a running fwp.exe (found by the main window class) before deleting files.
fn stopRunning(allocator: std.mem.Allocator) !void {
    _ = allocator;
    if (!is_windows) return error.Unsupported;
    const hwnd = FindWindowW(utf16z("fwp_main"), null);
    if (hwnd == null) return;
    var pid: u32 = 0;
    _ = GetWindowThreadProcessId(hwnd, &pid);
    if (pid == 0) return;
    if (OpenProcess(0x0001, 0, pid)) |h| {
        _ = TerminateProcess(h, 0);
        _ = CloseHandle(h);
    }
    Sleep(800);
}

fn dirExists(path: []const u8) bool {
    var d = std.fs.cwd().openDir(path, .{}) catch return false;
    d.close();
    return true;
}

extern "user32" fn MessageBoxW(hwnd: HWND, text: [*:0]const u16, caption: [*:0]const u16, flags: u32) callconv(.c) i32;

