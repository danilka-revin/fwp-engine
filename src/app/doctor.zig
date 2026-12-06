//! Headless diagnostics: `fwp --doctor` scans the installed library and loads every
//! wallpaper through the real renderer, printing the same honest report the UI shows.
//! Meant for verifying an install on a user's machine and for bug reports.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");
const sfc = @import("../platform/surface.zig");
const library = @import("library.zig");
const player = @import("player.zig");

const win = d3.win;

pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    const out = std.io.getStdOut().writer();

    var lib = library.Library.init(allocator);
    defer lib.deinit();

    // `--load <dir>`: check one wallpaper folder (local projects, not in Steam).
    if (args.len >= 2 and std.mem.eql(u8, args[0], "--load")) {
        lib.scan();
        try checkOne(allocator, out, args[1], lib.assetsDir());
        return 0;
    }

    lib.scan();
    try printEnvironment(out, &lib, args.len > 0 and std.mem.eql(u8, args[0], "--scan"));
    if (args.len > 0 and std.mem.eql(u8, args[0], "--scan")) return 0;
    if (lib.items.items.len == 0) return 0;

    var engine = sfc.Engine.init(allocator) catch |err| {
        try out.print("!! D3D11 device failed: {s} (cannot evaluate shaders)\n", .{@errorName(err)});
        return 2;
    };
    defer engine.deinit();
    var gpu = d3.Gpu.init(allocator, 1920, 1080) catch |err| {
        try out.print("!! scene renderer failed: {s}\n", .{@errorName(err)});
        return 2;
    };
    defer gpu.deinit();

    var pl = player.Player.init(allocator, &gpu);
    defer pl.deinit();

    var full: usize = 0;
    var partial: usize = 0;
    var broken: usize = 0;

    for (lib.items.items, 0..) |item, idx| {
        pl.load(item.path, lib.assetsDir()) catch |err| {
            try out.print("[{d:>3}] {s:<10} {s}\n      !! load failed: {s}\n", .{ idx + 1, item.id, cut(item.title, 48), @errorName(err) });
            broken += 1;
            continue;
        };
        const r = &pl.report;
        try out.print("[{d:>3}] {s:<10} {s:<48} {s:<10} {s}\n", .{
            idx + 1,
            cut(item.id, 10),
            cut(item.title, 48),
            @tagName(r.kind),
            r.headline,
        });
        if (r.kind == .scene or r.kind == .video) {
            try out.print("      objects {d}, textures {d}/{d}, shaders {d}/{d}, compat {d:.0}%\n", .{
                r.objects,
                r.textures_ok,
                r.textures_ok + r.textures_failed,
                r.passes_ok,
                r.passes_ok + r.passes_failed,
                r.compat * 100,
            });
        }
        for (r.notes.items) |n| {
            try out.print("      {s} {s}\n", .{ switch (n.severity) {
                .info => "  ",
                .warning => "! ",
                .unsupported => "x ",
            }, n.text });
        }
        switch (r.kind) {
            .scene => if (r.compat >= 0.999) {
                full += 1;
            } else if (r.passes_ok > 0) {
                partial += 1;
            } else {
                broken += 1;
            },
            .video => full += 1,
            else => broken += 1,
        }
    }

    try out.print("\nsummary: {d} full, {d} partial, {d} unsupported of {d}\n", .{
        full, partial, broken, lib.items.items.len,
    });
    return if (broken == 0) 0 else 1;
}

fn checkOne(allocator: std.mem.Allocator, out: anytype, dir: []const u8, assets: ?[]const u8) !void {
    var engine = sfc.Engine.init(allocator) catch |err| {
        try out.print("!! D3D11 device failed: {s}\n", .{@errorName(err)});
        return;
    };
    defer engine.deinit();
    var gpu = d3.Gpu.init(allocator, 1920, 1080) catch |err| {
        try out.print("!! renderer failed: {s}\n", .{@errorName(err)});
        return;
    };
    defer gpu.deinit();
    var pl = player.Player.init(allocator, &gpu);
    defer pl.deinit();

    pl.load(dir, assets) catch |err| {
        try out.print("{s}: load failed: {s}\n", .{ dir, @errorName(err) });
        return;
    };
    const r = &pl.report;
    try out.print("{s}: {s}, {s}\n", .{ dir, @tagName(r.kind), r.headline });
    try out.print("  title    {s}\n", .{r.title});
    try out.print("  objects  {d}\n", .{r.objects});
    try out.print("  textures {d} ok, {d} failed\n", .{ r.textures_ok, r.textures_failed });
    try out.print("  shaders  {d} ok, {d} failed (compat {d:.0}%)\n", .{ r.passes_ok, r.passes_failed, r.compat * 100 });
    for (r.notes.items) |n| try out.print("  note: {s}\n", .{n.text});
}

fn printEnvironment(out: anytype, lib: *const library.Library, short: bool) !void {
    try out.print("fwp {s} — diagnostics\n", .{"0.1.0"});
    if (lib.install) |inst| {
        try out.print("steam    {s}\n", .{inst.steam_root});
        if (inst.libraries.items.len > 1) {
            try out.print("libraries {d}\n", .{inst.libraries.items.len});
        }
        if (inst.we_dir) |we| {
            try out.print("engine   {s}\n", .{we});
            if (inst.assets_dir) |a| try out.print("shaders  {s}\n", .{a});
        } else {
            try out.print("engine   NOT FOUND (Wallpaper Engine is required for shared shaders)\n", .{});
        }
        try out.print("workshop {d} installed wallpapers\n", .{lib.items.items.len});
    } else {
        try out.print("steam    NOT FOUND\n", .{});
    }
    if (lib.status.len > 0) try out.print("note     {s}\n", .{lib.status});
    if (short) {
        for (lib.items.items, 0..) |item, idx| {
            try out.print("[{d:>3}] {s:<10} {s:<48} {s}\n", .{ idx + 1, cut(item.id, 10), cut(item.title, 48), item.project_type });
        }
        return;
    }
    if (lib.items.items.len > 0) try out.print("\n", .{});
}

fn cut(s: []const u8, n: usize) []const u8 {
    return if (s.len <= n) s else s[0..n];
}

/// `fwp --check-updates`: human output for the release check (CI / scripts / support).
pub fn runUpdateCheck(allocator: std.mem.Allocator, verbose: bool) !u8 {
    const out = std.io.getStdOut().writer();
    const cli = @import("../cli.zig");
    const update = @import("update.zig");

    try out.print("fwp {s} — checking GitHub releases for {s}\n", .{ cli.version, cli.repo });
    var rel = update.fetchLatest(allocator) catch |err| switch (err) {
        error.NoMoreReleases => {
            try out.print("no releases published yet\n", .{});
            return 0;
        },
        else => {
            try out.print("check failed: {s}\n", .{@errorName(err)});
            return 2;
        },
    };
    defer rel.deinit();

    if (!cli.isNewer(rel.tag, cli.version)) {
        try out.print("up to date ({s})\n", .{rel.tag});
        return 0;
    }
    try out.print("update available: {s}\n", .{rel.tag});
    if (verbose) {
        try out.print("  name  {s}\n", .{rel.name});
        if (rel.asset_name.len > 0) {
            try out.print("  asset {s} ({d} bytes)\n", .{ rel.asset_name, rel.asset_size });
        } else {
            try out.print("  asset none (release has no .exe)\n", .{});
        }
        try out.print("  page  {s}\n", .{rel.html_url});
    }
    return 1;
}
