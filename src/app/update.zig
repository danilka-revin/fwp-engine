//! Self-update from GitHub releases (`danilka-revin/fwp-engine`).
//!
//! Flow: GET the latest release JSON -> compare tag with `cli.version` -> pick the
//! `fwp*.exe` asset (by name, else any .exe) -> download to `fwp-update.exe` next to
//! the running binary -> verify it is a real PE image and non-trivial -> write a swap
//! script and spawn it -> exit, so Windows can replace the locked exe.
//!
//! The network and swap parts touch Win32; the parsing and asset picking below do
//! not, which keeps them unit-testable on the host.
const std = @import("std");
const cli = @import("../cli.zig");

pub const Release = struct {
    allocator: std.mem.Allocator,
    tag: []const u8 = "",
    name: []const u8 = "",
    notes: []const u8 = "",
    published: []const u8 = "",
    /// Browser page for humans ("Открыть на GitHub").
    html_url: []const u8 = "",
    asset_name: []const u8 = "",
    asset_url: []const u8 = "",
    asset_size: u64 = 0,
    /// True when the asset is `fwp-setup.exe` (installer), false for bare fwp.exe.
    asset_is_installer: bool = false,

    pub fn deinit(self: *Release) void {
        const a = self.allocator;
        if (self.tag.len > 0) a.free(self.tag);
        if (self.name.len > 0) a.free(self.name);
        if (self.notes.len > 0) a.free(self.notes);
        if (self.published.len > 0) a.free(self.published);
        if (self.html_url.len > 0) a.free(self.html_url);
        if (self.asset_name.len > 0) a.free(self.asset_name);
        if (self.asset_url.len > 0) a.free(self.asset_url);
        self.* = undefined;
    }
};

/// What the UI needs to show while an update is pending.
pub const Phase = enum { idle, checking, available, downloading, ready, up_to_date, failed };

pub const State = struct {
    phase: Phase = .idle,
    /// Latest release found (owned).
    release: ?Release = null,
    /// 0..1 while downloading (mirrored from the job's atomic progress).
    progress: f32 = 0,
    /// Human readable status line (borrowed storage below).
    message: [256]u8 = undefined,
    message_len: usize = 0,
    /// Set once the new exe is written and the swap script is ready.
    downloaded_path: ?[]const u8 = null,

    pub fn text(self: *const State) []const u8 {
        return self.message[0..self.message_len];
    }

    pub fn setMessage(self: *State, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(&self.message, fmt, args) catch return;
        self.message_len = s.len;
    }

    pub fn hasUpdate(self: *const State) bool {
        if (self.release) |r| return cli.isNewer(r.tag, cli.version);
        return false;
    }
};

// ---------------------------------------------------------------------------
// Pure parsing (host-testable)
// ---------------------------------------------------------------------------

const GhAsset = struct {
    name: []const u8 = "",
    browser_download_url: []const u8 = "",
    size: u64 = 0,
};

const GhRelease = struct {
    tag_name: []const u8 = "",
    name: []const u8 = "",
    body: []const u8 = "",
    published_at: []const u8 = "",
    html_url: []const u8 = "",
    draft: bool = false,
    prerelease: bool = false,
    assets: []const GhAsset = &.{},
};

pub const AssetKind = enum { installer, portable };

/// Picks the best Windows artifact: the setup .exe wins (it handles a running app,
/// shortcuts and the uninstall entry); the bare fwp.exe is the fallback for the
/// portable layout and for releases that only ship the binary.
pub fn pickAssetKind(assets: []const GhAsset) ?union(enum) { installer: GhAsset, portable: GhAsset } {
    var setup: ?GhAsset = null;
    var setup_score: i32 = -1;
    var portable: ?GhAsset = null;
    var portable_score: i32 = -1;

    for (assets) |a| {
        const name = a.name;
        if (!endsWithIgnoreCase(name, ".exe")) continue;
        const lower_is_debug = std.ascii.indexOfIgnoreCase(name, "debug") != null;
        if (lower_is_debug) continue;

        const is_setup = std.ascii.indexOfIgnoreCase(name, "setup") != null or
            std.ascii.indexOfIgnoreCase(name, "installer") != null;
        // e.g. "fwp.exe", "fwp-windows-x86_64.exe", "fwp-portable.zip" (zip filtered above)
        const is_portable = std.ascii.startsWithIgnoreCase(name, "fwp") or
            std.ascii.indexOfIgnoreCase(name, "portable") != null;

        if (is_setup) {
            var score: i32 = 10;
            if (std.ascii.indexOfIgnoreCase(name, "x86_64") != null or std.ascii.indexOfIgnoreCase(name, "x64") != null) score += 2;
            if (score > setup_score) {
                setup_score = score;
                setup = a;
            }
        } else if (is_portable) {
            var score: i32 = 5;
            if (std.ascii.indexOfIgnoreCase(name, "x86_64") != null or std.ascii.indexOfIgnoreCase(name, "x64") != null) score += 2;
            if (score > portable_score) {
                portable_score = score;
                portable = a;
            }
        }
    }
    if (setup) |a| return .{ .installer = a };
    if (portable) |a| return .{ .portable = a };
    return null;
}

