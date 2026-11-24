const std = @import("std");
const safety = @import("root").safety;

const Self = @This();
pub const Error = error{InvalidUserStack};

/// Cursor into the current process's user stack; does not allocate pages.
rsp: usize,

/// Leave the interrupted program's 128-byte red zone untouched.
pub fn init(user_rsp: usize) Error!Self {
    const user_space_end: usize = 0x0000_8000_0000_0000;
    if (user_rsp <= 128 or user_rsp > user_space_end)
        return error.InvalidUserStack;
    return .{ .rsp = user_rsp - 128 };
}

pub fn initNoRedZone(user_rsp: usize) Error!Self {
    const user_space_end: usize = 0x0000_8000_0000_0000;
    if (user_rsp == 0 or user_rsp > user_space_end)
        return error.InvalidUserStack;
    return .{ .rsp = user_rsp };
}

/// Reserve writable bytes below RSP and align their starting address.
/// A failed reservation leaves the cursor unchanged.
pub fn reserve(self: *Self, len: usize, comptime alignment: usize) Error![]u8 {
    comptime std.debug.assert(alignment != 0 and std.math.isPowerOfTwo(alignment));
    if (len > self.rsp) return error.InvalidUserStack;
    const next_rsp = std.mem.alignBackward(usize, self.rsp - len, alignment);
    if (next_rsp == 0) return error.InvalidUserStack;
    // Include alignment padding in the validated range.
    if (!safety.validateUserRange(next_rsp, self.rsp - next_rsp, .write))
        return error.InvalidUserStack;

    self.rsp = next_rsp;
    const ptr: [*]u8 = @ptrFromInt(next_rsp);
    return ptr[0..len];
}

/// Push a value at its natural alignment and return its user address.
pub fn push(self: *Self, comptime T: type, value: T) Error!usize {
    return self.pushAligned(T, value, @alignOf(T));
}

/// Use an explicit alignment, e.g. 16 for a 512-byte FXSAVE image.
pub fn pushAligned(self: *Self, comptime T: type, value: T, comptime alignment: usize) Error!usize {
    comptime std.debug.assert(alignment >= @alignOf(T));
    const dest = try self.reserve(@sizeOf(T), alignment);
    @memcpy(dest, std.mem.asBytes(&value));
    return self.rsp;
}

pub fn pushBytes(self: *Self, bytes: []const u8) Error!usize {
    const dest = try self.reserve(bytes.len, 1);
    std.mem.copyForwards(u8, dest, bytes);
    return self.rsp;
}

pub fn pop(self: *Self, comptime T: type) Error!T {
    const size = @sizeOf(T);
    if (self.rsp + size < self.rsp) return error.InvalidUserStack;
    const ptr: *T = @ptrFromInt(self.rsp);
    self.rsp += size;
    return ptr.*;
}

pub fn popBytes(self: *Self, len: usize) Error![]u8 {
    if (self.rsp + len < self.rsp) return error.InvalidUserStack;
    const ptr: [*]u8 = @ptrFromInt(self.rsp);
    self.rsp += len;
    return ptr[0..len];
}

pub fn alignDown(self: *Self, comptime alignment: usize) Error!void {
    _ = try self.reserve(0, alignment);
}
