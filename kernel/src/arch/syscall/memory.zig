const std = @import("std");
const mem = std.mem;

const root = @import("root");
const pmem = root.pmem;
const SyscallFrame = root.arch.syscall.SyscallFrame;
const VirtualSpace = root.arch.VirtualSpace;
const proc = root.proc;

const errno = @import("errno.zig");

const log = std.log.scoped(._sysmem);

// Allocate and zero all data frames before replacing any existing mapping.
// Reservations have ownership records too, but no physical allocation.
fn mapAnonymous(process: *proc.Process, addr: usize, size: usize, flags: VirtualSpace.PageFlags, kind: enum { mmap, brk }, replace: bool) !void {
    const allocator = root.heap.allocator();
    const pages = size / root.PAGE_SIZE;
    try process.owned_pages.ensureUnusedCapacity(allocator, pages);
    const frames = try allocator.alloc(?u64, pages);
    defer allocator.free(frames);
    @memset(frames, null);
    var committed = false;
    defer if (!committed) {
        for (frames) |frame| {
            if (frame) |phys| pmem.user().freePage(phys);
        }
    };

    if (flags.present) {
        for (frames) |*frame| {
            const phys = try pmem.user().allocPage();
            frame.* = phys;
            const ptr: [*]u8 = @ptrFromInt(root.arch.bootinfo.toVirtualHHDM(phys));
            @memset(ptr[0..root.PAGE_SIZE], 0);
        }
    }
    for (frames, 0..) |frame, i| {
        const virt = addr + i * root.PAGE_SIZE;
        if (replace) {
            if (process.ownedPageIndex(virt)) |index| process.freeAnonymousPage(index);
        }
        if (frame) |phys| process.vmem.mapPage(virt, phys, flags);
        process.owned_pages.appendAssumeCapacity(.{
            .virt = virt,
            .phys = frame,
            .kind = if (kind == .mmap) .mmap else .brk,
            .permissions = flags,
        });
    }
    committed = true;
}

fn mapFile(process: *proc.Process, addr: usize, size: usize, flags: VirtualSpace.PageFlags, file: *root.fs.File, offset: usize, replace: bool) !void {
    _ = std.math.add(usize, offset, size - 1) catch return error.InvalidOffset;
    const allocator = root.heap.allocator();
    const pages = size / root.PAGE_SIZE;
    try process.owned_pages.ensureUnusedCapacity(allocator, pages);

    const frames = try allocator.alloc(?u64, pages);
    defer allocator.free(frames);

    @memset(frames, null);
    var commited = false;
    defer if (!commited) {
        for (frames) |frame| {
            if (frame) |phys| pmem.user().freePage(phys);
        }
    };

    const file_size = file.handle.size;
    for (frames, 0..) |*frame, i| {
        const file_offset = std.math.add(u64, offset, i * root.PAGE_SIZE) catch return error.InvalidOffset;
        // Whole pages beyond EOF stay unmapped, but retain ownership metadata.
        if (file_offset >= file_size) continue;

        const phys = try pmem.user().allocPage();
        frame.* = phys;

        const ptr: [*]u8 = @ptrFromInt(root.arch.bootinfo.toVirtualHHDM(phys));
        @memset(ptr[0..root.PAGE_SIZE], 0);

        const read_size = @min(root.PAGE_SIZE, file_size - file_offset);
        const readed = try file.readAllAt(ptr[0..read_size], file_offset);
        if (readed.len != read_size) return error.UnexpectedEOF;
    }

    for (frames, 0..) |frame, i| {
        const virt = addr + i * root.PAGE_SIZE;
        if (replace) {
            if (process.ownedPageIndex(virt)) |index| process.freeAnonymousPage(index);
        }
        if (frame) |phys| process.vmem.mapPage(virt, phys, flags);
        process.owned_pages.appendAssumeCapacity(.{
            .virt = virt,
            .phys = frame,
            .kind = .mmap,
            .file_eof = frame == null,
            .permissions = flags,
        });
    }
    commited = true;
}

fn mappingFits(process: *proc.Process, addr: usize, size: usize, replace: bool) bool {
    var offset: usize = 0;
    while (offset < size) : (offset += root.PAGE_SIZE) {
        const virt = addr + offset;
        if (process.ownedPageIndex(virt)) |index| {
            if (!replace or process.owned_pages.items[index].kind != .mmap) return false;
        } else if (process.vmem.get(virt, false, false) != null or
            process.vmem.getGuardPage(virt) != null or process.vmem.findRegion(virt) != null)
        {
            return false;
        }
    }
    return true;
}

