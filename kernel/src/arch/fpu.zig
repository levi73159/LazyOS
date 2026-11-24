// AI GENERATED FILE
const std = @import("std");

const fallback_mxcsr_mask: u32 = 0x0000_ffbf;
var mxcsr_mask: u32 = fallback_mxcsr_mask;

/// Call after enabling SSE. Only a CPU-generated image may supply this mask.
pub fn init() void {
    var state: [512]u8 align(16) = @splat(0);
    asm volatile ("fxsave64 (%[state])"
        :
        : [state] "r" (&state),
        : .{ .memory = true });
    mxcsr_mask = maskFromImage(&state);
}

fn maskFromImage(state: *const [512]u8) u32 {
    const mask = std.mem.readInt(u32, state[28..32], .little);
    return if (mask == 0) fallback_mxcsr_mask else mask;
}

/// Validate MXCSR in a kernel copy before passing the image to FXRSTOR64.
/// Deliberately ignore the mask at bytes 28..31 of this untrusted image.
pub fn validMxcsr(state: *const [512]u8) bool {
    const mxcsr = std.mem.readInt(u32, state[24..28], .little);
    return (mxcsr & ~mxcsr_mask) == 0;
}

test "CPU mask uses the documented fallback when zero" {
    var state: [512]u8 = @splat(0);
    try std.testing.expectEqual(fallback_mxcsr_mask, maskFromImage(&state));
    std.mem.writeInt(u32, state[28..32], 0xffff, .little);
    try std.testing.expectEqual(@as(u32, 0xffff), maskFromImage(&state));
}

test "invalid MXCSR cannot override the kernel mask" {
    const previous = mxcsr_mask;
    defer mxcsr_mask = previous;
    mxcsr_mask = fallback_mxcsr_mask;
    var state: [512]u8 = @splat(0);
    std.mem.writeInt(u32, state[24..28], 0x1f80, .little);
    try std.testing.expect(validMxcsr(&state));
    std.mem.writeInt(u32, state[28..32], 0xffff_ffff, .little);
    std.mem.writeInt(u32, state[24..28], 0x8000_1f80, .little);
    try std.testing.expect(!validMxcsr(&state));
    std.mem.writeInt(u32, state[24..28], 0x1fc0, .little); // DAZ absent in fallback mask.
    try std.testing.expect(!validMxcsr(&state));
}

test "capture the host CPU mask using FXSAVE64" {
    const previous = mxcsr_mask;
    defer mxcsr_mask = previous;
    init();
    var state: [512]u8 = @splat(0);
    std.mem.writeInt(u32, state[24..28], 0x1f80, .little);
    try std.testing.expect(validMxcsr(&state));
    std.mem.writeInt(u32, state[24..28], 0x8000_1f80, .little);
    try std.testing.expect(!validMxcsr(&state));
}
