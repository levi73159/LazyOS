const std = @import("std");
const builtin = @import("builtin");
const desc = @import("descriptors.zig");
const idt = desc.idt;
const gdt = desc.gdt;
const log = @import("std").log.scoped(.isr);
const console = @import("root").console;
const host = @import("std").log.scoped(.host);
const io = @import("io.zig");
const scheduler = @import("root").proc.scheduler;
const root = @import("root");

const InterruptFn = *const fn () callconv(.naked) noreturn;
pub const SIMD_STATE = [512]u8;

pub const SIMD_PTR = *align(16) SIMD_STATE;
pub const Handler = *const fn (
    frame: *InterruptFrame,
    simd_state: *align(16) SIMD_STATE,
) void;

const InterruptFrame = @import("registers.zig").InterruptFrame;

pub const Exception = enum(u8) {
    division_by_zero = 0,
    debug = 1,
    non_maskable_interrupt = 2,
    breakpoint = 3,
    overflow = 4,
    bound_range_exceeded = 5,
    invalid_opcode = 6,
    device_not_available = 7,
    double_fault = 8,
    coprocessor_segment_overrun = 9,
    invalid_tss = 10,
    segment_not_present = 11,
    stack_segment_fault = 12,
    general_protection_fault = 13,
    page_fault = 14,
    reserved = 15,
    x87_floating_point = 16,
    alignment_check = 17,
    machine_check = 18,
    simd_floating_point = 19,
    virtualization = 20,
    control_protection = 21,
    // Reserved 22-27
    hypervisor_injection = 28,
    vmm_comm = 29,
    security_exception = 30,
    reserved2 = 31,

    pub inline fn is(number: u8) bool {
        if (number < 32) {
            return true;
        } else {
            return false;
        }
    }

    pub inline fn hasErrorCode(self: Exception) bool {
        return switch (self) {
            .double_fault,
            .invalid_tss,
            .segment_not_present,
            .stack_segment_fault,
            .general_protection_fault,
            .page_fault,
            .alignment_check,
            .control_protection,
            .vmm_comm,
            .security_exception,
            .reserved2,
            => true,
            else => false,
        };
    }

    pub inline fn hasErrorNumber(num: u8) bool {
        if (!is(num)) return false;
        return hasErrorCode(@fromBackingInt(@intCast(num)));
    }
};

var handlers: [256]?Handler = @splat(null);

pub fn init() void {
    log.debug("Initializing ISRs", .{});
    log.debug("Enabling all interrupts", .{});
    inline for (0..256) |i| {
        if (getVector(i)) |handler| {
            idt.setGate(i, @intFromPtr(handler), .kernel_code, .{});
            idt.enableGate(i);
        } else {
            // log.debug("Excluding interrupt {d}", .{i});
            idt.disableGate(i);
        }
    }

    idt.disableGate(0x80);
}

export fn interruptHandler(frame: *InterruptFrame, simd_state: *align(16) SIMD_STATE) callconv(.c) void {
    if (handlers[frame.interrupt_number]) |handler| {
        handler(frame, simd_state);
    } else if (frame.interrupt_number >= 32) {
        host.warn("Unhandled interrupt {d}", .{frame.interrupt_number});
    } else {
        handleError(frame);
    }

    if ((frame.cs & 3) == 3) {
        root.proc.signals.handleInterruptReturn(frame, simd_state);
    }
}

