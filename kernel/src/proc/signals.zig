const std = @import("std");
const root = @import("root");
const Process = @import("Process.zig");
const scheduler = @import("scheduler.zig");
const saftey = root.safety;
const sys = root.arch.syscall;

const registers = @import("../arch/registers.zig");
pub const StackHelper = @import("StackHelper.zig");

pub const sigs = @import("signals/sigs.zig");

pub const SignalAction = extern struct {
    handler: u64 = 0, // 0 = SIG_DFL, 1 = SIG_IGN, otherwise user address
    flags: u64 = 0,
    restorer: u64 = 0,
    mask: u64 = 0,
};

const SavedSignalState = extern struct {
    mask: u64,
    simd_state: [512]u8 align(16),
    regs: registers.Frame,
};

pub const SignalStack = extern struct {
    sp: u64 = 0,
    flags: u32 = std.os.linux.SS.DISABLE,
    size: u64 = 0,
};

pub const SigContext = extern struct {
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,

    rdi: u64,
    rsi: u64,
    rbp: u64,
    rbx: u64,
    rdx: u64,
    rax: u64,
    rcx: u64,
    rsp: u64,
    rip: u64,
    rflags: u64,

    cs: u16,
    gs: u16,
    fs: u16,
    ss: u16,

    err: u64,
    trapno: u64,
    oldmask: u64,
    cr2: u64,

    fpstate: u64, // User address of saved FPU/SIMD state.
    reserved: [8]u64,
};

pub const UContext = extern struct {
    flags: u64, // Offset 0
    link: u64, // Offset 8; usually zero.
    stack: SignalStack, // Offset 16; 24-byte stack_t.
    mcontext: SigContext, // Offset 40; 256 bytes.
    sigmask: u64, // Offset 296; kernel's 64-signal mask.
};

/// NOTE: should never be called inside interrupt since it contains taskKill
/// NOTE: this is called from the syscall handler, so it safe to assume that we can get the syscall num and restart syscall if restartable, if called somewhere else we need to update this code or make sure to not call this function from anywhere else
pub fn checkPendingSignals(frame: *registers.SyscallFrame, simd: root.arch.isr.SIMD_PTR, num: u64, restartable: bool) void {
    // Saved by syscallEntry before Zig could modify SIMD registers.
    // Copy simd.* into the user signal frame once custom delivery is implemented.
    const current_process = scheduler.getCurrentProcess() orelse return;
    const ready = current_process.pending_signals & ~current_process.blocked_signals;

    if (ready == 0) return;

    const index: u6 = @intCast(@ctz(ready));
    const sig = @as(u8, index) + 1;
    const bit = @as(u64, 1) << index;

    const action = current_process.signal_actions[index];
    if (action.handler > 1) {
        current_process.pending_signals &= ~bit; // handle it now
        var f: registers.Frame = frame.toFrame();
        if (restartable and (action.flags & std.os.linux.SA.RESTART) != 0) {
            // Save a retry context before redirecting execution to the handler.
            // The argument registers still contain the original read arguments.
            f.rax = num;
            f.rip -= 2; // The x86-64 SYSCALL instruction is two bytes.
        }
        handleUserSignal(sig, &f, simd) catch {
            std.log.err("checkPendingSignals: failed to handle signal {d}", .{sig});
            scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
        };
        frame.setFrame(&f);
        return;
    }

    current_process.pending_signals &= ~bit;
    if (action.handler == 0) {
        defaultHandle(sig, null);
    }
}

pub fn handleInterruptReturn(
    frame: *@import("../arch/registers.zig").InterruptFrame,
    simd: @import("root").arch.isr.SIMD_PTR,
) void {
    while ((frame.cs & 3) == 3) {
        const process = scheduler.getCurrentProcess() orelse return;
        const ready = process.pending_signals & ~process.blocked_signals;
        if (ready == 0) return;

        const index: u6 = @intCast(@ctz(ready));
        const sig: u8 = @as(u8, index) + 1;
        const bit = @as(u64, 1) << index;
        const action = process.signal_actions[index];

        if (action.handler == 1) {
            process.pending_signals &= ~bit; // handl
            continue;
        }

        if (action.handler > 1) {
            process.pending_signals &= ~bit; // handle it now
            var f: registers.Frame = frame.toFrame();
            handleUserSignal(sig, &f, simd) catch {
                std.log.err("checkPendingSignals: failed to handle signal {d}", .{sig});
                scheduler.markExited(scheduler.getCurrentTask(), .{ .signal = sigs.SIGSEGV });
                scheduler.schedule(frame, simd);
                return;
            };
            frame.setFrame(&f);
        } else {
            // default behavior
            process.pending_signals &= ~bit;
            defaultHandle(sig, .{ .frame = frame, .simd = simd });
        }
    }
}