fn findFreeMapping(process: *proc.Process, size: usize) ?usize {
    var top = std.mem.alignBackward(usize, @min(process.mmap_current, proc.Process.USER_SPACE_END), root.PAGE_SIZE);
    while (top > root.PAGE_SIZE and size <= top - root.PAGE_SIZE) {
        const addr = top - size;
        var page = addr;
        while (page < top) : (page += root.PAGE_SIZE) {
            if (!mappingFits(process, page, root.PAGE_SIZE, false)) {
                // Move below this occupied page, skipping candidates that overlap it.
                top = page;
                break;
            }
        } else return addr;
    }
    return null;
}

pub fn brk(frame: *SyscallFrame) i64 {
    const process = proc.scheduler.getCurrentProcess() orelse return errno.EAGAIN;
    if (frame.rdi == 0) return @intCast(process.brk_current);
    if (frame.rdi > std.math.maxInt(usize) - (root.PAGE_SIZE - 1)) return errno.ENOMEM;
    const addr = std.mem.alignForward(usize, frame.rdi, root.PAGE_SIZE);
    if (addr < process.brk_base or addr >= 0x0000_8000_0000_0000) return errno.ENOMEM;
    const old_break = process.brk_current;
    if (addr == old_break) return @intCast(addr);

    if (addr > old_break) {
        var virt = old_break;
        while (virt < addr) : (virt += root.PAGE_SIZE) {
            if (process.ownedPageIndex(virt) != null or
                process.vmem.get(virt, false, false) != null or
                process.vmem.getGuardPage(virt) != null) return errno.ENOMEM;
        }
        mapAnonymous(process, old_break, addr - old_break, .user_rw, .brk, false) catch return errno.ENOMEM;
    } else {
        // Check every page before freeing any; never free a frame owned by
        // the ELF loader or an mmap request through this heap-shrink path.
        var virt = addr;
        while (virt < old_break) : (virt += root.PAGE_SIZE) {
            const index = process.ownedPageIndex(virt) orelse return errno.EINVAL;
            if (process.owned_pages.items[index].kind != .brk) return errno.EINVAL;
        }
        virt = addr;
        while (virt < old_break) : (virt += root.PAGE_SIZE) {
            process.freeAnonymousPage(process.ownedPageIndex(virt).?);
        }
    }
    process.brk_current = addr;
    return @intCast(addr);
}

const PROT_READ = 0x1;
const PROT_WRITE = 0x2;
const PROT_EXEC = 0x4;