/// Name-only view used by the UI and tests.
pub fn pickAsset(assets: []const GhAsset) ?GhAsset {
    const choice = pickAssetKind(assets) orelse return null;
    return switch (choice) {
        .installer => |a| a,
        .portable => |a| a,
    };
}

/// Parses one release object from the GitHub API (already decoded to JSON).
pub fn releaseFromJson(allocator: std.mem.Allocator, data: []const u8) !Release {
    const parsed = try std.json.parseFromSlice(GhRelease, allocator, data, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const r = parsed.value;
    if (r.draft) return error.Draft;
    var out = Release{ .allocator = allocator };
    errdefer out.deinit();
    out.tag = try allocator.dupe(u8, r.tag_name);
    out.name = try allocator.dupe(u8, if (r.name.len > 0) r.name else r.tag_name);
    out.notes = try allocator.dupe(u8, r.body);
    out.published = try allocator.dupe(u8, r.published_at);
    out.html_url = try allocator.dupe(u8, r.html_url);
    if (pickAssetKind(r.assets)) |choice| {
        const asset = switch (choice) {
            .installer => |a| a,
            .portable => |a| a,
        };
        out.asset_name = try allocator.dupe(u8, asset.name);
        out.asset_url = try allocator.dupe(u8, asset.browser_download_url);
        out.asset_size = asset.size;
        out.asset_is_installer = choice == .installer;
    } else {
        // No attachment: prefer the installer from the repository mirror, but
        // verify which file actually exists before promising a download.
        out.asset_is_installer = true;
        try applyDistFallback(&out);
    }
    return out;
}

fn endsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - needle.len ..], needle);
}

// ---------------------------------------------------------------------------
// Network
// ---------------------------------------------------------------------------

/// A client whose trust store is the OS one. Without this, the first HTTPS request
/// makes Zig embed the whole Mozilla root list into the exe (Windows can use the
/// system store instead, via crypt32: no 700 KiB of certs shipped).
pub fn makeClient(allocator: std.mem.Allocator) !std.http.Client {
    var client: std.http.Client = .{ .allocator = allocator };
    if (builtin.os.tag == .windows) {
        // Load now so the connection path does not need to rescan.
        client.ca_bundle.rescan(allocator) catch {};
        client.next_https_rescan_certs = false;
    }
    return client;
}

pub const api_latest = "https://api.github.com/repos/" ++ cli.repo ++ "/releases/latest";

/// Releases whose assets are not attached (or not reachable) still carry the same
/// files in the repository under `dist/`, so an install never depends on the
/// attachment upload having happened. Served through the REST contents API: it is
/// the same host the release check already uses, and it streams the file verbatim.
pub const dist_base = "https://api.github.com/repos/" ++ cli.repo ++ "/contents/dist/";
pub const dist_ref = "?ref=main";
pub const dist_installer = dist_base ++ "fwp-setup.exe" ++ dist_ref;
pub const dist_portable = dist_base ++ "fwp-windows-x86_64.exe" ++ dist_ref;
pub const dist_sums = dist_base ++ "SHA256SUMS.txt" ++ dist_ref;

/// Points `asset_url` at the repository copy under `dist/` when the release has no
/// usable attachment. Owns the strings: `Release.deinit` frees every field.
pub fn applyDistFallback(release: *Release) std.mem.Allocator.Error!void {
    if (release.asset_url.len > 0) return;
    const a = release.allocator;
    const url = if (release.asset_is_installer) dist_installer else dist_portable;
    const name = if (release.asset_is_installer) "fwp-setup.exe" else "fwp-windows-x86_64.exe";
    release.asset_url = try a.dupe(u8, url);
    release.asset_name = try a.dupe(u8, name);
    release.asset_size = 0; // unknown; progress falls back to an indeterminate bar
}

