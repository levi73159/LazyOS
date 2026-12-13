const std = @import("std");
const bootinfo = @import("bootinfo.zig");
const pmem = @import("../memory/pmem.zig");
const paging = @import("paging.zig");

const log = std.log.scoped(._vmem);

const Self = @This();

pub const VirtualAddress = packed struct(u64) {
    offset: u12 = 0,
    pt_index: u9 = 0,
    pd_index: u9 = 0,
    pdpt_index: u9 = 0,
    pml4_index: u9 = 0,
    sign_extension: u16 = 0,

    pub fn from(address: u64) VirtualAddress {
        return @bitCast(address);
    }

    pub fn lt(self: VirtualAddress, other: VirtualAddress) bool {
        const self_addr: usize = @bitCast(self);
        const other_addr: usize = @bitCast(other);
        return self_addr < other_addr;
    }
};

pub const PageFlags = struct {
    present: bool = false,
    writeable: bool = false,
    user: bool = false,
    write_through: bool = false,
    cache_disabled: bool = false,
    page_size: bool = false,
    execute_disable: bool = false,
    global: bool = false,
    pat: bool = false,
    guard: bool = false,

    pub const rw = PageFlags{ .present = true, .writeable = true };
    pub const ro = PageFlags{ .present = true, .writeable = false };

    pub const user_rw = PageFlags{ .present = true, .writeable = true, .user = true };
    pub const user_ro = PageFlags{ .present = true, .writeable = false, .user = true };

    pub const none = PageFlags{};
};

const PageEntry = packed struct(u64) {
    present: bool = false,
    writeable: bool = false,
    user: bool = false,
    write_through: bool = false,
    cache_disabled: bool = false,
    accessed: bool = false,
    dirty: bool = false, // reserved in non-page-sized entries
    page_size: bool = false,
    global: bool = false,
    guard: bool = false,
    avl: u1 = 0,
    pat: bool = false,
    address: u40 = 0,
    __reserved2: u11 = 0,
    execute_disable: bool = false,

    pub fn init(address: u64, flags: PageFlags) PageEntry {
        std.debug.assert(address & 0xFFF == 0); // address must be page aligned
        return .{
            .present = flags.present,
            .writeable = flags.writeable,
            .user = flags.user,
            .write_through = flags.write_through,
            .cache_disabled = flags.cache_disabled,
            .page_size = flags.page_size,
            .execute_disable = flags.execute_disable,
            .address = @truncate(address >> 12),
            .global = flags.global,
            .pat = flags.pat,
            .guard = flags.guard,
        };
    }

    pub fn getAddress(self: PageEntry) u64 {
        return @as(u64, self.address) << 12;
    }
};

pub const PAGE_SIZE = 4096;
pub const HUGE_PAGE_SIZE = 2 * 1024 * 1024; // 2MB
pub const PageTable = [512]PageEntry;

pub const GuardPage = struct {
    name: []const u8,
    virt: u64,
};

pub const Region = struct {
    name: []const u8,
    start: u64,
    end: u64,
};

pml4: *PageTable,
guard_pages: std.ArrayList(GuardPage) = .empty,
regions: std.StringArrayHashMapUnmanaged(Region) = .empty,

// Only frames allocated by copy(); ordinary mappings remain caller-owned.
copied_frames: std.ArrayList(u64) = .empty,
copied_names: std.ArrayList([]u8) = .empty,

pub fn init() Self {
    const pml4 = createPageTable();
    return .{ .pml4 = pml4 };
}

// ==================================================================================================
// ===============================I USED AI FOR THIS AT 5 AM=========================================
// ==================================================================================================

