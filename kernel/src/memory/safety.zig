const root = @import("root");
const std = @import("std");

pub const UserAccess = enum { read, write, execute };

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