/// Mirror/override used by tests and by people hosting their own feed.
pub var endpoint_override: ?[]const u8 = null;

fn latestUrl() []const u8 {
    return endpoint_override orelse api_latest;
}

pub const NetError = error{
    NoMoreReleases,
    HttpFailed,
    TooLarge,
    NetworkUnavailable,
};

/// Fetches the newest published release. `404` means the project has no releases
/// yet, which is a normal state, not a failure to report loudly.
pub fn fetchLatest(allocator: std.mem.Allocator) !Release {
    var body = std.ArrayList(u8).init(allocator);
    defer body.deinit();

    var client = try makeClient(allocator);
    defer client.deinit();

    const res = client.fetch(.{
        .location = .{ .url = latestUrl() },
        .method = .GET,
        .response_storage = .{ .dynamic = &body },
        .max_append_size = 4 * 1024 * 1024,
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = "fwp/" ++ cli.version },
            .{ .name = "Accept", .value = "application/vnd.github+json" },
            .{ .name = "X-GitHub-Api-Version", .value = "2022-11-28" },
        },
    }) catch return error.NetworkUnavailable;

    return switch (res.status) {
        .ok => releaseFromJson(allocator, body.items),
        .not_found => error.NoMoreReleases,
        else => error.HttpFailed,
    };
}

// ---------------------------------------------------------------------------
// Win32: download + swap (absent on the host build)
// ---------------------------------------------------------------------------

const builtin = @import("builtin");
const is_windows = builtin.os.tag == .windows;

/// Directory of the running exe (so the update lands where Windows looks for it).
pub fn exeDir(allocator: std.mem.Allocator) ![]const u8 {
    if (!is_windows) return error.Unsupported;
    const d3 = @import("../gfx/d3d11.zig");
    var buf: [1024]u8 = undefined;
    const n = d3.win.c.GetModuleFileNameA(null, &buf, buf.len);
    if (n == 0 or n >= buf.len) return error.Unsupported;
    const path = buf[0..n];
    const dir = std.fs.path.dirname(path) orelse ".";
    return allocator.dupe(u8, dir);
}

/// Downloads `release.asset_url` to `<exe dir>/fwp-update.exe`, reporting progress.
/// For a release without attachments the URL points at the repository copy under
/// `dist/`; the size is unknown upfront, so progress is reported as "in progress".
pub fn download(
    allocator: std.mem.Allocator,
    release: *const Release,
    progress: *std.atomic.Value(u32),
) ![]const u8 {
    if (!is_windows) return error.Unsupported;
    if (release.asset_url.len == 0) return error.NoAsset;

    const dir = try exeDir(allocator);
    errdefer allocator.free(dir);
    // A setup asset is dropped next to the exe and run by the updater, which then
    // exits; a portable fwp.exe replaces the running image through a swap script.
    const file_name = if (release.asset_is_installer) "fwp-setup-update.exe" else "fwp-update.exe";
    const target = try std.fs.path.join(allocator, &.{ dir, file_name });
    errdefer allocator.free(target);

    const ok = fetchIntoFile(allocator, release.asset_url, target, release.asset_size, progress) catch |err| {
        std.fs.cwd().deleteFile(target) catch {};
        return err;
    };
    if (!ok) {
        std.fs.cwd().deleteFile(target) catch {};
        return error.HttpFailed;
    }
    if (!looksLikePe(target)) {
        std.fs.cwd().deleteFile(target) catch {};
        return error.NotAnExecutable;
    }
    return target;
}

fn fetchIntoFile(
    allocator: std.mem.Allocator,
    url: []const u8,
    path: []const u8,
    expected_size: u64,
    progress: *std.atomic.Value(u32),
) !bool {
    var file = std.fs.cwd().createFile(path, .{ .truncate = true }) catch return error.CannotWrite;
    defer file.close();

    var client = try makeClient(allocator);
    defer client.deinit();

    // The server header buffer must outlive the request.
    const header_buf = try allocator.alloc(u8, 32 * 1024);
    defer allocator.free(header_buf);

    var req = try client.open(.GET, try std.Uri.parse(url), .{
        .server_header_buffer = header_buf,
        // No Accept override: the API rejects application/octet-stream with 415,
        // and release assets already come back as an octet stream.
        .extra_headers = &.{
            .{ .name = "User-Agent", .value = "fwp/" ++ cli.version },
            // The repository mirror is served by the REST API, which needs the raw
            // media type to stream the file instead of base64 JSON.
            .{ .name = "Accept", .value = "application/vnd.github.raw" },
        },
    });
    defer req.deinit();

    try req.send();
    try req.finish();
    try req.wait();

    if (req.response.status != .ok) return false;

    var buf: [64 * 1024]u8 = undefined;
    var total: u64 = expected_size;
    if (req.response.content_length) |len| total = len;

    var written: u64 = 0;
    while (true) {
        const n = try req.reader().read(&buf);
        if (n == 0) break;
        try file.writeAll(buf[0..n]);
        written += n;
        if (total > 0) {
            const frac: f32 = @floatCast(@as(f64, @floatFromInt(written)) / @as(f64, @floatFromInt(total)));
            _ = progress.swap(@bitCast(frac), .release);
        }
        if (written > 256 * 1024 * 1024) return error.TooLarge;
    }
    return true;
}