/// Copy private 4 KiB user mappings at the same virtual addresses and share
/// upper-half kernel mappings. The result owns its copied data frames until
/// deinit; do not also register those frames as owned Process allocations.
/// Shared/device mappings need an explicit sharing policy before using this
/// operation on them. The caller must keep the source mappings stable.
pub fn copy(self: *const Self) CopyError!Self {
    const allocator = @import("../memory/heap.zig").allocator();

    var result: Self = .{ .pml4 = try allocatePageTable() };
    errdefer result.deinit();

    @memcpy(result.pml4[256..], self.pml4[256..]);
    try result.copyPageTable(result.pml4[0..256], self.pml4[0..256], 4, true);

    for (self.guard_pages.items) |guard| {
        try result.guard_pages.append(allocator, .{
            .name = try result.copyName(guard.name),
            .virt = guard.virt,
        });
    }
    var regions = self.regions.iterator();
    while (regions.next()) |entry| {
        var region = entry.value_ptr.*;
        region.name = try result.copyName(region.name);
        try result.regions.put(allocator, try result.copyName(entry.key_ptr.*), region);
    }

    return result;
}

fn copyName(self: *Self, name: []const u8) ![]const u8 {
    const allocator = @import("../memory/heap.zig").allocator();
    try self.copied_names.ensureUnusedCapacity(allocator, 1);
    const owned = try allocator.dupe(u8, name);
    self.copied_names.appendAssumeCapacity(owned);
    return owned;
}

// Link each allocation into result immediately so deinit also unwinds partial
// copies. Walk the actual page tables: region names are not a mapping index.
pub const CopyError = std.mem.Allocator.Error || error{
    UnsupportedSupervisorMapping,
    UnsupportedHugePage,
};

fn copyPageTable(self: *Self, dest: []PageEntry, source: []const PageEntry, level: u8, user: bool) CopyError!void {
    const allocator = @import("../memory/heap.zig").allocator();
    for (source, dest) |entry, *out| {
        if (!entry.present and !(level == 1 and entry.user and !entry.guard and entry.address != 0)) {
            out.* = entry; // Preserve guards and other non-present entries.
            continue;
        }

        const user_accessible = user and entry.user;
        if (level == 1) {
            if (!user_accessible) return error.UnsupportedSupervisorMapping;
            try self.copied_frames.ensureUnusedCapacity(allocator, 1);
            const phys = try pmem.user().allocPage();
            self.copied_frames.appendAssumeCapacity(phys);

            const from: [*]const u8 = @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
            const to: [*]u8 = @ptrFromInt(bootinfo.toVirtualHHDM(phys));
            @memcpy(to[0..PAGE_SIZE], from[0..PAGE_SIZE]);

            out.* = entry; // Retain permissions and software flags.
            out.address = @intCast(phys >> 12);
            out.accessed = false;
            out.dirty = false;
        } else {
            if (entry.page_size) return error.UnsupportedHugePage;
            const table = try allocatePageTable();
            out.* = entry;
            out.address = @intCast(bootinfo.toPhysicalHHDM(@intFromPtr(table)) >> 12);
            out.accessed = false;
            const source_table: *const PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
            try self.copyPageTable(table, source_table, level - 1, user_accessible);
        }
    }
}

// ==================================================================================================

pub fn deinit(self: *Self) void {
    for (self.pml4[0..256]) |entry| {
        if (!entry.present) continue;
        freePageTableEntry(@ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress())), 3);
    }
    pmem.kernel().freePageV(@intFromPtr(self.pml4));

    const allocator = @import("../memory/heap.zig").allocator();

    self.regions.deinit(allocator);
    self.guard_pages.deinit(allocator);
    for (self.copied_frames.items) |phys| pmem.user().freePage(phys);
    self.copied_frames.deinit(allocator);
    for (self.copied_names.items) |name| allocator.free(name);
    self.copied_names.deinit(allocator);
}

pub fn safeDeinit(self: *Self) void {
    const cr3 = asm volatile ("mov %%cr3, %[out]"
        : [out] "=r" (-> u64),
    );

    const phys = bootinfo.toPhysical(@intFromPtr(self.pml4));
    if (cr3 == phys) {
        log.err("PML4 still in use: {x}", .{phys});
        paging.getKernelVmem().switchTo(); // switch to kernel virtual memory so we don't crash
    }

    self.deinit();
}

