const std = @import("std");
const msr = @import("msr.zig");
const gdt = @import("gdt.zig");
const root = @import("root");
const scheduler = root.proc.scheduler;
const console = root.console;
const File = root.fs.File;
pub const errno = @import("syscall/errno.zig");

const sysvfs = @import("syscall/vfs.zig");
const sysmem = @import("syscall/memory.zig");
const syssig = @import("syscall/signals.zig");
const sysproc = @import("syscall/process.zig");
pub const SyscallFrame = root.arch.registers.SyscallFrame;

const log = std.log.scoped(._syscall);

// Entry scratch only: syscallEntry copies this into SyscallFrame.user_rsp.
pub export var user_rsp: u64 = 0xdeadbeef1;
pub export var kernel_rsp: u64 = 0xdeadbeef2; // set by the kernel before calling user code

export fn syscallHandler(frame: *SyscallFrame, simd: root.arch.isr.SIMD_PTR) callconv(.c) void {
    const num = frame.rax;

    var restartable = false;
    const val = switch (num) {
        0 => sysvfs.read(frame, &restartable),
        1 => sysvfs.write(frame, &restartable),
        2 => sysvfs.open(frame),
        257 => sysvfs.openat(frame),
        3 => sysvfs.close(frame),
        4 => sysvfs.lstat(frame), // TODO: when we add symlink support we need this function to be a new function that will follow the finall symlink
        5 => sysvfs.fstat(frame),
        6 => sysvfs.lstat(frame),
        16 => sysvfs.ioctl(frame),
        19 => sysvfs.readv(frame, &restartable),
        20 => sysvfs.writev(frame, &restartable),
        79 => sysvfs.getcwd(frame),
        80 => sysvfs.chdir(frame),
        217 => sysvfs.getdents64(frame),
        72 => sysvfs.fcntl(frame),
        262 => sysvfs.newfstatat(frame),
        295 => sysvfs.preadv(frame),
        22 => sysvfs.pipe(frame),
        293 => sysvfs.pipe2(frame),
        296 => errno.ESPIPE, // pwritev, nothing is seekable yet, so we don't support this yet

        13 => syssig.rt_sigaction(frame),
        15 => {
            root.proc.signals.sigexit(frame, simd);
            return;
        },
        131 => syssig.signalstack(frame),
        14 => syssig.rt_sigprocmask(frame),

        9 => sysmem.mmap(frame),
        10 => sysmem.mprotect(frame),
        11 => sysmem.munmap(frame),
        12 => sysmem.brk(frame),

        231 => sys_exit_group(frame),
        60 => sys_exit(frame),
        158 => sys_arch_prctl(frame),
        39 => sys_getpid(frame),
        186 => sys_gettid(frame),
        218 => sys_gettid(frame), // set_tid_address (stub it with fake TID address of 1 since we don't have threads)
        200 => @as(i64, 0), // tkill — send signal to thread, stub ok
        310 => @as(i64, 0), // process_vm_readv — read another process memory, stub ok
        26 => @as(i64, 0), // msync — sync memory to file, stub ok
        else => errno.ENOSYS,

        57 => sysproc.fork(frame, simd),
        61 => sysproc.wait4(frame),
        59 => sysproc.execve(frame, simd),

        102 => scheduler.getCurrentProcess().?.creds.ruid,
        104 => scheduler.getCurrentProcess().?.creds.rgid,
        105 => sysproc.setuid(frame),
        106 => sysproc.setgid(frame),
        107 => scheduler.getCurrentProcess().?.creds.euid,
        108 => scheduler.getCurrentProcess().?.creds.egid,

        115 => sysproc.getgroups(frame),
        116 => sysproc.setgroups(frame),
    };
    log.debug("syscall {d} -> {d}, user_rip={x}", .{ num, val, frame.user_rip });
    frame.rax = @bitCast(val);

    root.proc.signals.checkPendingSignals(frame, simd, num, restartable);
}

fn sys_getpid(_: *SyscallFrame) i64 {
    return scheduler.currentTask();
}

fn sys_gettid(_: *SyscallFrame) i64 {
    return scheduler.currentTask();
}

fn sys_arch_prctl(frame: *SyscallFrame) i64 {
    const SET_FS = 0x1002;
    const code = frame.rdi;
    const addr = frame.rsi;
    log.debug("arch_prctl: {x} to {x}", .{ code, addr });

    switch (code) {
        SET_FS => {
            msr.write(msr.MSR_FSBASE, addr);
            scheduler.getCurrentTask().fs_base = addr;
        },
        else => {
            log.err("Unknown arch_prctl code {d}", .{code});
            return errno.EINVAL;
        },
    }
    return 0;
}

fn sys_exit(frame: *SyscallFrame) i64 {
    const code = frame.rdi;

    scheduler.taskExit(.{ .exit = @truncate(code) });
}

pub fn init() void {
    const boot = @import("root");
    kernel_rsp = @intFromPtr(&boot.kernel_stack) + boot.KERNEL_STACK_SIZE;

    const efer = msr.read(msr.MSR_EFER);
    msr.write(msr.MSR_EFER, efer | 1); // enable SCE

    // SYSRET derives CS = base + 16 and SS = base + 8.
    // Include RPL 3 explicitly: AMD can preserve these bits for SS.
    const user_selector_base: u64 = @backingInt(gdt.Segment.user_data) - 8;
    comptime {
        std.debug.assert(@backingInt(gdt.Segment.user_code) == @backingInt(gdt.Segment.user_data) + 8);
    }
    const star: u64 =
        (@as(u64, @backingInt(gdt.Selector.kernel_code)) << 32) |
        (user_selector_base << 48);
    msr.write(msr.MSR_STAR, star);

    // LSTAR: syscall entry point
    msr.write(msr.MSR_LSTAR, @intFromPtr(&syscallEntry));

    msr.write(msr.MSR_FMASK, 0x200 | 0x400);
}

fn sys_exit_group(frame: *SyscallFrame) i64 {
    scheduler.taskExit(.{ .exit = @truncate(frame.rdi) });
}

extern fn syscallEntry() callconv(.naked) noreturn;