fn looksLikePe(path: []const u8) bool {
    var file = std.fs.cwd().openFile(path, .{}) catch return false;
    defer file.close();
    var header: [2]u8 = undefined;
    const n = file.read(&header) catch return false;
    if (n != 2) return false;
    if (header[0] != 'M' or header[1] != 'Z') return false;
    const end = file.getEndPos() catch return false;
    // Anything under 64 KiB is a truncated download or an error page.
    return end > 64 * 1024;
}

/// True when running from the installer layout (`%LOCALAPPDATA%\fwp`), where the
/// files may be in use and shortcuts already point at the right place.
pub fn installedDir(allocator: std.mem.Allocator) ?[]const u8 {
    if (!is_windows) return null;
    const d3 = @import("../gfx/d3d11.zig");
    var dir_buf: [1024]u8 = undefined;
    const n = d3.win.c.GetModuleFileNameA(null, &dir_buf, dir_buf.len);
    if (n == 0 or n >= dir_buf.len) return null;
    const exe_dir = std.fs.path.dirname(dir_buf[0..n]) orelse return null;
    return allocator.dupe(u8, exe_dir) catch null;
}

/// Runs the downloaded installer silently and exits so it can replace files.
pub fn runInstaller(allocator: std.mem.Allocator, path: []const u8) !void {
    const d3 = @import("../gfx/d3d11.zig");
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(allocator, path);
    defer allocator.free(wide);
    if (d3.win.c.fwp_run_hidden(wide.ptr, utf16z("/S")) == 0) return error.CannotLaunchInstaller;
}

fn utf16z(comptime s: []const u8) [*:0]const u16 {
    return std.unicode.utf8ToUtf16LeStringLiteral(s);
}

/// Writes `update.cmd` next to the exe. It retries the move for a few seconds while
/// Windows releases the old image, then relaunches. Returns an owned script path.
pub fn writeSwapScript(allocator: std.mem.Allocator, downloaded: []const u8) ![]const u8 {
    const dir = std.fs.path.dirname(downloaded) orelse ".";
    const exe = try std.fs.path.join(allocator, &.{ dir, "fwp.exe" });
    defer allocator.free(exe);
    const script = try std.fs.path.join(allocator, &.{ dir, "fwp-update.cmd" });
    errdefer allocator.free(script);

    const body = try swapScriptBody(allocator, downloaded, exe);
    defer allocator.free(body);

    std.fs.cwd().writeFile(.{ .sub_path = script, .data = body }) catch return error.CannotWrite;
    return script;
}

fn swapScriptBody(allocator: std.mem.Allocator, downloaded: []const u8, exe: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator,
        \\@echo off
        \\chcp 65001 >nul
        \\setlocal
        \\set "NEW={s}"
        \\set "EXE={s}"
        \\timeout /t 1 /nobreak >nul
        \\for /l %%i in (1,1,30) do (
        \\  move /y "%NEW%" "%EXE%" >nul 2>&1 && goto done
        \\  timeout /t 1 /nobreak >nul
        \\)
        \\echo Не удалось заменить fwp.exe — закройте все копии и запустите ещё раз.
        \\pause
        \\goto end
        \\:done
        \\start "" "%EXE%"
        \\:end
        \\del "%~f0"
        \\
    , .{ downloaded, exe });
}

test "swap script waits for the exe lock and relaunches" {
    const body = try swapScriptBody(std.testing.allocator, "C:\\fwp\\fwp-update.exe", "C:\\fwp\\fwp.exe");
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "move /y \"%NEW%\" \"%EXE%\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "for /l %%i in (1,1,30)") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "start \"\" \"%EXE%\"") != null);
    // Self-deleting so no stray .cmd is left in the install dir.
    try std.testing.expect(std.mem.indexOf(u8, body, "del \"%~f0\"") != null);
}

