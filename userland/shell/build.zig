const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .root_source_file = b.path("src/main.zig"),
        .single_threaded = true,
        .link_libc = true,
    });

    const exe = b.addExecutable(.{
        .name = "shell",
        .root_module = mod,
        .linkage = .dynamic,
    });
    exe.pie = false;

    b.installArtifact(exe);
}