pub fn mmap(frame: *SyscallFrame) i64 {
    const addr = frame.rdi;
    const len = frame.rsi;
    const prot = frame.rdx;
    const flags = frame.r10;
    const fd: i32 = @bitCast(@as(u32, @truncate(frame.r8)));
    const offset = frame.r9;

    const MAP_ANONYMOUS = 0x20;
    const MAP_SHARED = 0x01;
    const MAP_PRIVATE = 0x02;
    const MAP_FIXED = 0x10;

    log.debug("Calling mmap with addr, len, prot, flags, fd, offset: {}, {}, {}, {}, {}, {}", .{ addr, len, prot, flags, fd, offset });

    if (flags & MAP_SHARED != 0) {
        log.err("EINVAL: MAP_SHARED is not supported", .{});
        return errno.EINVAL;
    }

    if (flags & MAP_PRIVATE == 0) {
        log.err("EINVAL: MAP_PRIVATE is not set", .{}); // only MAP_PRIVATE is supported for now
        return errno.EINVAL;
    }

    const process = proc.scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (flags & MAP_ANONYMOUS == 0) {
        if (fd < 0 or fd > std.math.maxInt(u8)) return errno.EBADF;
        if (offset % root.PAGE_SIZE != 0) return errno.EINVAL;
    } else {
        if (fd != -1) {
            log.err("Only fd == -1 is supported for MAP_ANONYMOUS", .{});
            return errno.EINVAL;
        }

        if (offset != 0) {
            log.err("Only offset == 0 is supported for MAP_ANONYMOUS", .{});
            return errno.EINVAL;
        }
    }

    const PAGE_SIZE = root.PAGE_SIZE;
    const USER_SPACE_END: usize = 0x0000_8000_0000_0000;

    if (len == 0) return errno.EINVAL; // len cannot be null/0

    // alignForward adds up to PAGE_SIZE - 1 so we do a bounds check.
    if (len > std.math.maxInt(usize) - (PAGE_SIZE - 1))
        return errno.ENOMEM;

    const size = std.mem.alignForward(usize, len, PAGE_SIZE);
    const fixed = flags & MAP_FIXED != 0;

    if (fixed and addr % PAGE_SIZE != 0) // fixed means can't round page size
        return errno.EINVAL;

    if (size > USER_SPACE_END - PAGE_SIZE) return errno.ENOMEM;
    if (flags & MAP_ANONYMOUS == 0 and offset > std.math.maxInt(usize) - (size - 1))
        return errno.EINVAL;

    const va: usize = if (fixed) blk: {
        if (addr == 0 or addr >= USER_SPACE_END) return errno.EINVAL;
        if (size > USER_SPACE_END - addr) return errno.ENOMEM;
        // Replacement remains limited to mmap-owned pages.
        if (!mappingFits(process, addr, size, true)) return errno.ENOMEM;
        break :blk addr;
    } else blk: {
        const hint = std.mem.alignBackward(usize, addr, PAGE_SIZE);
        if (hint >= PAGE_SIZE and hint < USER_SPACE_END and
            size <= USER_SPACE_END - hint and mappingFits(process, hint, size, false))
            break :blk hint;

        // An unavailable/invalid hint is not an error: choose another free range.
        break :blk findFreeMapping(process, size) orelse return errno.ENOMEM;
    };

    const page_flags = VirtualSpace.PageFlags{
        .present = prot != 0,
        .user = true,
        .writeable = prot & PROT_WRITE != 0,
        .execute_disable = prot & PROT_EXEC == 0,
    };

    if (flags & MAP_ANONYMOUS != 0) {
        mapAnonymous(process, va, size, page_flags, .mmap, fixed) catch return errno.ENOMEM;
    } else {
        const file = process.getFile(@intCast(fd)) orelse return errno.EBADF;
        if (file.handle.flags.mode.readable == false) {
            log.err("EBADF: fd(r8={d}) is not readable", .{fd});
            return errno.EACCES;
        }

        if (file.handle.metadata.kind != .regular) return errno.ENODEV;

        mapFile(process, va, size, page_flags, file, offset, fixed) catch |err| {
            log.err("Failed to map file: {s}", .{@errorName(err)});
            return switch (err) {
                error.OutOfMemory => errno.ENOMEM,
                error.InvalidOffset => errno.EINVAL,
                else => errno.EIO,
            };
        };
    }

    if (!fixed) process.mmap_current = @min(process.mmap_current, va);

    return @bitCast(va);
}

pub fn munmap(frame: *SyscallFrame) i64 {
    const addr = frame.rdi;
    const len = frame.rsi;

    const process = proc.scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    const PAGE_SIZE = root.PAGE_SIZE;
    const USER_SPACE_END: usize = 0x0000_8000_0000_0000;
    if (addr % PAGE_SIZE != 0 or len == 0) return errno.EINVAL;
    if (len > std.math.maxInt(usize) - (PAGE_SIZE - 1)) return errno.EINVAL;
    const size = mem.alignForward(usize, len, PAGE_SIZE);
    if (addr >= USER_SPACE_END or size > USER_SPACE_END - addr) return errno.EINVAL;

    // Preflight the entire range so a rejected request makes no changes.
    var offset: usize = 0;
    while (offset < size) : (offset += PAGE_SIZE) {
        const virt = addr + offset;
        if (process.ownedPageIndex(virt)) |index| {
            if (process.owned_pages.items[index].kind != .mmap) return errno.EINVAL;
        } else if (process.vmem.get(virt, false, false) != null or process.vmem.getGuardPage(virt) != null) {
            return errno.EINVAL;
        }
    }
    // Unmapped holes are harmless. Only recorded mmap allocations are freed.
    var i: usize = 0;
    while (i < process.owned_pages.items.len) {
        const page = process.owned_pages.items[i];
        if (page.virt >= addr and page.virt - addr < size) {
            process.freeAnonymousPage(i);
        } else i += 1;
    }
    return 0;
}

fn protectionErrno(err: anyerror) i64 {
    return switch (err) {
        error.PermissionDenied => errno.EACCES,
        error.Alignment => errno.EINVAL,
        error.UnsupportedHugePage => errno.EOPNOTSUPP,
        else => errno.ENOMEM,
    };
}

