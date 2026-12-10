const std = @import("std");
const exit = std.process.exit;

const uacpi = @import("build/uacpi.build.zig");
const assets = @import("build/assets.build.zig");
const image = @import("build/image.build.zig");
const qemu = @import("build/qemu.build.zig");
const prgs = @import("build/programs.build.zig");

const Options = @import("build/Options.build.zig");

pub fn build(b: *std.Build) void {
    const options = Options.parse(b);

    const kernel_dep = b.dependency("kernel", .{
        .optimize = options.optimize,
        .uacpi = b.path("vendor/uACPI/include/"),
    });
    const kernel_mod = kernel_dep.module("kernel");
    const kernel_exe = kernel_dep.artifact("kernel");

    b.installArtifact(kernel_exe);

    uacpi.link(b, kernel_mod);

    // A separate compilation with no requested binary output lets ZLS collect
    // compiler diagnostics without installing artifacts or building disk images.
    const check = b.step("check", "Check the kernel and Zig shell without installing");
    const kernel_check = b.addExecutable(.{
        .name = "kernel-check",
        .root_module = kernel_mod,
        .use_llvm = true,
        .use_lld = true,
    });
    kernel_check.entry = .disabled;
    kernel_check.pie = false;
    kernel_check.setLinkerScript(kernel_dep.path("linker.ld"));
    check.dependOn(&kernel_check.step);

    const converted = assets.convert(b);
    const programs = prgs.make(b, options);
    check.dependOn(programs.check);
    const img = image.make(b, kernel_exe, programs, converted, options.vdi, options.preserve_uuid);

    qemu.addSteps(b, options, img);
}