// Levels: PDPT=3, PD=2, PT=1. Leaf mappings belong to the caller;
// only page-table allocations are released here.
fn freePageTableEntry(table: *PageTable, level: u8) void {
    std.debug.assert(level >= 1 and level <= 3);
    if (level > 1) {
        for (table) |entry| {
            if (!entry.present or entry.page_size) continue;
            const next: *PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
            freePageTableEntry(next, level - 1);
        }
    }
    pmem.kernel().freePageV(@intFromPtr(table));
}

pub fn addGuardPage(self: *Self, allocator: std.mem.Allocator, name: []const u8, virt: u64) void {
    if (virt & 0xFFF != 0) {
        log.warn("virtual is not page aligned", .{});
    }
    self.mapGuard(virt);
    self.guard_pages.append(allocator, .{
        .name = name,
        .virt = virt,
    }) catch {
        log.warn("Out of memory, can't add guard page: {s}", .{name});
        return;
    };

    log.info("Added guard page {s} at {x}", .{ name, virt });
}

fn createPageTable() *PageTable {
    return allocatePageTable() catch {
        @panic("Failed to allocate page: Out of memory");
    };
}

fn allocatePageTable() !*PageTable {
    const phys = try pmem.kernel().allocPage();
    std.debug.assert(phys % PAGE_SIZE == 0); // should always hold
    const ptr: *PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(phys));
    ptr.* = std.mem.zeroes(PageTable);
    return ptr;
}

fn getOrCreatePageTable(table: *PageTable, index: u9, user: bool) *PageTable {
    const entry = &table[index];
    if (entry.guard) {
        log.err("Overlapping guard page, return address: 0x{x}", .{@returnAddress()});
    }
    if (entry.present) {
        if (user and !entry.user) {
            entry.user = true;
        }
        if (user and entry.page_size) {
            log.warn("HUGE PAGE CONFLICT WITH SMALL PAGE at {x}", .{entry.getAddress()});
        }
        return @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
    } else {
        const new_table = createPageTable();
        entry.* = PageEntry.init(bootinfo.toPhysicalHHDM(@intFromPtr(new_table)), if (user) .user_rw else .rw);
        return new_table;
    }
}

fn getPageTable(table: *PageTable, index: u9, user: bool) ?*PageTable {
    const entry = &table[index];
    if (entry.guard) {
        log.err("Overlapping guard page, return address: 0x{x}", .{@returnAddress()});
    }
    if (entry.present) {
        if (user and !entry.user) {
            entry.user = true;
        }
        if (user and entry.page_size) {
            log.warn("HUGE PAGE CONFLICT WITH SMALL PAGE at {x}", .{entry.getAddress()});
        }
        return @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
    } else {
        return null;
    }
}

// NOTE: virt and phys must be page aligned
pub fn mapPage(self: *const Self, virt: u64, phys: u64, flags: PageFlags) void {
    const va = VirtualAddress.from(virt);

    std.debug.assert(phys & 0xFFF == 0);
    std.debug.assert(virt & 0xFFF == 0);

    const pdpt_table = getOrCreatePageTable(self.pml4, va.pml4_index, flags.user);
    const pd_table = getOrCreatePageTable(pdpt_table, va.pdpt_index, flags.user);
    if (pd_table[va.pd_index].page_size) {
        log.err("Try to map huge page to small page at {d}", .{va.pd_index});
        log.err("phys: {x}, virt: {x}", .{ phys, virt });
        @panic("Try to map huge page to small page");
    }
    const pt_table = getOrCreatePageTable(pd_table, va.pd_index, flags.user);

    if (pt_table[va.pt_index].present) {
        log.warn("Overwritting page {x}, phys: {x}", .{ virt, pt_table[va.pt_index].getAddress() });
    }
    pt_table[va.pt_index] = PageEntry.init(phys, flags);
}

