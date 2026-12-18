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

// basic eager copy of fork, will be upgraded in the far far future to a copy on write implementation
pub fn fork(frame: *SyscallFrame, simd: SIMD_PTR) i64 {
    log.info("FORK YOU", .{});
    const current = scheduler.getCurrentTask();

    const child = scheduler.copyProcess(current, frame, simd) catch |err|
        return errno.convertErrorToErrno(err);
    return @intCast(child);
}

pub fn wait4(frame: *SyscallFrame) i64 {
    log.info("waiting...", .{});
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

pub fn execve(frame: *SyscallFrame, simd: SIMD_PTR) i64 {
    log.info("executing new process", .{});
    const path_addr = frame.rdi;
    const argv_addr = frame.rsi; // null terminated array of arg pointers
    const envp_addr = frame.rdx; // null terminated array of env pointers

    const MAX_ARGV = 256;
    const MAX_ENVP = 256;

    var path_buf: [safety.MAX_PATH]u8 = undefined;
    const path = safety.copyNTArray(u8, path_addr, &path_buf) catch |err| switch (err) {
        error.InvalidAddress => return errno.EFAULT,
        error.TooManyElements => return errno.ENAMETOOLONG,
    };

    if (path.len == 0) {
        log.err("execve: path is empty", .{});
        return errno.ENOENT;
    }

    // argv and envp are arrays of pointers to null-terminated strings, we need to still copy those strings and verify strings
    var argv_buf: [MAX_ARGV]usize = undefined;
    const argv = safety.copyNTArray(usize, argv_addr, &argv_buf) catch |err| switch (err) {
        error.InvalidAddress => return errno.EFAULT,
        error.TooManyElements => return errno.E2BIG,
    };

    var envp_buf: [MAX_ENVP]usize = undefined;
    const envp = safety.copyNTArray(usize, envp_addr, &envp_buf) catch |err| switch (err) {
        error.InvalidAddress => return errno.EFAULT,
        error.TooManyElements => return errno.E2BIG,
    };

    const process = scheduler.getCurrentProcess() orelse return errno.EAGAIN;

    const fs = root.fs.FileSystem.getGlobal();
    var file = fs.openFrom(&process.cwd.handle, path) catch |err| return errno.convertErrorToErrno(err);
    defer file.close();

    if (!file.handle.flags.executable) return errno.EACCES;

    const allocator = root.heap.allocator();

    // convert argv and envp to slices of strings so we can use them to pass into the new scheduler.execProcess
    // get owned by the new process stack so we can free them after execve returns
    var argv_strings = std.ArrayList([]const u8).initCapacity(allocator, argv.len) catch |err| return errno.convertErrorToErrno(err);
    defer {
        for (argv_strings.items) |s| allocator.free(s);
        argv_strings.deinit(allocator);
    }
    var envp_strings = std.ArrayList([]const u8).initCapacity(allocator, envp.len) catch |err| return errno.convertErrorToErrno(err);
    defer {
        for (envp_strings.items) |s| allocator.free(s);
        envp_strings.deinit(allocator);
    }

    var remaining: usize = 128 * 1024; // Combined argv/envp bytes, including NUL terminators.
    var str_buf: [safety.MAX_PATH]u8 = undefined;
    for (argv) |arg_ptr| {
        const arg = safety.copyNTArray(u8, arg_ptr, &str_buf) catch |err| switch (err) {
            error.InvalidAddress => return errno.EFAULT,
            error.TooManyElements => return errno.E2BIG,
        };

        if (arg.len + 1 > remaining) return errno.E2BIG;
        remaining -= arg.len + 1;
        const copied_arg = allocator.dupe(u8, arg) catch |err| return errno.convertErrorToErrno(err);
        argv_strings.appendAssumeCapacity(copied_arg);
    }

    for (envp) |env_ptr| {
        const env = safety.copyNTArray(u8, env_ptr, &str_buf) catch |err| switch (err) {
            error.InvalidAddress => return errno.EFAULT,
            error.TooManyElements => return errno.E2BIG,
        };

        if (env.len + 1 > remaining) return errno.E2BIG;
        remaining -= env.len + 1;
        const copied_env = allocator.dupe(u8, env) catch |err| return errno.convertErrorToErrno(err);
        envp_strings.appendAssumeCapacity(copied_env);
    }

    const new_frame, const new_simd = scheduler.syscallExec(&file, argv_strings.items, envp_strings.items) catch |err| return errno.convertErrorToErrno(err);

    frame.setFrame(&new_frame);
    simd.* = new_simd;
    return @bitCast(frame.rax);
}

pub fn setuid(frame: *SyscallFrame) i64 {
    const uid: u32 = @truncate(frame.rdi);
    if (uid == std.math.maxInt(u32)) return errno.EINVAL;

    const process = scheduler.getCurrentProcess() orelse return errno.EAGAIN;

    const creds = &process.creds;
    if (creds.euid == 0) {
        creds.euid = uid;
        creds.ruid = uid;
        creds.suid = uid;
    } else if (uid == creds.ruid or uid == creds.suid) {
        creds.euid = uid; // no disable interrupts since we only modify one field
    } else {
        return errno.EPERM;
    }

    return 0;
}

pub fn setgid(frame: *SyscallFrame) i64 {
    const gid: u32 = @truncate(frame.rdi);
    if (gid == std.math.maxInt(u32)) return errno.EINVAL;

    const process = scheduler.getCurrentProcess() orelse return errno.EAGAIN;

    const creds = &process.creds;
    if (creds.euid == 0) {
        const flags = root.io.disableInterrupts();
        defer root.io.restoreFlags(flags);

        creds.egid = gid;
        creds.rgid = gid;
        creds.sgid = gid;
    } else if (gid == creds.rgid or gid == creds.sgid) {
        creds.egid = gid;
    } else {
        return errno.EPERM;
    }

    return 0;
}

pub fn getgroups(frame: *SyscallFrame) i64 {
    const user_size: i32 = @bitCast(@as(u32, @truncate(frame.rdi)));
    if (user_size < 0) return errno.EINVAL;
    const groups_addr = frame.rsi;

    const process = scheduler.getCurrentProcess() orelse return errno.EAGAIN;

    if (user_size == 0)
        return process.creds.sup_groups_count;

    const count = process.creds.sup_groups_count;
    if (user_size < count) return errno.EINVAL;
    if (!safety.validateUserRange(groups_addr, count * @sizeOf(u32), .write)) return errno.EFAULT;

    const groups_ptr: [*]align(1) u32 = @ptrFromInt(groups_addr);

    @memcpy(groups_ptr[0..count], process.creds.getGroups());

    return count;
}

pub fn setgroups(frame: *SyscallFrame) i64 {
    const size = frame.rdi;
    const groups_addr = frame.rsi;

    const process = scheduler.getCurrentProcess() orelse return errno.EAGAIN;

    if (size > proc.Credentials.MAX_GROUPS) return errno.EINVAL;
    if (process.creds.euid != 0) return errno.EPERM;

    if (size == 0) {
        process.creds.sup_groups_count = 0;
        return 0;
    }

    if (!safety.validateUserRange(groups_addr, size * @sizeOf(u32), .read)) return errno.EFAULT;

    const groups_ptr: [*]align(1) u32 = @ptrFromInt(groups_addr);
    const groups_slice = groups_ptr[0..size];

    @memcpy(process.creds.sup_groups[0..size], groups_slice);
    process.creds.sup_groups_count = @truncate(size);

    return 0;
}
