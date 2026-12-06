const std = @import("std");

const Self = @This();

debug_int: bool,
stal: bool,
display: []const u8,
optimize: std.builtin.Optimize,

pub fn parse(b: *std.Build) Self {
    return .{
        .debug_int = b.option(bool, "int", "turn on interrupt logging") orelse false,
        .stal = b.option(bool, "stal", "no reboot/shutdown") orelse false,
        .display = b.option([]const u8, "display", "qemu display") orelse "sdl,gl=on",
        .optimize = b.option(std.builtin.Optimize, "optimize", "set the optimization mode") orelse switch (b.graph.release_mode) {
            .off, .any, .safe => .safe,
            .fast => .fast,
            .small => .small,
        },
    };
}