pub fn unmapPage(self: *const Self, virt: u64) void {
    const va = VirtualAddress.from(virt);

    std.debug.assert(virt & 0xFFF == 0);

    const pdpt_table = getPageTable(self.pml4, va.pml4_index, false) orelse return;
    const pd_table = getPageTable(pdpt_table, va.pdpt_index, false) orelse return;
    const pt_table = getPageTable(pd_table, va.pd_index, false) orelse return;
    if (pd_table[va.pd_index].page_size) {
        log.err("Try to map huge page to small page at {d}", .{va.pd_index});
        log.err("virt: {x}", .{virt});
        @panic("Try to map huge page to small page");
    }
    pt_table[va.pt_index] = PageEntry.init(0, .none);
    // Drop a cached translation before the freed frame is reused.
    asm volatile ("invlpg (%[v])"
        :
        : [v] "r" (virt),
        : .{ .memory = true });
}

/// NOTE: virt and phys must be page aligned
pub fn mapRange(self: *const Self, virt: u64, phys: u64, size: u64, flags: PageFlags) void {
    std.debug.assert(phys & 0xFFF == 0);
    std.debug.assert(virt & 0xFFF == 0);

    const size_aligned = std.mem.alignForward(u64, size, PAGE_SIZE);

    var va = VirtualAddress.from(virt);

    var pdpt_table = getOrCreatePageTable(self.pml4, va.pml4_index, flags.user);
    var pd_table = getOrCreatePageTable(pdpt_table, va.pdpt_index, flags.user);

    if (pd_table[va.pd_index].page_size) {
        log.err("Try to map huge page to small page at {d}", .{va.pd_index});
        log.err("phys: {x}, virt: {x}", .{ phys, virt });
        @panic("Try to map huge page to small page");
    }
    var pt_table = getOrCreatePageTable(pd_table, va.pd_index, flags.user);

    var offset: u64 = 0;
    while (offset < size_aligned) : (offset += PAGE_SIZE) {
        if (pt_table[va.pt_index].present) {
            log.warn("Overwritting page {x}, old phys: {x}, new phys: {x}", .{ virt + offset, pt_table[va.pt_index].getAddress(), phys + offset });
        }

        pt_table[va.pt_index] = PageEntry.init(phys + offset, flags);
        va.pt_index += 1;
        if (va.pt_index == 512) {
            va.pt_index = 0;
            va.pd_index += 1;

            if (va.pd_index == 512) {
                va.pd_index = 0;
                va.pdpt_index += 1;

                if (va.pdpt_index == 512) {
                    va.pdpt_index = 0;
                    va.pml4_index += 1;

                    pdpt_table = getOrCreatePageTable(self.pml4, va.pml4_index, flags.user);
                }

                pd_table = getOrCreatePageTable(pdpt_table, va.pdpt_index, flags.user);
                if (pd_table[va.pd_index].page_size) {
                    log.err("Try to map huge page to small page at {d}", .{va.pd_index});
                    log.err("phys: {x}, virt: {x}", .{ phys, virt });
                    @panic("Try to map huge page to small page");
                }
            }
            pt_table = getOrCreatePageTable(pd_table, va.pd_index, flags.user);
        }
    }
}

pub fn unmapRange(self: *const Self, virt: u64, size: u64) void {
    var offset: u64 = 0;
    const size_aligned = std.mem.alignForward(u64, size, PAGE_SIZE);
    while (offset < size_aligned) : (offset += PAGE_SIZE) {
        self.unmapPage(virt + offset);
    }
}

pub fn mapGuard(self: *const Self, virt: u64) void {
    const va = VirtualAddress.from(virt);

    const pdpt_table = getOrCreatePageTable(self.pml4, va.pml4_index, false);
    const pd_table = getOrCreatePageTable(pdpt_table, va.pdpt_index, false);
    if (pd_table[va.pd_index].page_size) {
        log.info("Spliting huge page", .{});
        splitHugePage_internal(pd_table, va.pd_index, std.mem.alignBackward(u64, virt, HUGE_PAGE_SIZE)) catch @panic("Out of memory splitting huge page");
    }
    const pt_table = getOrCreatePageTable(pd_table, va.pd_index, false);
    pt_table[va.pt_index] = PageEntry.init(0, .{ .guard = true }); // a null entry
}

