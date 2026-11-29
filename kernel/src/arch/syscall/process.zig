const std = @import("std");
const root = @import("root");
const sys = @import("../syscall.zig");
const SyscallFrame = @import("../syscall.zig").SyscallFrame;
const errno = @import("errno.zig");
const proc = root.proc;
const scheduler = root.proc.scheduler;

const SIMD_PTR = root.arch.isr.SIMD_PTR;

// basic eager copy of fork, will be upgraded in the far far future to a copy on write implementation
pub fn fork(frame: *SyscallFrame, simd: SIMD_PTR) i64 {
    const current = scheduler.getCurrentTask();

    const child = scheduler.copyProcess(current, frame, simd) catch |err|
        return convertErrorToErrno(err);
    return @intCast(child);
}

pub fn convertErrorToErrno(err: anyerror) i64 {
    return switch (err) {
        error.OutOfMemory => errno.ENOMEM,
        error.InvalidArgument, error.InvalidWorkingDirectory, error.InvalidPath => errno.EINVAL,
        error.FileNotFound => errno.ENOENT,
        error.PermissionDenied => errno.EACCES,
        error.NotDirectory => errno.ENOTDIR,
        error.BadFileHandle, error.InvalidFileDescriptor => errno.EBADF,
        error.NotImplemented, error.UnsupportedHugePage, error.UnsupportedSupervisorMapping => errno.ENOSYS,
        else => errno.EIO,
    };
}