fn defaultHandle(sig: u8, notaskexit: ?struct { frame: *root.arch.registers.InterruptFrame, simd: root.arch.isr.SIMD_PTR }) void {
    switch (sig) {
        sigs.SIGHUP,
        sigs.SIGINT,
        sigs.SIGQUIT,
        sigs.SIGILL,
        sigs.SIGTRAP,
        sigs.SIGABRT,
        sigs.SIGBUS,
        sigs.SIGFPE,
        sigs.SIGKILL,
        sigs.SIGSEGV,
        sigs.SIGPIPE,
        sigs.SIGALRM,
        sigs.SIGTERM,
        => {
            if (notaskexit) |n| {
                scheduler.markExited(scheduler.getCurrentTask(), .{ .signal = sig });
                scheduler.schedule(n.frame, n.simd);
            } else {
                scheduler.taskExit(.{ .signal = sig });
            }
        },
        else => {
            // TODO: implement other default
        },
    }
}

fn handleUserSignal(sig: u8, frame: *registers.Frame, simd: root.arch.isr.SIMD_PTR) !void {
    // save signal context to user stack
    // build a call frame to trampoline to our signal exit handler or the user provided restorer
    // set the user rip to the signal handler

    // - Preserve the 128-byte red zone.
    // - Validate the whole destination range as writable.
    // - Align handler-entry RSP so RSP % 16 == 8.
    // - Align the FXSAVE area to 16 bytes.
    const process = scheduler.getCurrentProcess() orelse return;

    const index: u6 = @intCast(sig - 1);
    const action = &process.signal_actions[index];
    const old_mask = process.blocked_signals;

    const ss = process.sigstack;
    const enabled = (ss.flags & std.os.linux.SS.DISABLE) == 0;
    const already_on_stack = enabled and frame.rsp >= ss.sp and frame.rsp < ss.sp + ss.size;
    const use_alt = enabled and !already_on_stack and (action.flags & std.os.linux.SA.ONSTACK) != 0;

    const rsp = if (use_alt) ss.sp + ss.size else frame.rsp;

    var stack = try StackHelper.init(rsp);
    if ((action.flags & std.os.linux.SA.NODEFER) == 0)
        process.blocked_signals |= @as(u64, 1) << index;

    // SIGKILL and SIGSTOP must remain unblocked.
    process.blocked_signals &= ~((@as(u64, 1) << 8) |
        (@as(u64, 1) << 18));

    if (action.flags & std.os.linux.SA.RESTORER == 0) {
        std.log.err("SIG{d} has no restorer, cannot deliver", .{sig});
        return error.NotImplemented;
    }

    const SigInfo = std.os.linux.siginfo_t;
    const simd_addr = try stack.pushAligned([512]u8, simd.*, 16);

    // Build handler-visible context before changing frame's registers.
    // Keep the existing saved-state pointer until sigexit consumes UContext.
    var context: UContext = undefined;
    @memset(std.mem.asBytes(&context), 0);
    context.flags = 0x2 | 0x4; // UC_SIGCONTEXT_SS | UC_STRICT_RESTORE_SS.
    context.stack.sp = ss.sp;
    context.stack.size = ss.size;
    context.stack.flags = if (already_on_stack) std.os.linux.SS.ONSTACK else ss.flags;
    context.sigmask = old_mask;
    inline for (@typeInfo(registers.Frame).@"struct".field_names) |field| {
        @field(context.mcontext, field) = @field(frame.*, field);
    }
    context.mcontext.cs = @backingInt(root.arch.gdt.Segment.user_code);
    context.mcontext.ss = @backingInt(root.arch.gdt.Segment.user_data);
    context.mcontext.oldmask = old_mask;
    context.mcontext.fpstate = simd_addr;
    const context_addr = try stack.push(UContext, context);

    var info: SigInfo = undefined;
    @memset(std.mem.asBytes(&info), 0);
    info.signo = @fromBackingInt(@intCast(sig));
    // Current pending signals are generated by the kernel (e.g. the TTY).
    info.code = 128; // SI_KERNEL; sender/fault metadata is not tracked yet.
    const info_addr = try stack.push(SigInfo, info);

    try stack.alignDown(16);
    _ = try stack.push(u64, 0);
    _ = try stack.push(u64, context_addr);
    _ = try stack.push(u64, action.restorer); // RSP+0 restorer

    frame.rsp = stack.rsp;
    frame.rip = action.handler;
    frame.rdi = sig;
    if ((action.flags & std.os.linux.SA.SIGINFO) != 0) {
        frame.rsi = info_addr;
        frame.rdx = context_addr;
    }

    // Save the previous mask in your signal frame BEFORE this.
    process.blocked_signals |= action.mask;

    if ((action.flags & std.os.linux.SA.RESETHAND) != 0) {
        action.handler = 0;
    }
}

