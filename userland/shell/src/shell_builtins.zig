const std = @import("std");

pub const shell_builtins = .{
    .exit = exit,
    .cd = cd,
};

pub const Shell = struct {
    stdout: *std.Io.Writer,
    stdin: *std.Io.Reader,
    io: std.Io,
    env: *std.process.Environ.Map,
};

pub fn run(shell: *const Shell, cmd: []const u8, args: []const []const u8) !void {
    const info = @typeInfo(@TypeOf(shell_builtins));
    if (info != .@"struct") @compileError("shell_builtins must be a struct");
    inline for (info.@"struct".field_names) |field| {
        if (std.mem.eql(u8, field, cmd)) {
            return @field(shell_builtins, field)(shell, args[1..]);
        }
    } else {
        return error.CommandNotFound;
    }
}

pub fn exit(shell: *const Shell, args: []const []const u8) !void {
    const number = if (args.len >= 1) std.fmt.parseInt(u8, args[0], 10) catch |err| {
        std.log.err("Invalid exit code: {any}", .{err});
        return error.InvalidArgument;
    } else 0;

    shell.stdout.print("Are u sure u wanna abort the shell, aborting the shell will freeze the screen as it will constantly be trying to remove first task. are u sure u wanna do this? (y/n): ", .{}) catch |err| {
        std.log.err("Error writing to stdout: {any}", .{err});
        return error.IOError;
    };

    try shell.stdout.flush();

    const c = try shell.stdin.takeByte();
    if (c != 'y') {
        shell.stdout.print("Aborting shell cancelled.\n", .{}) catch |err| {
            std.log.err("Error writing to stdout: {any}", .{err});
            return error.IOError;
        };
        try shell.stdout.flush();
        return;
    }

    std.process.exit(number);
}

pub fn cd(shell: *const Shell, args: []const []const u8) !void {
    if (args.len == 0) {
        const home = shell.env.get("HOME") orelse "/";
        std.process.setCurrentPath(shell.io, home) catch |err| {
            std.log.err("Failed to change directory to {s}: {any}", .{ home, err });
            return error.IOError;
        };
        return;
    }

    const path = args[0];
    std.process.setCurrentPath(shell.io, path) catch |err| {
        std.log.err("Failed to change directory to {s}: {any}", .{ path, err });
        return error.IOError;
    };
}
