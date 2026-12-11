const root = @import("root");
const std = @import("std");

const Frame = root.arch.syscall.SyscallFrame;
const errno = @import("errno.zig");
const scheduler = root.proc.scheduler;
const safety = root.safety;

const SA = std.os.linux.SA;

const SUPPORTED_FLAGS: u64 = SA.RESTORER | SA.RESETHAND | SA.ONSTACK | SA.SIGINFO | SA.NODEFER | SA.RESTART;

const signals = root.proc.signals;

const log = std.log.scoped(._syssig);

pub fn rt_sigaction(frame: *Frame) i64 {
    const sig = frame.rdi;
    const act_addr = frame.rsi;
    const old_act_addr = frame.rdx;
    const sig_set_size = frame.r10; // must be 8

    if (sig_set_size != 8) {
        log.err("EINVAL: sig_set_size(r10={d}) != 8", .{sig_set_size});
        return errno.EINVAL;
    }

    if (sig == 0 or sig > 64) {
        log.err("EINVAL: sig(rdi={d}) > 64 or == 0", .{sig});
        return errno.EINVAL;
    }

    // SIGKILL and SIGSTOP cannot have their actions changed.
    if (act_addr != 0 and (sig == 9 or sig == 19)) {
        log.err("EINVAL: sig(rdi={d}) == SIGKILL or SIGSTOP", .{sig});
        return errno.EINVAL;
    }

    const process = scheduler.getCurrentProcess().?;
    const index = sig - 1;

    if (act_addr != 0 and !safety.validateUserRange(act_addr, @sizeOf(signals.SignalAction), .read)) return errno.EFAULT;
    if (old_act_addr != 0 and !safety.validateUserRange(old_act_addr, @sizeOf(signals.SignalAction), .write)) return errno.EFAULT;

    const action_ptr: ?*align(1) const signals.SignalAction = if (act_addr != 0) @ptrFromInt(act_addr) else null;
    const old_action_ptr: ?*align(1) signals.SignalAction = if (old_act_addr != 0) @ptrFromInt(old_act_addr) else null;

    const old = process.signal_actions[index];

    if (action_ptr) |ptr| {
        var action = ptr.*;

        action.flags = @as(u32, @truncate(action.flags));

        if (action.flags & ~SUPPORTED_FLAGS != 0) {
            log.err("EINVAL: sigaction.flags(rsi+8={x}) != 0", .{action.flags});
            return errno.EINVAL; // TODO: add process handler support
        }

        if (action.flags & std.os.linux.SA.RESTORER != 0) {
            if (action.restorer == 0 or !safety.validateUserRange(action.restorer, 1, .execute)) {
                log.err("EINVAL: sigaction.restorer(rsi+16={x}) == 0 or not executable", .{action.restorer});
                return errno.EINVAL;
            }
        }

        action.mask &= ~((@as(u64, 1) << (9 - 1)) |
            (@as(u64, 1) << (19 - 1)));

        process.signal_actions[index] = action;
    }

    if (old_action_ptr) |ptr| {
        ptr.* = old;
    }

    return 0;
}