pub fn mprotect(frame: *SyscallFrame) i64 {
    const addr = frame.rdi;
    const len = frame.rsi;
    const prot = frame.rdx;

    const process = proc.scheduler.getCurrentProcess() orelse return errno.EAGAIN;
    const PAGE_SIZE = root.PAGE_SIZE;
    const USER_SPACE_END = proc.Process.USER_SPACE_END;

    if (prot & ~@as(u64, PROT_READ | PROT_WRITE | PROT_EXEC) != 0) return errno.EINVAL;

    if (addr % PAGE_SIZE != 0 or addr >= USER_SPACE_END) return errno.EINVAL;
    if (len == 0) return 0;
    if (len > std.math.maxInt(usize) - (PAGE_SIZE - 1)) return errno.ENOMEM;

    const size = mem.alignForward(usize, len, PAGE_SIZE);
    if (size > USER_SPACE_END - addr) return errno.ENOMEM;

    const Plan = struct {
        virt: usize,
        owned_index: ?usize,
        allocated: ?u64 = null,
    };
    const allocator = root.heap.allocator();
    const plan = allocator.alloc(Plan, size / PAGE_SIZE) catch return errno.ENOMEM;
    defer allocator.free(plan);
    for (plan, 0..) |*page, i| page.* = .{
        .virt = addr + i * PAGE_SIZE,
        .owned_index = process.ownedPageIndex(addr + i * PAGE_SIZE),
    };
    var committed = false;
    defer if (!committed) {
        for (plan) |page| if (page.allocated) |phys| pmem.user().freePage(phys);
    };

    // Validate every page before changing permissions or allocating data frames.
    for (plan) |page| {
        if (page.owned_index) |index| {
            const owned = process.owned_pages.items[index];
            if (owned.phys == null) continue; // Anonymous reservation or an EOF marker.
            const mapping = process.vmem.getProtectionMapping(page.virt) catch |err| return protectionErrno(err);
            if (mapping.entry.getAddress() != owned.phys.?) return errno.EACCES;
        } else {
            // ELF, stack, and static TLS frames are owned by process.regions.
            const mapping = process.vmem.getProtectionMapping(page.virt) catch |err| return protectionErrno(err);
            const phys = (mapping.entry.getAddress() & ~@as(u64, mapping.size - 1)) + page.virt % mapping.size;
            var owned = false;
            for (process.regions.items) |region| {
                if (phys >= region.phys and (phys - region.phys) / PAGE_SIZE < region.page_count) {
                    owned = true;
                    break;
                }
            }
            if (!owned) return errno.EACCES;
        }
    }

    // Prepare zeroed backing for anonymous PROT_NONE reservations, retaining
    // existing data for file-backed and previously accessible mappings.
    for (plan) |*page| {
        if (page.owned_index) |index| {
            const owned = process.owned_pages.items[index];
            if (owned.phys == null and !owned.file_eof and prot != 0) {
                const phys = pmem.user().allocPage() catch return errno.ENOMEM;
                page.allocated = phys;
                const ptr: [*]u8 = @ptrFromInt(root.arch.bootinfo.toVirtualHHDM(phys));
                @memset(ptr[0..PAGE_SIZE], 0);
                process.vmem.prepareUserPage(page.virt) catch |err| return protectionErrno(err);
            } else if (owned.phys != null) {
                process.vmem.prepareProtection(page.virt) catch |err| return protectionErrno(err);
            }
        } else {
            process.vmem.prepareProtection(page.virt) catch |err| return protectionErrno(err);
        }
    }

    const flags = VirtualSpace.PageFlags{
        .present = prot != 0,
        .user = true,
        .writeable = prot & PROT_WRITE != 0,
        .execute_disable = prot & PROT_EXEC == 0,
    };
    // All fallible work is complete. Commit each 4 KiB page independently,
    // including pages that originally shared a 2 MiB huge mapping.
    for (plan) |page| {
        if (page.owned_index) |index| {
            const owned = &process.owned_pages.items[index];
            owned.permissions.present = flags.present;
            owned.permissions.user = true;
            owned.permissions.writeable = flags.writeable;
            owned.permissions.execute_disable = flags.execute_disable;
            if (owned.file_eof) continue; // Keep unmapped; page faults remain SIGBUS.
            if (page.allocated) |phys| {
                owned.phys = phys;
                process.vmem.mapPage(page.virt, phys, owned.permissions);
            }
            if (owned.phys == null) continue; // Still an inaccessible reservation.
        }
        process.vmem.protectPage(page.virt, flags) catch unreachable; // Preflight/preparation established the leaf.
    }
    committed = true;
    return 0;
}