fn handleError(frame: *InterruptFrame) void {
    log.debug("Unhandled error", .{});
    const exception: Exception = @fromBackingInt(@intCast(frame.interrupt_number));
    if (frame.cs == @backingInt(gdt.Segment.user_code)) {
        if (console.serial) |writer| {
            // always run this so we can see what happened in the host log (even if the user process handles it)
            writer.print("\x1b[97;41m", .{}) catch {};
            writer.print("!!! UNHANDLED USER EXCEPTION !!!\n", .{}) catch {};
            writer.print("Unhandled exception {d} {s}\n", .{ frame.interrupt_number, @tagName(exception) }) catch {};
            writer.print("{f}\n", .{frame}) catch {};

            const fsbase = root.arch.msr.read(root.arch.msr.MSR_FSBASE);
            writer.print("fsbase={x}\n", .{fsbase}) catch {};

            const tls_ptr_addr = fsbase - 0x40010;
            writer.print("tls ptr addr={x}\n", .{tls_ptr_addr}) catch {};

            const vmem = scheduler.getVmem();

            if (vmem.getPhys(tls_ptr_addr, true)) |phys| {
                writer.print("mapped phys={x}\n", .{phys}) catch {};

                const ptr: *const u64 = @ptrFromInt(root.arch.bootinfo.toVirtualHHDM(phys + (tls_ptr_addr & 0xfff)));

                writer.print("value={x}\n", .{ptr.*}) catch {};
            }

            writer.print("\x1b[0m", .{}) catch {};
        }

        const sigs = root.proc.signals.sigs;
        const sig: u8 = switch (exception) {
            .division_by_zero, .x87_floating_point, .simd_floating_point => sigs.SIGFPE,
            .invalid_opcode => sigs.SIGILL,
            .debug, .breakpoint => sigs.SIGTRAP,
            .alignment_check => sigs.SIGBUS,
            else => sigs.SIGSEGV,
        };

        const process = scheduler.getCurrentProcess().?;
        const index: u6 = @intCast(sig - 1);
        const bit = @as(u64, 1) << index;

        const blocked = (process.blocked_signals & bit) != 0;
        const ignored = process.signal_actions[index].handler == 1;

        if (blocked or ignored) {
            scheduler.taskExit(.{ .signal = sig });
        }

        if (!scheduler.queueSignal(scheduler.currentTask(), sig)) {
            scheduler.taskExit(.{ .signal = sig });
        }

        return; // Common interrupt return delivers the signal.
    }

    // hard crash if error happens in kernel
    console.printB("\x1b[97;41m", .{});
    console.printB("!!! UNHANDLED EXCEPTION !!!\n", .{});
    console.printB("Unhandled exception {d} {s}\n", .{ frame.interrupt_number, @tagName(exception) });

    console.printB("{f}\n", .{frame});
    if (exception == .general_protection_fault and frame.rip == @intFromPtr(&interruptReturn)) {
        // The fault frame describes kernel IRET, not its rejected destination.
        const pending: *const [5]u64 = @ptrFromInt(frame.rsp);
        console.printB("Rejected IRET: rip={x} cs={x} rflags={x} rsp={x} ss={x}\n", .{
            pending[0], pending[1], pending[2], pending[3], pending[4],
        });
    }
    const address = asm volatile ("mov %%cr2, %[addr]\n"
        : [addr] "=r" (-> u64),
    );
    console.printB("CR2: 0x{x}\n", .{address});

    @panic("Unhandled exception");
}

pub fn register(interrupt: u8, handler: Handler) void {
    handlers[interrupt] = handler;
}

pub fn unregister(interrupt: u8) void {
    handlers[interrupt] = null;
}

pub fn getVector(comptime number: u8) ?InterruptFn {
    return switch (number) {
        15, 22...27, 31 => null,
        else => struct {
            fn handler() callconv(.naked) noreturn {
                asm volatile ("cli");
                if (Exception.hasErrorNumber(number)) {
                    asm volatile (
                        \\push %[num]
                        \\jmp interruptCommon
                        :
                        : [num] "i" (@as(usize, number)),
                    );
                } else {
                    asm volatile (
                        \\push $0
                        \\push %[num]
                        \\jmp interruptCommon
                        :
                        : [num] "i" (@as(usize, number)),
                    );
                }
            }
        }.handler,
    };
}

extern fn interruptCommon() callconv(.naked) noreturn; // define in arch.s
extern fn interruptReturn() callconv(.naked) noreturn;