pub fn sigexit(frame: *registers.SyscallFrame, simd: root.arch.isr.SIMD_PTR) void {
    if (!saftey.validateUserRange(frame.user_rsp, @sizeOf(u64), .read))
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    var stack = StackHelper.initNoRedZone(frame.user_rsp) catch {
        std.log.err("sigexit: invalid RSP {x}", .{frame.user_rsp});
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    };

    const context_addr = stack.pop(u64) catch {
        std.log.err("failed to pop", .{});
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    };

    if (!saftey.validateUserRange(context_addr, @sizeOf(UContext), .read)) {
        @branchHint(.unlikely);
        std.log.err("sig saved frame addr corrupted..., 0x{x}", .{context_addr});
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    }

    // Snapshot untrusted memory before validating and committing the restore.
    var saved: UContext = undefined;
    const context_ptr: [*]const u8 = @ptrFromInt(context_addr);
    @memcpy(std.mem.asBytes(&saved), context_ptr[0..@sizeOf(UContext)]);
    var restored_simd: [512]u8 align(16) = undefined;
    if (!validMContext(&saved.mcontext, &restored_simd)) {
        @branchHint(.unlikely);
        std.log.err("sigexit: invalid mcontext {x}, courropted", .{context_addr});
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    }

    const process = scheduler.getCurrentProcess() orelse {
        std.log.err("sigexit: no current process", .{});
        scheduler.taskExit(.{ .signal = sigs.SIGSEGV });
    };

    var restored_regs: registers.Frame = .{};
    inline for (@typeInfo(registers.Frame).@"struct".field_names) |field| {
        @field(restored_regs, field) = @field(saved.mcontext, field);
    }
    // Restore user status bits, never IOPL/NT/VM; keep IF and bit 1 set.
    restored_regs.rflags = (restored_regs.rflags & 0x0005_0dd5) | 0x202;
    // Commit atomically, then abandon the ordinary syscall/SYSRET return path.
    root.io.cli();
    simd.* = restored_simd;
    process.blocked_signals = saved.sigmask & ~((@as(u64, 1) << 8) | (@as(u64, 1) << 18));
    registers.restoreSignalContext(&restored_regs, simd);
}

comptime {
    // The assembly return routine uses these fixed user selectors.
    std.debug.assert(@backingInt(root.arch.gdt.Segment.user_code) == 0x23);
    std.debug.assert(@backingInt(root.arch.gdt.Segment.user_data) == 0x1b);
}

fn validMContext(sc: *const SigContext, restored_simd: *[512]u8) bool {
    const USER_END: u64 = 0x0000_8000_0000_0000;

    if (sc.rip == 0 or sc.rip >= USER_END) return false;
    if (sc.rsp == 0 or sc.rsp >= USER_END) return false;

    if (sc.cs != @backingInt(root.arch.gdt.Segment.user_code))
        return false;

    if (sc.ss != @backingInt(root.arch.gdt.Segment.user_data))
        return false;

    if (sc.fpstate % 16 != 0 or !saftey.validateUserRange(sc.fpstate, 512, .read)) return false;
    const fpstate: [*]const u8 = @ptrFromInt(sc.fpstate);
    @memcpy(restored_simd, fpstate[0..512]);
    if (!root.arch.fpu.validMxcsr(restored_simd)) {
        std.log.err("sigexit: unsupported MXCSR bits in saved SIMD state", .{});
        return false;
    }

    return true;
}
