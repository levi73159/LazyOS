const std = @import("std");

const Self = @This();

debug_int: bool,
stal: bool,
vdi: bool,
preserve_uuid: bool,
display: []const u8,
optimize: std.builtin.Optimize,

pub fn parse(b: *std.Build) Self {
    return .{
        .debug_int = b.option(bool, "int", "turn on interrupt logging") orelse false,
        .stal = b.option(bool, "stal", "no reboot/shutdown") orelse false,
        .vdi = b.option(bool, "vdi", "Also build a VirtualBox VDI disk image") orelse false,
        .preserve_uuid = b.option(bool, "preserve-uuid", "Preserve the installed VDI UUID when building with -Dvdi=true") orelse false,
        .display = b.option([]const u8, "display", "qemu display") orelse "sdl,gl=on",
        .optimize = b.option(std.builtin.Optimize, "optimize", "set the optimization mode") orelse switch (b.graph.release_mode) {
            .off, .any, .safe => .safe,
            .fast => .fast,
            .small => .small,
        },
    };
}