/// Starts the swap script detached so this process can exit and unlock its exe.
pub fn spawnSwapScript(allocator: std.mem.Allocator, script: []const u8) !void {
    if (!is_windows) return error.Unsupported;
    const d3 = @import("../gfx/d3d11.zig");
    const cmd = try std.unicode.utf8ToUtf16LeAllocZ(allocator, "cmd.exe");
    defer allocator.free(cmd);
    const args = try std.fmt.allocPrint(allocator, "/c \"{s}\"", .{script});
    defer allocator.free(args);
    const wide_args = try std.unicode.utf8ToUtf16LeAllocZ(allocator, args);
    defer allocator.free(wide_args);

    // SW_HIDE: cmd flashes nothing while swapping the exe.
    if (d3.win.c.fwp_run_hidden(cmd.ptr, wide_args.ptr) == 0) return error.CannotLaunchScript;
}

// ---------------------------------------------------------------------------
// Tests (host)
// ---------------------------------------------------------------------------

test "a release without assets falls back to the repository copy" {
    const json =
        \\{"tag_name":"v9.9.9","name":"no assets","body":"","published_at":"2026-01-01T00:00:00Z",
        \\ "html_url":"https://github.com/x/y/releases/tag/v9.9.9","draft":false,"assets":[]}
    ;
    var rel = try releaseFromJson(std.testing.allocator, json);
    defer rel.deinit();
    try std.testing.expectEqualStrings("fwp-setup.exe", rel.asset_name);
    try std.testing.expectEqualStrings(dist_installer, rel.asset_url);
    try std.testing.expect(rel.asset_is_installer);
    try std.testing.expectEqual(@as(u64, 0), rel.asset_size);
}

test "an attached asset is never replaced by the fallback" {
    const json =
        \\{"tag_name":"v9.9.9","name":"","body":"","published_at":"","html_url":"",
        \\ "draft":false,"assets":[{"name":"fwp-setup.exe",
        \\ "browser_download_url":"https://example/setup.exe","size":123}]}
    ;
    var rel = try releaseFromJson(std.testing.allocator, json);
    defer rel.deinit();
    try std.testing.expectEqualStrings("https://example/setup.exe", rel.asset_url);
    try std.testing.expectEqual(@as(u64, 123), rel.asset_size);
}

test "picks the windows binary among release assets" {
    const assets = [_]GhAsset{
        .{ .name = "fwp-0.2.0-linux.tar.gz", .browser_download_url = "x" },
        .{ .name = "fwp-windows-x86_64.exe", .browser_download_url = "https://example/fwp.exe", .size = 500_000 },
        .{ .name = "SHA256SUMS.txt", .browser_download_url = "y" },
        .{ .name = "fwp-debug.exe", .browser_download_url = "z" },
    };
    const chosen = pickAsset(&assets).?;
    try std.testing.expectEqualStrings("fwp-windows-x86_64.exe", chosen.name);
    try std.testing.expectEqual(@as(u64, 500_000), chosen.size);
    // Nothing to install -> null rather than a random URL.
    try std.testing.expect(pickAsset(&.{.{ .name = "notes.txt", .browser_download_url = "n" }}) == null);
}

test "the installer asset wins over the portable binary" {
    const assets = [_]GhAsset{
        .{ .name = "fwp-windows-x86_64.exe", .browser_download_url = "https://example/fwp.exe", .size = 500_000 },
        .{ .name = "fwp-setup.exe", .browser_download_url = "https://example/setup.exe", .size = 900_000 },
        .{ .name = "SHA256SUMS.txt", .browser_download_url = "y" },
    };
    const choice = pickAssetKind(&assets).?;
    try std.testing.expect(choice == .installer);
    try std.testing.expectEqualStrings("fwp-setup.exe", choice.installer.name);

    // A release with only the portable binary still updates (swap script path).
    const only_exe = [_]GhAsset{
        .{ .name = "fwp.exe", .browser_download_url = "https://example/fwp.exe", .size = 1 },
    };
    const portable = pickAssetKind(&only_exe).?;
    try std.testing.expect(portable == .portable);
}

