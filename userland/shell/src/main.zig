const std = @import("std");
const s_builtins = @import("shell_builtins.zig");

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
        const cmd = args.next() orelse continue;

        const shell = s_builtins.Shell{
            .stdout = stdout,
            .stdin = stdin,
            .io = init.io,
            .env = init.environ_map,
        };

        var list = std.ArrayList([]const u8).empty;
        defer list.deinit(init.gpa);

        while (args.next()) |arg| {
            try list.append(init.gpa, arg);
        }

        s_builtins.run(&shell, cmd, list.items) catch |err| {
            std.log.err("Error executing command: {s}", .{@errorName(err)});
            continue;
        };
    }
}
