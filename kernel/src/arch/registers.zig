const std = @import("std");

/// Common register snapshot, independent of an assembly entry-stack layout.
/// Segment selectors, interrupt details and SIMD state are stored separately.
pub const Frame = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rbp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
    rip: u64 = 0,
    rsp: u64 = 0,
    rflags: u64 = 0,
};

/// Final ring-3 return for sigexit. Only pass kernel copies of validated state.
/// RFLAGS must be sanitized and the SIMD image checked before calling.
pub extern fn restoreSignalContext(
    frame: *const Frame,
    simd: *align(16) const [512]u8,
) callconv(.c) noreturn;

/// Enter user mode from the kernel. The stack must be prepared.
pub extern fn enterUserMode(
    frame: *const Frame,
    simd: *align(16) const [512]u8,
) callconv(.c) noreturn;

// 64 bit register frame
pub const InterruptFrame = extern struct {
    ds: u64 = 0,
    rbp: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    r15: u64 = 0,
    r14: u64 = 0,
    r13: u64 = 0,
    r12: u64 = 0,
    r11: u64 = 0,
    r10: u64 = 0,
    r9: u64 = 0,
    r8: u64 = 0,
    rdx: u64 = 0,
    rcx: u64 = 0,
    rbx: u64 = 0,
    rax: u64 = 0,

    interrupt_number: u64 = 0,
    error_code: u64 = 0,

    // pushed by the processor
    rip: u64 = 0, // +8 bytes
    cs: u64 = 0, // +8 bytes
    rflags: u64 = 0, // +8 bytes
    rsp: u64 = 0, // +8 bytes
    ss: u64 = 0, // +8 bytes
    // = 40 bytes total

    pub fn toFrame(self: *const InterruptFrame) Frame {
        var result: Frame = .{};
        inline for (@typeInfo(Frame).@"struct".field_names) |field| {
            @field(result, field) = @field(self.*, field);
        }
        return result;
    }

    /// Copies common registers back without changing selectors or interrupt data.
    pub fn setFrame(self: *InterruptFrame, frame: *const Frame) void {
        inline for (@typeInfo(Frame).@"struct".field_names) |field| {
            @field(self.*, field) = @field(frame.*, field);
        }
    }

    pub fn format(
        self: InterruptFrame,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print("   rax={x}   rbx={x}   rcx={x}   rdx={x}   rsi={x}   rdi={x}\n", .{
            self.rax,
            self.rbx,
            self.rcx,
            self.rdx,
            self.rsi,
            self.rdi,
        });

        try writer.print("   r8={x}   r9={x}   r10={x}   r11={x}\n   r12={x}   r13={x}   r14={x}   r15={x}\n", .{
            self.r8,
            self.r9,
            self.r10,
            self.r11,
            self.r12,
            self.r13,
            self.r14,
            self.r15,
        });

        try writer.print("   rbp={x}   rsp={x}   rip={x}   rflags={x}\n", .{
            self.rbp,
            self.rsp,
            self.rip,
            self.rflags,
        });

        try writer.print("   cs={x}   ds={x}   ss={x}\n", .{
            self.cs,
            self.ds,
            self.ss,
        });

        try writer.print("   error={x}   interrupt={x}", .{ self.error_code, self.interrupt_number });
        try writer.print("   rsp % 16 = {x}", .{self.rsp & 0xf});
    }
};

pub const SyscallFrame = extern struct {
    rbp: u64,
    rsi: u64,
    rdi: u64,

    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    // r11 is the rflags
    r10: u64,
    r9: u64,
    r8: u64,

    rdx: u64,
    // rcx is the rip
    rbx: u64,
    rax: u64,

    /// AKA the return address (syscall puts this in the rcx register)
    user_rip: u64,
    /// syscall puts this in the r11 register for sysret
    user_rflags: u64,
    /// User stack pointer captured by syscallEntry for this invocation.
    user_rsp: u64,

    /// SYSCALL has already clobbered
    /// RCX/R11 with the return RIP/RFLAGS; their original user values are gone.
    pub fn toFrame(self: *const SyscallFrame) Frame {
        var result: Frame = .{};
        inline for (@typeInfo(Frame).@"struct".field_names) |field| {
            if (@hasField(SyscallFrame, field)) {
                @field(result, field) = @field(self.*, field);
            }
        }
        result.rip = self.user_rip;
        result.rflags = self.user_rflags;
        result.rsp = self.user_rsp;
        result.rcx = self.user_rip;
        result.r11 = self.user_rflags;
        return result;
    }

    /// Includes the saved user RSP used by the assembly return path.
    /// The SYSRET path cannot independently restore frame.rcx/frame.r11.
    pub fn setFrame(self: *SyscallFrame, frame: *const Frame) void {
        inline for (@typeInfo(Frame).@"struct".field_names) |field| {
            if (@hasField(SyscallFrame, field)) {
                @field(self.*, field) = @field(frame.*, field);
            }
        }
        self.user_rip = frame.rip;
        self.user_rflags = frame.rflags;
        self.user_rsp = frame.rsp;
    }
};

// These structs are consumed directly by arch.s. Keep their stack layouts fixed.
comptime {
    // restoreSignalContext in arch.s loads every common register by offset.
    std.debug.assert(@sizeOf(Frame) == 144);
    for (@typeInfo(Frame).@"struct".field_names, 0..) |field, index| {
        std.debug.assert(@offsetOf(Frame, field) == index * @sizeOf(u64));
    }
    std.debug.assert(@offsetOf(Frame, "rip") == 120);
    std.debug.assert(@offsetOf(Frame, "rsp") == 128);
    std.debug.assert(@offsetOf(Frame, "rflags") == 136);
    std.debug.assert(@sizeOf(InterruptFrame) == 184);
    std.debug.assert(@offsetOf(InterruptFrame, "rbp") == 8);
    std.debug.assert(@offsetOf(InterruptFrame, "rax") == 120);
    std.debug.assert(@offsetOf(InterruptFrame, "rip") == 144);
    std.debug.assert(@sizeOf(SyscallFrame) == 128);
    std.debug.assert(@offsetOf(SyscallFrame, "rax") == 96);
    std.debug.assert(@offsetOf(SyscallFrame, "user_rip") == 104);
    std.debug.assert(@offsetOf(SyscallFrame, "user_rsp") == 120);
}
