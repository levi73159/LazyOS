const std = @import("std");
const builtin = @import("builtin");
const Options = @import("Options.build.zig");

const Image = @import("image.build.zig").Image;

pub fn addSteps(b: *std.Build, opts: Options, img: Image) void {
    const run_cmd = b.addSystemCommand(&.{"qemu-system-x86_64"});
    run_cmd.addArg("-hda");
    run_cmd.addFileArg(img.path);
    run_cmd.addArgs(&.{
        "-machine", "q35,accel=kvm",
        "-cpu",     "host",
        "-display", opts.display,
        "-serial",  "stdio",
        "-m",       "4G",
    });
    if (findOVMF(b)) |ovmf_path| {
        run_cmd.addArgs(&.{ "-bios", ovmf_path });
    } else {
        const missing = b.addFail("OVMF firmware file not found. Please use the -DOVMF option to specify the path to the OVMF firmware file.");
        run_cmd.step.dependOn(&missing.step);
    }
    if (opts.stal) {
        run_cmd.addArgs(&.{ "-no-reboot", "-no-shutdown" });
    }
    if (opts.debug_int) {
        run_cmd.addArgs(&.{ "-d", "int" });
    }
    run_cmd.step.dependOn(img.step);

    const debug_cmd = b.addSystemCommand(&.{"scripts/debug.sh"});
    debug_cmd.addFileArg(img.path);
    debug_cmd.step.dependOn(img.step);

    b.step("run", "Run the operating system").dependOn(&run_cmd.step);
    b.step("debug", "Debug the operating system").dependOn(&debug_cmd.step);
}

fn findOVMF(b: *std.Build) ?[]const u8 {
    const arch_paths = [_][]const u8{
        "/usr/share/ovmf/x64/OVMF.4m.fd",
        "/usr/share/edk2/x64/OVMF.4m.fd",
        "/usr/share/edk2-ovmf/x64/OVMF.4m.fd",
        "/usr/share/ovmf/x64/OVMF.fd",
        "/usr/share/edk2/x64/OVMF.fd",
        "/usr/share/edk2-ovmf/x64/OVMF.fd",
    };

    const debian_paths = [_][]const u8{
        // Debian, Ubuntu, Linux Mint
        "/usr/share/ovmf/OVMF.fd",
        "/usr/share/qemu/OVMF.fd",
    };

    const fedora_paths = [_][]const u8{
        "/usr/share/edk2/ovmf/OVMF.stateless.fd",
        // Older package layouts
        "/usr/share/edk2/ovmf/OVMF-pure-efi.fd",
        "/usr/share/edk2/ovmf/OVMF.fd",
    };

    const opensuse_paths = [_][]const u8{
        "/usr/share/qemu/ovmf-x86_64.bin",
    };

    const paths = arch_paths ++ debian_paths ++ fedora_paths ++ opensuse_paths;

    const ovmf_path = b.option([]const u8, "OVMF", "Path to OVMF firmware file (e.g. /usr/share/ovmf/x64/OVMF.4m.fd)") orelse null;
    if (ovmf_path) |p| return p;

    const os_tag = builtin.os.tag;
    switch (os_tag) {
        .linux => {},
        // TODO: add support for other OSes
        else => {
            std.debug.print("Warning: OVMF firmware path detection is only implemented and tested for Linux.\n", .{});
        },
    }

    for (paths) |path| {
        std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch continue;
        return path;
    }
    return null;
}

fn getDistro(b: *std.Build) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const contents = cwd.readFileAlloc(
        b.graph.io,
        "/etc/os-release",
        b.allocator,
        .limited(64 * 1024),
    ) catch try cwd.readFileAlloc(
        b.graph.io,
        "/usr/lib/os-release",
        b.allocator,
        .limited(64 * 1024),
    );

    var lines = std.mem.tokenizeScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "ID=")) {
            return std.mem.trim(u8, line[3..], " \t\r\"'");
        }
    }

    return error.MissingDistroId;
}