fn splitHugePage_internal(pd_table: *PageTable, index: u9, va: usize) !void {
    const entry = &pd_table[index];

    const huge_phys = entry.getAddress() & ~@as(u64, HUGE_PAGE_SIZE - 1);

    const flags = PageFlags{
        .present = entry.present,
        .writeable = entry.writeable,
        .user = entry.user,
        .write_through = entry.write_through,
        .cache_disabled = entry.cache_disabled,
        .execute_disable = entry.execute_disable,
        .pat = entry.address & 1 != 0, // Huge-page PAT is bit 12, not part of its base address.
        .global = entry.global,
    };

    const new_pt = try allocatePageTable();
    for (0..512) |i| {
        new_pt[i] = PageEntry.init(huge_phys + @as(u64, i) * PAGE_SIZE, flags);
        // PAT moves from bit 12 in the huge entry to bit 7 in 4 KiB entries.
        new_pt[i].pat = false;
        new_pt[i].page_size = flags.pat;
        new_pt[i].accessed = entry.accessed;
        new_pt[i].dirty = entry.dirty;
    }

    entry.* = PageEntry.init(bootinfo.toPhysicalHHDM(@intFromPtr(new_pt)), if (entry.user) .user_rw else .rw);

    // proper flush of the whole split range
    var flush_offset: u64 = 0;
    while (flush_offset < HUGE_PAGE_SIZE) : (flush_offset += PAGE_SIZE) {
        asm volatile ("invlpg (%[v])"
            :
            : [v] "r" (va + flush_offset),
            : .{ .memory = true });
    }
}

pub fn splitHugePage(self: *const Self, virt: u64) void {
    const va = VirtualAddress.from(virt);

    const pdpt_table = getPageTable(self.pml4, va.pml4_index, false) orelse return;
    const pd_table = getPageTable(pdpt_table, va.pdpt_index, false) orelse return;
    if (!pd_table[va.pd_index].page_size) {
        log.warn("Not a huge page at {x}", .{virt});
        return;
    }
    splitHugePage_internal(pd_table, va.pd_index, std.mem.alignBackward(u64, virt, HUGE_PAGE_SIZE)) catch @panic("Out of memory splitting huge page");
}

pub fn mapHugePage(self: *const Self, virt: u64, phys: u64, flags: PageFlags) void {
    const va = VirtualAddress.from(virt);
    std.debug.assert(phys & (HUGE_PAGE_SIZE - 1) == 0);
    std.debug.assert(virt & (HUGE_PAGE_SIZE - 1) == 0);
    const pdpt_table = getOrCreatePageTable(self.pml4, va.pml4_index, flags.user);
    const pd_table = getOrCreatePageTable(pdpt_table, va.pdpt_index, flags.user);
    const entry = pd_table[va.pd_index];
    if (entry.present and !entry.page_size) {
        log.warn("HUGE PAGE CONFLICT WITH SMALL PAGE at {x}, overwriting", .{virt});
    }
    // set huge page bit directly in PD, no PT needed
    pd_table[va.pd_index] = PageEntry.init(phys, .{
        .present = flags.present,
        .writeable = flags.writeable,
        .page_size = true, // this makes it a 2MB page
        .execute_disable = flags.execute_disable,
    });
}

pub fn getPhys(self: *const Self, virt: u64, user: bool) ?u64 {
    const mapping = self.lookup(virt, user, false) orelse return null;
    // Preserve the page-aligned return contract, including within huge pages.
    // Masking also excludes the huge-page PAT bit at physical-address bit 12.
    const base = mapping.entry.getAddress() & ~(mapping.size - 1);
    return base + ((virt & (mapping.size - 1)) & ~@as(u64, PAGE_SIZE - 1));
}

pub fn switchTo(self: *const Self) void {
    const phys = bootinfo.toPhysical(@intFromPtr(self.pml4));
    asm volatile (
        \\ mov %[pml4], %%cr3
        :
        : [pml4] "r" (phys),
    );
}

pub fn addRegion(
    self: *Self,
    allocator: std.mem.Allocator,
    name: []const u8,
    start: u64,
    size: u64,
) void {
    const end = start + size;

    self.regions.put(allocator, name, .{
        .name = name,
        .start = start,
        .end = end,
    }) catch {
        log.err("Failed to add region {s}", .{name});
        return;
    };

    log.debug("Region {s}: {x} - {x}", .{ name, start, end });
}

