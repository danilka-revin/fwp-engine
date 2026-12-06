//! Host-side test runner (no Win32 dependencies).
test {
    _ = @import("core/value.zig");
    _ = @import("core/reader.zig");
    _ = @import("format/pkg.zig");
    _ = @import("format/tex.zig");
    _ = @import("steam.zig");
    _ = @import("vfs.zig");
    _ = @import("core/math.zig");
    _ = @import("scene/types.zig");
    _ = @import("scene/parse.zig");
    _ = @import("shader/translate.zig");
    _ = @import("theme.zig");
    _ = @import("cli.zig");
    _ = @import("app/update.zig");
    _ = @import("app/library.zig");
    _ = @import("app/settings.zig");
    _ = @import("scratch/unit.zig");
    _ = @import("installer/root.zig");
}
