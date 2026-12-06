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
    .ioctl = pipeIoctl,
    .ioctlInfo = pipeIoctlInfo,
    .seek = null,
};

fn pipeClose(file: *File) void {
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));

    switch (end.kind) {
        .read => end.pipe.read_open = false,
        .write => end.pipe.write_open = false,
    }

    const pipe = end.pipe;
    allocator().destroy(end);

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

    if (pipe.count == 0) {
        if (!pipe.write_open) return 0; // nothing to read and no writers to wait for
        if (file.handle.flags.nonblocking) return Error.WouldBlock;

        // wait for data to be written to the pipe
        scheduler.waitIO(pipe, .write);
    }

    if (buffer.len == 0) return 0;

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
    const flags = io.disableInterrupts();
    defer io.restoreFlags(flags);

    const end: *PipeEnd = @ptrCast(@alignCast(file.private));
    const pipe = end.pipe;

    if (!pipe.write_open) return Error.Closed;
    if (end.kind != .write) return Error.PermissionDenied;

    if (pipe.count == pipe.buffer.len) {
        while (true) {
            if (!pipe.read_open) {
                _ = scheduler.queueSignal(0, signals.SIGPIPE);
                return Error.BrokenPipe;
            }

            if (file.handle.flags.nonblocking) return Error.WouldBlock;
            if (pipe.count < pipe.buffer.len) break; // check if space is available, since reading may have happened but no bytes were read
            scheduler.waitIO(pipe, .read);
        }
    }

    const bytes_to_write = @min(
        buffer.len,
        pipe.buffer.len - pipe.count,
        pipe.buffer.len - pipe.write_pos,
    );

    const slice = pipe.buffer[pipe.write_pos..][0..bytes_to_write];
    @memcpy(slice, buffer[0..bytes_to_write]);

    pipe.write_pos = (pipe.write_pos + bytes_to_write) % pipe.buffer.len;
    pipe.count += bytes_to_write;

    scheduler.wakeIO(pipe, .write);

    return bytes_to_write;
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
            .readable = end.kind == .read,
            .writable = end.kind == .write,
            .seekable = false,
        },
        .metadata = metadata,
    };
}