pub fn addRegion2(
    self: *Self,
    allocator: std.mem.Allocator,
    name: []const u8,
    start: u64,
    end: u64,
) void {
    self.regions.put(allocator, name, .{
        .name = name,
        .start = start,
        .end = end,
    }) catch {
        log.err("Failed to add region {s}", .{name});
        return;
    };

    log.debug("Region {s}: {x} - {x}", .{ name, start, end });
}

pub fn getGuardPage(self: *const Self, vaddr: usize) ?GuardPage {
    const aligned_vaddr = std.mem.alignBackward(usize, vaddr, 4096);
    for (self.guard_pages.items) |guard| {
        if (guard.virt == aligned_vaddr) return guard;
    }
    return null;
}

const Mapping = struct {
    entry: PageEntry,
    size: usize,
};

// Look up existing tables without changing their permissions.
fn lookup(self: *const Self, vaddr: usize, user: bool, writeable: bool) ?Mapping {
    const va = VirtualAddress.from(vaddr);

    const pml4_entry = self.pml4[va.pml4_index];

    const pdpt_table = paging.getPageTable(self.pml4, va.pml4_index) orelse return null;
    var pdpt_entry = pdpt_table[va.pdpt_index];
    if (!pdpt_entry.present) return null;
    pdpt_entry.user = pdpt_entry.user and pml4_entry.user;
    pdpt_entry.writeable = pdpt_entry.writeable and pml4_entry.writeable;
    pdpt_entry.execute_disable = pdpt_entry.execute_disable or pml4_entry.execute_disable;

    if (pdpt_entry.page_size) {
        return .{ .entry = pdpt_entry, .size = 1024 * 1024 * 1024 };
    }

    const pd_table = paging.getPageTable(pdpt_table, va.pdpt_index) orelse return null;
    var pd_entry = pd_table[va.pd_index];
    if (!pd_entry.present) return null;
    pd_entry.user = pd_entry.user and pdpt_entry.user;
    pd_entry.writeable = pd_entry.writeable and pdpt_entry.writeable;
    pd_entry.execute_disable = pd_entry.execute_disable or pdpt_entry.execute_disable;
    if (user and !pd_entry.user) return null;
    if (writeable and !pd_entry.writeable) return null;

    if (pd_entry.page_size) {
        return .{ .entry = pd_entry, .size = HUGE_PAGE_SIZE };
    }

    const pt_table = paging.getPageTable(pd_table, va.pd_index) orelse return null;
    var entry = pt_table[va.pt_index];
    if (!entry.present) return null;
    entry.user = entry.user and pd_entry.user;
    entry.writeable = entry.writeable and pd_entry.writeable;
    entry.execute_disable = entry.execute_disable or pd_entry.execute_disable;
    if (user and !entry.user) return null;
    if (writeable and !entry.writeable) return null;

    return .{ .entry = entry, .size = PAGE_SIZE };
}

/// Return the leaf entry with effective permissions across the entire walk.
pub fn get(self: *const Self, vaddr: usize, user: bool, writeable: bool) ?PageEntry {
    const mapping = self.lookup(vaddr, user, writeable) orelse return null;
    return mapping.entry;
}

pub const ProtectionError = error{ Alignment, NotMapped, PermissionDenied, UnsupportedHugePage };

const ProtectionLeaf = struct {
    entry: *PageEntry,
    size: usize,
};

