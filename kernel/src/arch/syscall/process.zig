const std = @import("std");
const root = @import("root");
const sys = @import("../syscall.zig");
const SyscallFrame = @import("../syscall.zig").SyscallFrame;
const errno = @import("errno.zig");
const proc = root.proc;
const scheduler = root.proc.scheduler;
const safety = root.safety;

const SIMD_PTR = root.arch.isr.SIMD_PTR;

const log = std.log.scoped(._sysproc);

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

// basic eager copy of fork, will be upgraded in the far far future to a copy on write implementation
pub fn fork(frame: *SyscallFrame, simd: SIMD_PTR) i64 {
    const current = scheduler.getCurrentTask();

    const child = scheduler.copyProcess(current, frame, simd) catch |err|
        return convertErrorToErrno(err);
    return @intCast(child);
}

pub fn wait4(frame: *SyscallFrame) i64 {
    const pid: i32 = @bitCast(@as(u32, @truncate(frame.rdi)));
    const status_addr = frame.rsi;
    const options = frame.rdx;
    const rusage_addr = frame.r10;

    const W = std.os.linux.W;
    const WNOHANG = W.NOHANG;

    if (pid == -1) {
        log.err("PID = -1, wait4 any child not impl yet", .{});
        return errno.EINVAL;
    }

    if (pid < -1) {
        log.err("PID < -1, min val for pid is only -1, found: {d}", .{pid});
        return errno.EINVAL;
    }

    if (rusage_addr != 0) {
        log.err("rusage_addr != 0, wait4 rusage not impl yet", .{});
        return errno.EINVAL;
    }

    if (status_addr != 0 and !safety.validateUserRange(status_addr, @sizeOf(i32), .write)) {
        log.err("status_addr {x} is not a valid user range", .{status_addr});
        return errno.EFAULT;
    }
    const status_ptr: ?*align(1) i32 = if (status_addr != 0) @ptrFromInt(status_addr) else null;

    const current_pid = scheduler.currentTask();

    var retry_count: u32 = 0;

    const flags = root.io.disableInterrupts();
    defer root.io.restoreFlags(flags);

    // retry loop
    const reason: scheduler.ExitReason = loop: while (true) : (retry_count += 1) {
        break :loop scheduler.reapChild(current_pid, @intCast(pid)) catch |err| switch (err) {
            error.NoChild => return errno.ECHILD,
            error.ChildStillRunning => {
                // wait or return 0 if WNOHANG is set
                if ((options & WNOHANG) != 0) {
                    return 0;
                } else {
                    _ = scheduler.waitForTaskToExit(@intCast(pid));
                    continue; // try reap again after waiting
                }
            },
        };
    } else {
        // we reached max retries, return unexpected error
        log.err("wait4: MAX RETRY COUNT REACHECD, unexpected error must have occured, returing EIO", .{});
        return errno.EIO;
    };

    if (status_ptr) |ptr| {
        ptr.* = switch (reason) {
            .exit => |code| @as(i32, @intCast(code)) << 8,
            .signal => |sig| @as(i32, @intCast(sig)) & 0x7f,
        };
    }

    return pid;
}
