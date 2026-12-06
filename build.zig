const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_windows = target.result.os.tag == .windows;

    // ------------------------------------------------------------------
    // fwp.exe (GUI subsystem on Windows)
    // ------------------------------------------------------------------
    const exe = b.addExecutable(.{
        .name = "fwp",
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });

    exe.root_module.strip = optimize != .Debug;
    if (is_windows) {
        exe.subsystem = .Windows;
        exe.linkLibC();
        exe.addIncludePath(b.path("src/platform"));
        exe.addCSourceFile(.{ .file = b.path("src/platform/win_com.c"), .flags = &.{ "-O2" } });
        linkWindows(exe);
    }
    b.installArtifact(exe);

    // `zig build run`
    const run = b.addRunArtifact(exe);
    if (b.args) |args| run.addArgs(args);
    b.step("run", "Run fwp").dependOn(&run.step);

    // ------------------------------------------------------------------
    // Host unit tests: parsers, translators, values, steam discovery.
    // These run on the build host (Linux/macOS) and never touch Win32.
    // ------------------------------------------------------------------
    const tests = b.addTest(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = b.graph.host,
        .optimize = .Debug,
    });
    // Host tests only need *a* payload with a matching digest; the real payload is
    // the Windows exe. A generated PE-shaped stub keeps the check honest without
    // pulling Win32 headers into a Linux test build.
    const stub = b.addWriteFiles();
    var stub_bytes: [256 * 1024]u8 = undefined;
    @memset(&stub_bytes, 0x90);
    stub_bytes[0] = 'M';
    stub_bytes[1] = 'Z';
    const stub_lazy = stub.add("payload-stub.exe", &stub_bytes);
    tests.root_module.addAnonymousImport("payload_bin", .{ .root_source_file = stub_lazy });
    tests.root_module.addAnonymousImport("sums_bin", .{ .root_source_file = host_sums_file(b, stub_lazy) });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests (host)").dependOn(&run_tests.step);

    // ------------------------------------------------------------------
    // `zig build release` — the single asset published on GitHub Releases.
    // Always x86_64 Windows ReleaseSmall, independent of the host.
    // ------------------------------------------------------------------
    const rel_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });
    const rel_exe = b.addExecutable(.{
        .name = "fwp",
        .root_source_file = b.path("src/main.zig"),
        .target = rel_target,
        .optimize = .ReleaseSmall,
    });
    rel_exe.root_module.strip = true;
    rel_exe.subsystem = .Windows;
    rel_exe.linkLibC();
    rel_exe.addIncludePath(b.path("src/platform"));
    rel_exe.addCSourceFile(.{ .file = b.path("src/platform/win_com.c"), .flags = &.{ "-O2" } });
    linkWindows(rel_exe);
    const rel_step = b.addInstallArtifact(rel_exe, .{ .dest_sub_path = "fwp-windows-x86_64.exe" });
    b.step("release", "Build the Windows release asset (fwp-windows-x86_64.exe)").dependOn(&rel_step.step);

    // ------------------------------------------------------------------
    // Windows installer: a GUI .exe with the built fwp.exe embedded, plus the
    // checksum file used to verify the payload before anything is written.
    // ------------------------------------------------------------------
    const win_target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu });

    // SHA256SUMS is produced by running tools/hashfile.zig on the exact binary
    // that gets embedded, so a rebuild can never carry a stale digest.
    const hash_tool = b.addExecutable(.{
        .name = "hashfile",
        .root_source_file = b.path("tools/hashfile.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSmall,
    });
    const hash_run = b.addRunArtifact(hash_tool);
    hash_run.addFileArg(rel_exe.getEmittedBin());
    const sums_lazy = hash_run.captureStdOut();
    const sums_file = b.addWriteFiles();
    const sums_final = sums_file.addCopyFile(sums_lazy, "sums.txt");

    const installer = b.addExecutable(.{
        .name = "fwp-setup",
        .root_source_file = b.path("src/installer/main.zig"),
        .target = win_target,
        .optimize = .ReleaseSmall,
    });
    installer.subsystem = .Windows;
    installer.root_module.strip = true;
    installer.linkLibC();
    installer.root_module.addAnonymousImport("payload_bin", .{ .root_source_file = rel_exe.getEmittedBin() });
    installer.root_module.addAnonymousImport("sums_bin", .{ .root_source_file = sums_final });
    for ([_][]const u8{ "ole32", "advapi32", "user32", "shell32", "kernel32" }) |l| installer.linkSystemLibrary(l);

    const installer_step = b.addInstallArtifact(installer, .{ .dest_sub_path = "fwp-setup.exe" });
    b.step("installer", "Build the Windows installer (fwp-setup.exe)").dependOn(&installer_step.step);

    b.step("setup", "Alias for `installer`").dependOn(&installer_step.step);

}

/// SHA256SUMS for the host-test payload, computed with the same tool the installer uses.
fn host_sums_file(b: *std.Build, payload: std.Build.LazyPath) std.Build.LazyPath {
    const hash_tool = b.addExecutable(.{
        .name = "hashfile-test",
        .root_source_file = b.path("tools/hashfile.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSmall,
    });
    const run = b.addRunArtifact(hash_tool);
    run.addFileArg(payload);
    const files = b.addWriteFiles();
    return files.addCopyFile(run.captureStdOut(), "sums.txt");
}

fn linkWindows(exe: *std.Build.Step.Compile) void {
    exe.linkLibC();
    // System libs available through mingw import libs shipped with Zig.
    const libs = [_][]const u8{
        "d3d11",   "dxgi",    "d2d1",   "dwrite", "dwmapi",
        "shcore",  "shell32", "ole32",  "uuid",   "windowscodecs",
        "mfplat",  "mfreadwrite", "mf", "propsys", "advapi32",
        "user32",  "gdi32",   "psapi",  "ntdll",  "winmm",
        // HTTPS updater (std.http over Schannel-style TLS) + system cert store.
        "ws2_32",  "crypt32", "ncrypt",
    };
    for (libs) |l| exe.linkSystemLibrary(l);
}