// Unlike get(), retain non-present leaf entries that still own a physical frame.
fn protectionLeaf(self: *const Self, vaddr: usize) ProtectionError!ProtectionLeaf {
    if (vaddr % PAGE_SIZE != 0) return error.Alignment;
    if (vaddr >= 0x0000_8000_0000_0000) return error.PermissionDenied;
    const va = VirtualAddress.from(vaddr);
    const pml4_entry = self.pml4[va.pml4_index];
    if (!pml4_entry.present) return error.NotMapped;
    if (!pml4_entry.user) return error.PermissionDenied;
    const pdpt: *PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(pml4_entry.getAddress()));
    const pdpt_entry = &pdpt[va.pdpt_index];
    if (!pdpt_entry.present) return error.NotMapped;
    if (!pdpt_entry.user) return error.PermissionDenied;
    if (pdpt_entry.page_size) return error.UnsupportedHugePage; // 1 GiB leaves.
    const pd: *PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(pdpt_entry.getAddress()));
    const pd_entry = &pd[va.pd_index];
    if (!pd_entry.present) return error.NotMapped;
    if (!pd_entry.user) return error.PermissionDenied;
    if (pd_entry.page_size) return .{ .entry = pd_entry, .size = HUGE_PAGE_SIZE };
    const pt: *PageTable = @ptrFromInt(bootinfo.toVirtualHHDM(pd_entry.getAddress()));
    const entry = &pt[va.pt_index];
    if (entry.guard or (!entry.present and entry.address == 0)) return error.NotMapped;
    if (!entry.user) return error.PermissionDenied;
    return .{ .entry = entry, .size = PAGE_SIZE };
}

pub const ProtectionMapping = struct { entry: PageEntry, size: usize };

pub fn getProtectionMapping(self: *const Self, vaddr: usize) ProtectionError!ProtectionMapping {
    const leaf = try self.protectionLeaf(vaddr);
    return .{ .entry = leaf.entry.*, .size = leaf.size };
}

/// Prepare an existing mapping for a 4 KiB permission change.
/// Splitting changes table structure only, preserving all leaf permissions/data.
pub fn prepareProtection(self: *const Self, vaddr: usize) !void {
    const leaf = try self.protectionLeaf(vaddr);
    if (leaf.size == PAGE_SIZE) return;
    const va = VirtualAddress.from(vaddr);
    const pdpt = getPageTable(self.pml4, va.pml4_index, false).?;
    const pd = getPageTable(pdpt, va.pdpt_index, false).?;
    try splitHugePage_internal(pd, va.pd_index, std.mem.alignBackward(usize, vaddr, HUGE_PAGE_SIZE));
}

/// Preallocate tables for a known owned reservation, without mapping a data frame.
pub fn prepareUserPage(self: *const Self, vaddr: usize) !void {
    if (vaddr % PAGE_SIZE != 0) return error.Alignment;
    if (vaddr == 0 or vaddr >= 0x0000_8000_0000_0000) return error.PermissionDenied;
    const va = VirtualAddress.from(vaddr);
    var table = self.pml4;
    for ([_]u9{ va.pml4_index, va.pdpt_index, va.pd_index }) |index| {
        const entry = &table[index];
        if (entry.guard) return error.NotMapped;
        if (entry.present) {
            if (!entry.user) return error.PermissionDenied;
            if (entry.page_size) return error.UnsupportedHugePage;
            table = @ptrFromInt(bootinfo.toVirtualHHDM(entry.getAddress()));
        } else {
            const next = try allocatePageTable();
            entry.* = PageEntry.init(bootinfo.toPhysicalHHDM(@intFromPtr(next)), .user_rw);
            table = next;
        }
    }
}

/// Change only permissions of an existing 4 KiB user mapping.
/// Call prepareProtection first if it belongs to a 2 MiB huge mapping.
pub fn protectPage(self: *const Self, vaddr: usize, flags: PageFlags) ProtectionError!void {
    const leaf = try self.protectionLeaf(vaddr);
    if (leaf.size != PAGE_SIZE) return error.UnsupportedHugePage;
    const entry = leaf.entry;
    entry.present = flags.present;
    entry.writeable = flags.writeable;
    entry.execute_disable = flags.execute_disable;
    // User access, physical address, cache attributes, and accessed/dirty bits stay intact.
    asm volatile ("invlpg (%[v])"
        :
        : [v] "r" (vaddr),
        : .{ .memory = true });
}

pub fn findRegion(self: *const Self, addr: u64) ?Region {
    for (self.regions.values()) |region| {
        if (addr >= region.start and addr < region.end) {
            return region;
        }
    }
    return null;
}