pub fn signalstack(frame: *Frame) i64 {
    const new_ss_addr = frame.rdi;
    const old_ss_addr = frame.rsi;

    const StackT = signals.SignalStack;

    const min_sig_stacksize = std.os.linux.MINSIGSTKSZ;

    if (new_ss_addr != 0 and !safety.validateUserRange(new_ss_addr, @sizeOf(StackT), .read)) return errno.EFAULT;
    if (old_ss_addr != 0 and !safety.validateUserRange(old_ss_addr, @sizeOf(StackT), .write)) return errno.EFAULT;

    const process = scheduler.getCurrentProcess().?;

    const ss_ptr: ?*align(1) const StackT = if (new_ss_addr != 0) @ptrFromInt(new_ss_addr) else null;
    const old_ss_ptr: ?*align(1) StackT = if (old_ss_addr != 0) @ptrFromInt(old_ss_addr) else null;

    var old_ss = process.sigstack;

    const rsp = frame.user_rsp;

    const on_alt_stack =
        (old_ss.flags & std.os.linux.SS.DISABLE) == 0 and
        rsp >= old_ss.sp and
        rsp - old_ss.sp < old_ss.size;

    if (on_alt_stack and new_ss_addr != 0) {
        log.err("signalstack EPERM: sig stack is in use", .{});
        return errno.EPERM;
    }

    if (ss_ptr) |ptr| {
        const new_ss = ptr.*;

        if (new_ss.flags & ~@as(u32, std.os.linux.SS.DISABLE) != 0) {
            log.err("EINVAL: sigstack.flags(rdi+8={x}) != 0", .{new_ss.flags});
            return errno.EINVAL;
        }

        if (new_ss.flags & std.os.linux.SS.DISABLE == 0) {
            if (new_ss.sp == 0 or new_ss.size == 0) {
                log.err("EINVAL: sigstack.sp(rdi={x}) == 0 or sigstack.size(rdi+16={d}) == 0", .{ new_ss.sp, new_ss.size });
                return errno.EINVAL;
            }

            if (!safety.validateUserRange(new_ss.sp, new_ss.size, .write)) {
                log.err("EINVAL: sigstack.sp(rdi={x}) + sigstack.size(rdi+16={d}) is not a valid user range", .{ new_ss.sp, new_ss.size });
                return errno.EINVAL;
            }

            if (new_ss.size < min_sig_stacksize) {
                log.err("ENOMEM: sigstack.size(rdi+16={d}) < MINSIGSTKSZ({d})", .{ new_ss.size, min_sig_stacksize });
                return errno.ENOMEM;
            }
        }

        process.sigstack = new_ss;
    }

    if (old_ss_ptr) |ptr| {
        if (on_alt_stack) {
            old_ss.flags = std.os.linux.SS.ONSTACK;
        }
        ptr.* = old_ss;
    }

    return 0;
}

pub fn rt_sigprocmask(frame: *Frame) i64 {
    const how = frame.rdi;
    const set_addr = frame.rsi;
    const old_set_addr = frame.rdx;
    const sig_set_size = frame.r10; // must be 8

    const SIG_BLOCK = 0;
    const SIG_UNBLOCK = 1;
    const SIG_SETMASK = 2;

    if (sig_set_size != 8) {
        log.err("EINVAL: sig_set_size(r10={d}) != 8", .{sig_set_size});
        return errno.EINVAL;
    }

    if (how > SIG_SETMASK and set_addr != 0) {
        log.err("EINVAL: how(rdi={d}) > SIG_SETMASK", .{how});
        return errno.EINVAL;
    }

    if (set_addr != 0 and !safety.validateUserRange(set_addr, 8, .read)) return errno.EFAULT;
    if (old_set_addr != 0 and !safety.validateUserRange(old_set_addr, 8, .write)) return errno.EFAULT;

    const process = scheduler.getCurrentProcess().?;

    const set_ptr: ?*align(1) const u64 = if (set_addr != 0) @ptrFromInt(set_addr) else null;
    const old_set_ptr: ?*align(1) u64 = if (old_set_addr != 0) @ptrFromInt(old_set_addr) else null;

    const old = process.blocked_signals;

    if (set_ptr) |ptr| {
        const set = ptr.*;

        switch (how) {
            SIG_BLOCK => process.blocked_signals |= set,
            SIG_UNBLOCK => process.blocked_signals &= ~set,
            SIG_SETMASK => process.blocked_signals = set,
            else => {
                log.err("EINVAL: how(rdi={d}) is invalid", .{how});
                return errno.EINVAL;
            },
        }

        process.blocked_signals &= ~((@as(u64, 1) << (signals.sigs.SIGKILL - 1)) |
            (@as(u64, 1) << (signals.sigs.SIGSTOP - 1))); // SIGKILL and SIGSTOP cannot be blocked
    }

    if (old_set_ptr) |ptr| {
        ptr.* = old;
    }

    return 0;
}