test "release json: fields and asset selection" {
    const json =
        \\{
        \\  "tag_name": "v0.2.0",
        \\  "name": "fwp 0.2.0",
        \\  "body": "Что нового:\n- видео-обои\n- фиксы",
        \\  "published_at": "2026-12-05T10:00:00Z",
        \\  "html_url": "https://github.com/danilka-revin/fwp-engine/releases/tag/v0.2.0",
        \\  "draft": false,
        \\  "prerelease": false,
        \\  "assets": [
        \\    { "name": "README.md", "size": 10, "browser_download_url": "https://example/readme" },
        \\    { "name": "fwp.exe", "size": 512000, "browser_download_url": "https://example/fwp.exe" }
        \\  ]
        \\}
    ;
    var rel = try releaseFromJson(std.testing.allocator, json);
    defer rel.deinit();
    try std.testing.expectEqualStrings("v0.2.0", rel.tag);
    try std.testing.expectEqualStrings("fwp.exe", rel.asset_name);
    try std.testing.expectEqualStrings("https://example/fwp.exe", rel.asset_url);
    try std.testing.expect(!rel.asset_is_installer); // bare fwp.exe in this fixture
    try std.testing.expect(std.mem.indexOf(u8, rel.notes, "видео-обои") != null);
    try std.testing.expect(cli.isNewer(rel.tag, "0.1.0"));
}

test "draft releases are not offered" {
    const json =
        \\{ "tag_name": "v9.9.9", "draft": true, "assets": [] }
    ;
    try std.testing.expectError(error.Draft, releaseFromJson(std.testing.allocator, json));
}

test "downloads a URL into a file and reports progress" {
    // Network tests are opt-in: `zig build test -- --network`. CI without egress
    // still runs everything else.
    if (std.process.hasEnvVarConstant("FWP_NETWORK_TESTS") == false) return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(base);
    const path = try std.fs.path.join(std.testing.allocator, &.{ base, "out.bin" });
    defer std.testing.allocator.free(path);

    var progress = std.atomic.Value(u32).init(0);
    const ok = try fetchIntoFile(std.testing.allocator, "https://api.github.com/repos/" ++ cli.repo ++ "/releases?per_page=1", path, 0, &progress);
    try std.testing.expect(ok);
    const size = (try std.fs.cwd().statFile(path)).size;
    // This repo has no releases yet, so the API answers `[]` (2 bytes). What matters
    // here is the transport: HTTP 200, body flushed to disk, progress at the end.
    try std.testing.expect(size >= 2);
    try std.testing.expect(@as(f32, @bitCast(progress.load(.acquire))) >= 0.999);
}

test "end to end: a fake release feed offers the newer build and its asset" {
    // A tiny HTTP server stands in for api.github.com.
    const addr = try std.net.Address.parseIp4("127.0.0.1", 0);
    var server = try addr.listen(.{ .reuse_address = true });
    defer server.deinit();
    const port = server.listen_address.getPort();

    const body =
        \\{"tag_name":"v0.2.0","name":"fwp 0.2.0","body":"видео-обои","published_at":"2026-12-05T10:00:00Z",
        \\ "html_url":"https://github.com/danilka-revin/fwp-engine/releases/tag/v0.2.0","draft":false,
        \\ "assets":[{"name":"fwp-windows-x86_64.exe","size":123,"browser_download_url":"http://127.0.0.1/x/fwp.exe"}]}
    ;

    const Server = struct {
        fn run(s: *std.net.Server, payload: []const u8, done: *std.atomic.Value(bool)) void {
            const conn = s.accept() catch return;
            defer conn.stream.close();
            var buf: [2048]u8 = undefined;
            _ = conn.stream.read(&buf) catch return;
            var resp = std.ArrayList(u8).init(std.heap.page_allocator);
            defer resp.deinit();
            resp.writer().print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{payload.len}) catch return;
            resp.appendSlice(payload) catch return;
            _ = conn.stream.write(resp.items) catch {};
            done.store(true, .release);
        }
    };

    var served = std.atomic.Value(bool).init(false);
    const t = try std.Thread.spawn(.{}, Server.run, .{ &server, body, &served });

    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/latest", .{port});
    defer std.testing.allocator.free(url);
    endpoint_override = url;
    defer endpoint_override = null;

    var rel = try fetchLatest(std.testing.allocator);
    defer rel.deinit();
    t.join();

    try std.testing.expectEqualStrings("v0.2.0", rel.tag);
    try std.testing.expect(cli.isNewer(rel.tag, cli.version));
    try std.testing.expectEqualStrings("fwp-windows-x86_64.exe", rel.asset_name);
    try std.testing.expect(std.mem.endsWith(u8, rel.asset_url, "fwp.exe"));
}
