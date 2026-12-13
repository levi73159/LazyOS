const std = @import("std");
const exit = std.process.exit;

const Options = @import("Options.build.zig");

pub const Programs = struct {
    step: *std.Build.Step,
    check: *std.Build.Step,
    dir: std.Build.LazyPath,
    libs_dir: std.Build.LazyPath,
};

pub fn make(b: *std.Build, opts: Options) Programs {
    const rel_path = "programs";

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .dynamic_linker = .none,
        .ofmt = .elf,
        .os_tag = .linux,
    });

    const optimize = opts.optimize;

    const step = b.step("build-userland", "Build userland programs");

    const coreutils = b.addSystemCommand(&.{ "bash", "scripts/build_coreutils.sh" });
    step.dependOn(&coreutils.step);

    // pull the artifact into ROOT's builder and install it there
    const shell_dep = b.dependency("shell", .{
        .target = target,
        .optimize = optimize,
    });

    const shell_exe = shell_dep.artifact("shell");
    const shell_check = b.addExecutable(.{
        .name = "shell-check",
        .root_module = shell_exe.root_module,
        .linkage = .static,
    });
    shell_check.pie = false;
    const install_shell = b.addInstallArtifact(shell_exe, .{ .dest_dir = .{ .override = .{ .custom = rel_path } } });
    install_shell.step.dependOn(&shell_exe.step);
    step.dependOn(&install_shell.step);

    const libs = buildLibs(b);
    step.dependOn(libs.step);

    const c_programs = buildC(b, rel_path, libs);
    step.dependOn(c_programs);

    return .{
        .step = step,
        .check = &shell_check.step,
        .dir = b.graph.path(.install_prefix, rel_path),
        .libs_dir = libs.dir,
    };
}

fn buildC(b: *std.Build, out: []const u8, libs: Libraries) *std.Build.Step {
    const programs = "userland/programs";

    var dir = b.root.openDir(b.graph.io, programs, .{ .iterate = true }) catch |err| {
        std.log.err("Failed to open {s}: {s}", .{ programs, @errorName(err) });
        exit(1);
    };
    defer dir.close(b.graph.io);

    const step = b.step("make-c-programs", "Build all C programs (userland/programs)");

    var it = dir.iterate();
    while (it.next(b.graph.io) catch |err| @panic(@errorName(err))) |entry| {
        if (entry.kind != .directory) continue;

        const name = entry.name;
        const path = b.pathJoin(&.{ programs, name });

        const cmd = b.addSystemCommand(&.{ "make", "-C" });
        cmd.addDirectoryArg(b.path(path));

        // iterate contents and add it as input to cmd args
        var program_dir = dir.openDir(b.graph.io, name, .{ .iterate = true }) catch |err| {
            std.log.err("Failed to open {s}: {s}", .{ name, @errorName(err) });
            exit(1);
        };
        defer program_dir.close(b.graph.io);

        var program_it = program_dir.iterate();
        while (program_it.next(b.graph.io) catch |err| @panic(@errorName(err))) |program_entry| {
            if (program_entry.kind != .file) continue;
            cmd.addFileInput(b.path(b.pathJoin(&.{ path, program_entry.name })));
        }

        // Link against tracked library outputs, so changes rebuild consumers.
        cmd.step.dependOn(libs.step);
        cmd.addDirectoryArg2(libs.dir, .{ .prefix = "LIB_DIR=", .make_absolute = true });
        for (libs.files) |file| cmd.addFileInput(file);

        const dupe_name = b.dupe(name);
        // make -C changes directories, so output paths must remain absolute.
        const output_file = cmd.addOutputFileArg2(name, .{ .prefix = "OUT=", .make_absolute = true });
        _ = cmd.addOutputDirectoryArg2("cache", .{ .prefix = "OBJ_DIR=", .make_absolute = true });

        const install_file = b.addInstallFileWithDir(output_file, .{ .custom = out }, dupe_name);
        install_file.step.dependOn(&cmd.step);

        step.dependOn(&install_file.step);
    }

    return step;
}

const Libraries = struct {
    step: *std.Build.Step,
    dir: std.Build.LazyPath,
    files: []const std.Build.LazyPath,
};

fn buildLibs(b: *std.Build) Libraries {
    const libraries = "userland/libs";
    var dir = b.root.openDir(b.graph.io, libraries, .{ .iterate = true }) catch |err| {
        std.log.err("Failed to open {s}: {s}", .{ libraries, @errorName(err) });
        exit(1);
    };
    defer dir.close(b.graph.io);

    const step = b.step("make-c-libs", "Build shared libraries (userland/libs)");
    const staged = b.addWriteFiles();
    var outputs: std.ArrayList(std.Build.LazyPath) = .empty;

    var it = dir.iterate();
    while (it.next(b.graph.io) catch |err| @panic(@errorName(err))) |entry| {
        if (entry.kind != .directory) continue;
        const path = b.pathJoin(&.{ libraries, entry.name });
        const name = b.fmt("lib{s}.so", .{entry.name});
        const cmd = b.addSystemCommand(&.{ "make", "-C" });
        cmd.addDirectoryArg(b.path(path));

        var library_dir = dir.openDir(b.graph.io, entry.name, .{ .iterate = true }) catch |err| {
            std.log.err("Failed to open {s}: {s}", .{ path, @errorName(err) });
            exit(1);
        };
        defer library_dir.close(b.graph.io);
        var library_it = library_dir.iterate();
        while (library_it.next(b.graph.io) catch |err| @panic(@errorName(err))) |file| {
            if (file.kind != .file) continue;
            cmd.addFileInput(b.path(b.pathJoin(&.{ path, file.name })));
        }

        const output = cmd.addOutputFileArg2(name, .{ .prefix = "OUT=", .make_absolute = true });
        _ = cmd.addOutputDirectoryArg2("cache", .{ .prefix = "OBJ_DIR=", .make_absolute = true });
        outputs.append(b.allocator, output) catch @panic("OOM");
        _ = staged.addCopyFile(output, name);
        const install = b.addInstallFileWithDir(output, .lib, name);
        step.dependOn(&install.step);
    }
    step.dependOn(&staged.step);
    return .{
        .step = step,
        .dir = staged.getDirectory(),
        .files = outputs.toOwnedSlice(b.allocator) catch @panic("OOM"),
    };
}
