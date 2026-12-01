const std = @import("std");
const linux = std.os.linux;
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
        if (s_builtins.run(&shell, cmd, list.items)) |_| {
            continue;
        } else |err| {
            if (err != error.CommandNotFound) {
                std.log.err("Failed to run builtin command: {any}", .{err});
                continue;
            }
        }

        // FIX: this is a temporary solution right now, (ai gen to get it up and running) later we need to at pipe2 so we can use the higher zig api
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const argv = try allocator.allocSentinel(?[*:0]const u8, list.items.len, null);
        for (list.items, 0..) |arg, i| argv[i] = (try allocator.dupeZ(u8, arg)).ptr;
        const envp = [_:null]?[*:0]const u8{
            "PATH=/bin",
            "NAME=LazyOS",
            "HOST=QEMU",
            "TEST=1",
        };

        const pid = linux.fork();
        const fork_error = std.posix.errno(pid);
        if (fork_error != .SUCCESS) {
            std.log.err("Failed to fork: {t}", .{fork_error});
            continue;
        }
        if (pid == 0) {
            const exec_error = std.posix.errno(linux.execve(argv[0].?, argv.ptr, &envp));
            std.log.err("Failed to execute {s}: {t}", .{ resolved_path, exec_error });
            linux.exit(if (exec_error == .NOENT) 127 else 126);
        }

        var status: u32 = 0;
        const waited = while (true) {
            const wait_error = std.posix.errno(linux.wait4(@intCast(pid), &status, 0, null));
            if (wait_error == .INTR) continue;
            if (wait_error != .SUCCESS) {
                std.log.err("Failed to wait for child process: {t}", .{wait_error});
                break false;
            }
            break true;
        };
        if (!waited) continue;

        if (linux.W.IFEXITED(status)) {
            if (status != 0)
                try stdout.print("Process exited with code: {d}\n", .{linux.W.EXITSTATUS(status)});
        } else if (linux.W.IFSIGNALED(status)) {
            try stdout.print("Process terminated by signal: {d}\n", .{@intFromEnum(linux.W.TERMSIG(status))});
        } else {
            try stdout.print("Process exited with unknown status: {d}\n", .{status});
        }
    }
}
