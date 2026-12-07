const std = @import("std");
const linux = std.os.linux;
const s_builtins = @import("shell_builtins.zig");

fn handleSigint(_: std.posix.SIG) callconv(.c) void {
    // Return without terminating the shell.
}

pub fn main(init: std.process.Init) !void {
    const stdin_file = std.Io.File.stdin();
    const stdout_file = std.Io.File.stdout();

    var reader_buf: [1024]u8 = undefined;
    var writer_buf: [1024]u8 = undefined;
    var cwd_buf: [1024]u8 = undefined;

    var reader = stdin_file.reader(init.io, &reader_buf);
    var writer = stdout_file.writer(init.io, &writer_buf);

    const stdin = &reader.interface;
    const stdout = &writer.interface;

    const action = std.posix.Sigaction{
        .handler = .{ .handler = &handleSigint },
        .flags = 0,
        .mask = std.posix.sigemptyset(),
    };
    std.posix.sigaction(.INT, &action, null);

    std.log.info("Welcome to lazy os!", .{});
    var env_it = init.environ_map.iterator();
    while (env_it.next()) |entry| {
        std.debug.print("ENV: {s}={s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
    }

    while (true) {
        const prompt = " : (USER SHELL) > ";
        const read = std.process.currentPath(init.io, &cwd_buf) catch |err| {
            std.log.err("Failed to get current working directory: {any}", .{err});
            return error.IOError;
        };
        if (read == 0) {
            std.log.err("Current working directory is empty", .{});
            return error.IOError;
        }
        const cwd = cwd_buf[0..read];

        try stdout.print("{s}{s}", .{ cwd, prompt });
        try stdout.flush();

        const line = stdin.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                try stdout.print("Input line too long\n", .{});
                _ = try stdin.discardRemaining();
                continue;
            },
            else => return err,
        } orelse break;

        if (line.len == 0) continue;

        var args = std.mem.tokenizeScalar(u8, line, ' ');
        const shell = s_builtins.Shell{
            .stdout = stdout,
            .stdin = stdin,
            .io = init.io,
            .env = init.environ_map,
        };

        var list = std.ArrayList([]const u8).empty;
        defer list.deinit(init.gpa);

        const cmd = args.next() orelse continue;

        const resolved_path = try std.fs.path.resolve(init.gpa, &.{ "/bin", cmd });
        defer init.gpa.free(resolved_path);

        try list.append(init.gpa, resolved_path);

        while (args.next()) |arg| {
            try list.append(init.gpa, arg);
        }

        // Builtins must run in the parent so cd and exit affect this shell.
        if (s_builtins.run(&shell, cmd, list.items)) {
            continue;
        } else |err| {
            if (err != error.CommandNotFound) {
                std.log.err("Failed to run builtin command: {any}", .{err});
                continue;
            }
        }

        var child = std.process.spawn(init.io, .{
            .argv = list.items,
        }) catch |err| {
            std.log.err("Failed to spawn child process: {any}", .{err});
            continue;
        };

        const term = child.wait(init.io) catch |err| {
            std.log.err("Failed to wait for child process: {any}", .{err});
            continue;
        };

        switch (term) {
            .exited => |code| if (code != 0) {
                std.log.err("Child process exited with code {d}", .{code});
            },
            .signal => |sig| {
                std.log.err("Child process terminated by signal {d}", .{sig});
            },
            .stopped => |sig| {
                std.log.err("Child process stopped by signal {d}", .{sig});
            },
            .unknown => {
                std.log.err("Child process terminated with unknown status", .{});
            },
        }
    }
}
