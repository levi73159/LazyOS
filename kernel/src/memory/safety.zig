const root = @import("root");
const std = @import("std");
const File = root.fs.File;
const errno = root.arch.syscall.errno;

pub const UserAccess = enum { read, write, execute };

// check these things:
// - is in user space
// - don't overflow
// - everypage is useraccess
// - access is equal to page access (write for sys_read)
// returns true for valid
// false for invalid
pub const MAX_IOVECS = 1024;
pub const MAX_PATH = 4096;

/// access is always readable but may not be writable or executable depending on the page table entry flags.
/// returns true if the range is valid and accessible, false otherwise.
///
/// .write means user is allowed to write to the range, .execute means user is allowed to execute code in the range but doesn't check if the range is writable.
pub fn validateUserRange(addr: usize, len: usize, access: UserAccess) bool {
    const USER_SPACE_END: usize = 0x0000_8000_0000_0000;
    if (len == 0) return true;

    if (addr == 0) return false;
    if (addr >= USER_SPACE_END) return false;
    if (len > USER_SPACE_END - addr) return false;

    const lastaddr = addr + len - 1;
    var page = std.mem.alignBackward(usize, addr, root.PAGE_SIZE);
    const lastPage = std.mem.alignBackward(usize, lastaddr, root.PAGE_SIZE);

    const current_process = root.proc.scheduler.getCurrentProcess().?;
    const vmem = &current_process.vmem;
    while (true) : (page += root.PAGE_SIZE) {
        const entry = vmem.get(page, true, access == .write) orelse return false; // no mapping exist return false
        if (entry.execute_disable and access == .execute) return false; // mapping is not executable

        if (page == lastPage) break;
    }

    return true;
}

// replaces generic copyUserPath
pub fn copyNTArray(comptime T: type, addr: usize, buffer: []T) error{ InvalidAddress, TooManyElements }![]const T {
    comptime {
        switch (@typeInfo(T)) {
            .int => {},
            else => @compileError("copyNTArray requires an integer type"),
        }
    }

    if (addr == 0) return error.InvalidAddress;

    var current = addr;
    for (buffer, 0..) |*dest, i| {
        if (!validateUserRange(current, @sizeOf(T), .read))
            return error.InvalidAddress;

        const source: *align(1) const T = @ptrFromInt(current);
        const elem = source.*;

        if (elem == 0) return buffer[0..i];
        dest.* = elem;

        current = std.math.add(usize, current, @sizeOf(T)) catch
            return error.InvalidAddress;
    }

    return error.TooManyElements;
}

pub fn copyUserIovecs(addr: usize, count: usize, access: UserAccess, buffer: []File.iovec) i64 {
    // Bounds the multiplication and kernel stack usage before accessing memory.
    if (count > MAX_IOVECS or count > buffer.len) return errno.EINVAL;
    if (count == 0) return 0;
    const size = count * @sizeOf(File.iovec);
    if (!validateUserRange(addr, size, .read)) return errno.EFAULT;

    const source: [*]const u8 = @ptrFromInt(addr);

    @memcpy(std.mem.sliceAsBytes(buffer[0..count]), source[0..size]);

    var total: usize = 0;
    for (buffer[0..count]) |vec| {
        if (vec.len > @as(usize, std.math.maxInt(isize)) - total) return errno.EINVAL;
        total += vec.len;
        if (!validateUserRange(vec.base, vec.len, access)) return errno.EFAULT;
    }
    return 0;
}
