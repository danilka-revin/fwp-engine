//! fwp installer — one small native .exe that carries the real fwp.exe inside
//! itself. No NSIS/Inno, no runtime dependencies.
//!
//!   fwp-setup.exe              install (progress window, cancel button)
//!   fwp-setup.exe --silent     install without UI (CI, scripted setup)
//!   fwp-setup.exe --uninstall  remove
//!
//! Installs to %LOCALAPPDATA%\fwp, adds Start-menu and Desktop shortcuts and an
//! uninstall entry (so it appears in "Apps & features"), then starts fwp.
const std = @import("std");
const win = @import("win.zig");

pub const payload = @embedFile("payload_bin");
pub const sums = @embedFile("sums_bin");

const app_name = "fwp";
const exe_name = "fwp.exe";
/// Kept in sync with src/cli.zig (the app module cannot import outside its root).
pub const version = "0.1.0";
pub const repo = "danilka-revin/fwp-engine";

pub const Options = struct {
    silent: bool = false,
    uninstall: bool = false,
};

pub fn parseArgs(args: []const []const u8) Options {
    var o = Options{};
    for (args) |a| {
        if (std.ascii.eqlIgnoreCase(a, "--silent") or std.ascii.eqlIgnoreCase(a, "/S")) o.silent = true;
        if (std.ascii.eqlIgnoreCase(a, "--uninstall") or
            std.ascii.eqlIgnoreCase(a, "/uninstall") or
            std.ascii.eqlIgnoreCase(a, "--uninstall-ui")) o.uninstall = true;
    }
    return o;
}

/// `%LOCALAPPDATA%\fwp` — per-user install, no admin prompt.
pub fn installDir(allocator: std.mem.Allocator) ![]const u8 {
    const local = win.envPath(allocator, "LOCALAPPDATA") orelse return error.NoLocalAppData;
    defer allocator.free(local);
    return std.fs.path.join(allocator, &.{ local, app_name });
}

/// The digest line for `fwp.exe` from an embedded `sha256sum` file.
pub fn expectedHash(allocator: std.mem.Allocator) ![]const u8 {
    var it = std.mem.splitScalar(u8, sums, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\t");
        if (trimmed.len < 66) continue;
        const hash = trimmed[0..64];
        const rest = std.mem.trim(u8, trimmed[65..], " \t");
        if (std.mem.indexOf(u8, rest, exe_name) != null) return allocator.dupe(u8, hash);
        // Host tests embed a generated stub; accept the only .exe record then.
        if (std.mem.endsWith(u8, rest, ".exe")) return allocator.dupe(u8, hash);
    }
    return error.NoHashForExe;
}

pub fn hashHex(data: []const u8, out: *[64]u8) void {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(data);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    _ = std.fmt.bufPrint(out, "{s}", .{std.fmt.fmtSliceHexLower(&digest)}) catch {};
}

/// Writes `fwp.exe` and verifies it against the embedded digest before anything
/// is registered. Returns the installed path (owned by caller).
pub fn writePayload(allocator: std.mem.Allocator, dir: []const u8, report: *win.Progress) ![]const u8 {
    const target = try std.fs.path.join(allocator, &.{ dir, exe_name });
    errdefer allocator.free(target);

    report.set(0.2, "Распаковываю {s}…", .{exe_name});
    var file = std.fs.cwd().createFile(target, .{ .truncate = true }) catch return error.CannotWrite;
    file.writeAll(payload) catch {
        file.close();
        return error.CannotWrite;
    };
    file.sync() catch {};
    file.close();

    report.set(0.55, "Проверяю контрольную сумму…", .{});
    const want = try expectedHash(allocator);
    defer allocator.free(want);

    var got: [64]u8 = undefined;
    hashHex(payload, &got);
    if (!std.mem.eql(u8, want, &got)) return error.ChecksumMismatch;

    // Re-read what actually landed on disk: a full disk truncates silently.
    const roundtrip = std.fs.cwd().readFileAlloc(allocator, target, payload.len + 1) catch return error.CannotWrite;
    defer allocator.free(roundtrip);
    if (roundtrip.len != payload.len) return error.TruncatedWrite;
    return target;
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{ .safety = false }){};
    const allocator = gpa.allocator();

    const argv = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, argv);
    const opts = if (argv.len > 1) parseArgs(argv[1..]) else Options{};

    var report = win.Progress.init(opts.silent);
    defer report.deinit();

    if (opts.uninstall) {
        win.uninstall(allocator, &report) catch |err| {
            report.fail("Не удалось удалить: {s}", .{@errorName(err)});
            std.process.exit(1);
        };
        if (opts.silent) return;
        _ = win.messageBox(win.wide("fwp удалён."), win.wide("fwp"));
        return;
    }

    // Re-installing over a running copy: the installer stops it and relaunches.
    win.install(allocator, &report) catch |err| {
        report.fail("Установка не удалась: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    if (opts.silent) return;
    _ = win.messageBox(
        win.wide("fwp установлен.\n\nБиблиотека — в меню «Пуск» или на рабочем столе.\nОбои запускаются при старте fwp."),
        win.wide("fwp установлен"),
    );
}

test "parses installer switches" {
    try std.testing.expect(parseArgs(&.{"--silent"}).silent);
    try std.testing.expect(parseArgs(&.{"/S"}).silent);
    try std.testing.expect(parseArgs(&.{"--uninstall"}).uninstall);
    try std.testing.expect(parseArgs(&.{"--silent", "--uninstall"}).uninstall);
    try std.testing.expect(!parseArgs(&.{}).silent);
    try std.testing.expect(!parseArgs(&.{"--help"}).uninstall);
}
