const std = @import("std");
const root = @import("root");
const io = root.io;
const allocator = root.heap.allocator;

const PipeEnd = @import("PipeEnd.zig"); // What our private data is in file.private
const Pipe = @import("../Pipe.zig");
const File = root.fs.File;
const FS = root.fs.FileSystem;
const scheduler = root.proc.scheduler;
const signals = root.proc.signals.sigs;

const T = std.os.linux.T;

const Error = File.Error;

const log = std.log.scoped(._pipe);

pub const vtable = File.FileOps{
    .close = pipeClose,
    .read = pipeRead,
    .write = pipeWrite,
    .readv = pipeReadv,
    .writev = pipeWritev,
    .ioctl = pipeIoctl,
    .ioctlInfo = pipeIoctlInfo,
    .seek = null,
};

fn pipeClose(file: *File) void {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));

    switch (end.kind) {
        .read => {
            end.pipe.read_open = false;
            scheduler.wakeIO(end.pipe, .read);
        },
        .write => {
            end.pipe.write_open = false;
            scheduler.wakeIO(end.pipe, .write);
        },
    }

    const pipe = end.pipe;
    allocator().destroy(end);

    // wake waiters on the pipe, since closing an end may unblock them

    if (!pipe.write_open and !pipe.read_open) {
        allocator().destroy(pipe);
    }
}

// buffer can't point to the same memory as pipe.buffer, or else memcpy will break
fn pipeRead(file: *File, buffer: []u8) Error!usize {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));
    const pipe = end.pipe;

    if (!pipe.read_open) return Error.Closed;
    if (end.kind != .read) return Error.PermissionDenied;

    if (buffer.len == 0) return 0;

    while (pipe.count == 0) {
        if (!pipe.write_open) return 0; // nothing to read and no writers to wait for
        if (file.handle.flags.nonblocking) return Error.WouldBlock;

        // wait for data to be written to the pipe
        if (scheduler.getCurrentProcess()) |process| {
            if ((process.pending_signals & ~process.blocked_signals) != 0)
                return Error.RestartableInterrupted;
        }

        scheduler.waitIO(pipe, .write);
    }

    const bytes_to_read = @min(
        buffer.len,
        pipe.count,
        pipe.buffer.len - pipe.read_pos,
    );

    const slice = pipe.buffer[pipe.read_pos..][0..bytes_to_read];
    @memcpy(buffer[0..bytes_to_read], slice);

    pipe.read_pos = (pipe.read_pos + bytes_to_read) % pipe.buffer.len;
    pipe.count -= bytes_to_read;

    scheduler.wakeIO(pipe, .read);

    return bytes_to_read;
}

fn pipeWrite(file: *File, buffer: []const u8) Error!usize {
    return pipeWriteInternal(file, buffer, buffer.len <= Pipe.PIPE_BUF);
}

fn pipeWriteInternal(file: *File, buffer: []const u8, atomic: bool) Error!usize {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));
    const pipe = end.pipe;

    if (!pipe.write_open) return Error.Closed;
    if (end.kind != .write) return Error.PermissionDenied;

    if (buffer.len == 0) return 0;

    // Small writes need space for the entire request before copying any bytes.
    const needed = if (atomic) buffer.len else 1;
    while (true) {
        if (!pipe.read_open) {
            _ = scheduler.queueSignal(0, signals.SIGPIPE);
            return Error.BrokenPipe;
        }

        if (pipe.buffer.len - pipe.count >= needed) break;
        if (file.handle.flags.nonblocking) return Error.WouldBlock;

        if (scheduler.getCurrentProcess()) |process| {
            if ((process.pending_signals & ~process.blocked_signals) != 0)
                return Error.RestartableInterrupted;
        }

        scheduler.waitIO(pipe, .read);
    }

    const bytes_to_write = @min(buffer.len, pipe.buffer.len - pipe.count);
    const first = @min(bytes_to_write, pipe.buffer.len - pipe.write_pos);
    @memcpy(pipe.buffer[pipe.write_pos..][0..first], buffer[0..first]);
    const second = bytes_to_write - first;
    @memcpy(pipe.buffer[0..second], buffer[first..bytes_to_write]);

    pipe.write_pos = (pipe.write_pos + bytes_to_write) % pipe.buffer.len;
    pipe.count += bytes_to_write;

    scheduler.wakeIO(pipe, .write);

    return bytes_to_write;
}

fn pipeWritev(file: *File, iovecs: []const File.iovec) Error!usize {
    // Gather one chunk so small vectored writes are one atomic pipe operation.
    var buffer: [Pipe.PIPE_BUF]u8 = undefined;
    var copied: usize = 0;
    var total: usize = 0;
    for (iovecs) |vec| {
        // Only need to distinguish <= PIPE_BUF from larger requests.
        total += @min(vec.len, Pipe.PIPE_BUF + 1 - total);
        const n = @min(vec.len, buffer.len - copied);
        if (n == 0) continue;
        const src: [*]const u8 = @ptrFromInt(vec.base);
        @memcpy(buffer[copied..][0..n], src[0..n]);
        copied += n;
    }
    return pipeWriteInternal(file, buffer[0..copied], total <= Pipe.PIPE_BUF);
}

fn pipeReadv(file: *File, iovecs: []const File.iovec) Error!usize {
    // Read once, then scatter; don't block again after already consuming bytes.
    var buffer: [Pipe.PIPE_SIZE]u8 = undefined;
    var capacity: usize = 0;
    for (iovecs) |vec| capacity += @min(vec.len, buffer.len - capacity);
    const n = try pipeRead(file, buffer[0..capacity]);
    var copied: usize = 0;
    for (iovecs) |vec| {
        const count = @min(vec.len, n - copied);
        if (count == 0) continue;
        const dest: [*]u8 = @ptrFromInt(vec.base);
        @memcpy(dest[0..count], buffer[copied..][0..count]);
        copied += count;
    }
    return n;
}

fn pipeIoctl(file: *File, request: u32, arg: usize) Error!i64 {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));
    const pipe = end.pipe;

    switch (request) {
        T.FIONREAD => {
            const out: *align(1) i32 = @ptrFromInt(arg);
            if (pipe.count > std.math.maxInt(i32)) {
                log.err("pipe count can't fit in the i32 ioctl arg...", .{});
                return Error.Unexpected;
            }
            out.* = @intCast(pipe.count);
        },
        else => return Error.NotImplemented, // should not happen since ioctlInfo should be called first to check if the request is supported
    }

    return 0;
}

fn pipeIoctlInfo(_: *File, request: u32) ?File.IoctlInfo {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    return switch (request) {
        T.FIONREAD => File.IoctlInfo{
            .size = @sizeOf(i32),
            .access = .write,
        },
        else => null,
    };
}

pub fn getHandle(end: *const PipeEnd) FS.Handle {
    var metadata = std.mem.zeroes(FS.Metadata);
    metadata.kind = .pipe;
    metadata.perm = 0o600; // rw for owner only
    metadata.link_count = 1;
    metadata.block_size = end.pipe.buffer.len;

    return FS.Handle{
        .opened = true,
        .flags = .{
            .mode = .{
                .readable = end.kind == .read,
                .writeable = end.kind == .write,
            },
            .seekable = false,
        },
        .metadata = metadata,
    };
}
