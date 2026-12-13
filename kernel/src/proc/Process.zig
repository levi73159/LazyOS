const std = @import("std");
const elf = std.elf;
const root = @import("root");
const paging = root.arch.paging;
const pmem = root.pmem;
const bootinfo = root.arch.bootinfo;
const VirtualSpace = root.arch.VirtualSpace;
const File = root.fs.File;
const signals = @import("signals.zig");
const FS = root.fs.FileSystem;

const log = std.log.scoped(._process);

pub const USER_STACK_TOP = 0x0000_7FFF_FFFF_E000;
pub const USER_STACK_SIZE = 1024 * 1024; // 1MB
pub const USER_STACK_USABLE = USER_STACK_TOP - 0x1000; // rsp starts here
pub const USER_MEM_MAP_BASE = 0x0000_7000_0000_0000; // MMAP base grows down
pub const USER_TLS_BASE = 0x0000_6000_0000_0000;
pub const INTERPRETER_BASE: u64 = 0x0000_4000_0000_0000;
pub const USER_SPACE_END: u64 = 0x0000_8000_0000_0000;

const Self = @This();

pub const OwnedPage = struct {
    virt: usize,
    phys: ?u64, // null for a PROT_NONE reservation or a whole page beyond file EOF
    kind: enum { mmap, brk },
    file_eof: bool = false,
    permissions: VirtualSpace.PageFlags = .{},
};

pub const MemoryRegion = struct {
    phys: u64,
    page_count: u64,
};

const Tcb = extern struct {
    self: usize,
};

pub const OpenFile = struct {
    shared: *SharedFile,
    flags: AttrFlags = .{}, // descriptor flags (O_CLOEXEC, etc)
};

pub const AttrFlags = packed struct(u32) {
    close_on_exec: bool = false,
    __unused: u31 = 0,
};

pub const SharedFile = struct {
    file: File,
    ref_count: u32 = 1,

    pub fn incref(self: *SharedFile) void {
        const flags = root.io.disableInterrupts();
        defer root.io.restoreFlags(flags);

        std.debug.assert(self.ref_count > 0);
        self.ref_count += 1;
    }

    pub fn decref(self: *SharedFile) void {
        const last_ref = blk: {
            const flags = root.io.disableInterrupts();
            defer root.io.restoreFlags(flags);

            std.debug.assert(self.ref_count > 0);
            self.ref_count -= 1;
            break :blk self.ref_count == 0;
        };

        if (last_ref) {
            self.file.close();
            root.heap.allocator().destroy(self);
        }
    }
};

pub const FD_TABLE_SIZE = 256;
pub const FdTable = struct {
    table: [FD_TABLE_SIZE]?OpenFile,
    idx: u8,

    pub fn empty() FdTable {
        return .{
            .table = @splat(null),
            .idx = 0,
        };
    }

    // Copy descriptors while retaining the shared open-file descriptions.
    pub fn copy(self: *const FdTable) FdTable {
        const flags = root.io.disableInterrupts();
        defer root.io.restoreFlags(flags);

        for (self.table) |maybe_file| {
            if (maybe_file) |file| file.shared.incref();
        }
        return self.*;
    }

    pub fn getFile(self: *FdTable, fd: u8) ?*File {
        if (fd >= self.table.len) return null;
        if (self.table[fd] == null) return null;
        return &self.table[fd].?.shared.file;
    }

    // returns null if out of handles
    pub fn allocHandle(self: *FdTable) ?u8 {
        for (0..FD_TABLE_SIZE) |i| {
            const idx = (@as(usize, self.idx) + i) % FD_TABLE_SIZE;

            if (self.table[idx] == null) {
                self.idx = @intCast((idx + 1) % FD_TABLE_SIZE);
                return @intCast(idx);
            }
        }

        return null;
    }

    pub fn allocAndSet(self: *FdTable, file: File) ?u8 {
        const allocator = root.heap.allocator();
        const shared = allocator.create(SharedFile) catch return null;
        shared.* = .{ .file = file };

        const index = blk: {
            const flags = root.io.disableInterrupts();
            defer root.io.restoreFlags(flags);

            const idx = self.allocHandle() orelse break :blk null;
            self.table[idx] = .{ .shared = shared };
            break :blk @as(?u8, idx);
        };

        if (index == null) allocator.destroy(shared);
        return index;
    }

    pub fn setFile(self: *FdTable, fd: u8, file: File) void {
        const allocator = root.heap.allocator();
        const shared = allocator.create(SharedFile) catch @panic("OOM");
        shared.* = .{ .file = file };

        const old = blk: {
            const flags = root.io.disableInterrupts();
            defer root.io.restoreFlags(flags);

            const previous = self.table[fd];
            self.table[fd] = .{ .shared = shared };
            break :blk previous;
        };

        if (old) |entry| entry.shared.decref();
    }

    // returns zero if no flags set or if fd is invalid/unused
    pub fn getFlags(self: *FdTable, fd: u8) u32 {
        return if (self.table[fd]) |f| @bitCast(f.flags) else 0;
    }

    pub fn getFlags2(self: *FdTable, fd: u8) ?AttrFlags {
        return if (self.table[fd]) |f| f.flags else null;
    }

    pub fn setFlags(self: *FdTable, fd: u8, flags: u32) void {
        if (self.table[fd]) |*f| f.flags = @bitCast(flags);
    }

    pub fn setFlags2(self: *FdTable, fd: u8, flags: AttrFlags) void {
        if (self.table[fd]) |*f| f.flags = flags;
    }

    // note if pointer is allocated it will
    pub fn freeHandle(self: *FdTable, fd: u8) void {
        const old = blk: {
            const flags = root.io.disableInterrupts();
            defer root.io.restoreFlags(flags);

            const entry = self.table[fd];
            self.table[fd] = null;
            self.idx = fd; // next alloc will start here
            break :blk entry;
        };

        if (old) |entry|
            entry.shared.decref()
        else
            log.warn("freeHandle called on unused fd {d}, double free or bad fd got", .{fd});
    }
};

const LoadedElf = struct {
    entry: u64,
    load_bias: u64,

    mapped_start: u64, // lowest mapped paged address
    mapped_end: u64, // highest mapped paged address

    phdr_vaddr: u64, // User address of program header table
    phent: u16,
    phnum: u16,

    interp_path: ?[]const u8 = null, // borrowed path (not owned or allocated memory, uses the original ELF data)

    tls: ?LoadedTLS = null,
};

const LoadedTLS = struct {
    vaddr: u64, // relocated tls template addr
    file_offset: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64,
};

entry: u64,
stack_top: u64,
vmem: VirtualSpace,
fd_table: FdTable = .empty(),

brk_base: usize,
brk_current: usize,

tls_base: usize,
tls_size: usize,
tcb_base: usize,

mmap_current: u64 = USER_MEM_MAP_BASE,

regions: std.ArrayList(MemoryRegion),
owned_pages: std.ArrayList(OwnedPage) = .empty,

signal_actions: [64]signals.SignalAction = @splat(.{}),

pending_signals: u64 = 0,
blocked_signals: u64 = 0,

sigstack: signals.SignalStack = .{},

cwd: FS.WorkingDirectory,

pub fn getFile(self: *Self, fd: u8) ?*File {
    return self.fd_table.getFile(fd);
}

pub fn updateCWD(self: *Self, allocator: std.mem.Allocator, new: []const u8) !void {
    return self.cwd.updateCWD(allocator, new);
}

const CWD = struct {
    fs: *FS.AnyFs,
    path: []const u8,
};

const LoadOptions = struct {
    args: []const []const u8,
    env: []const []const u8,
    cwd: CWD,
    load_bias: usize,
};

/// Borrows data for this call only; ownership stays with the caller.
/// ELF segments and TLS are copied into separately owned process memory.
/// The caller may free data after this function returns, on success or failure.
pub fn loadElf(allocator: std.mem.Allocator, data: []const u8, options: LoadOptions) !Self {
    log.debug("Loading, elf", .{});

    var regions = try std.ArrayList(MemoryRegion).initCapacity(allocator, 3); // we know there will be at least 3 (code, data, stack)
    // Once appended, each allocation belongs to this list until a successful return.
    errdefer {
        for (regions.items) |region|
            pmem.user().freePages(region.phys, region.page_count);
        regions.deinit(allocator);
    }

    var vmem = paging.createUserVmem();
    // Runs before the frame cleanup above; this frees page tables, not leaf frames.
    errdefer vmem.safeDeinit();

    // Reserve the stack and guard before either ELF image can occupy their addresses.
    const stack_bottom = USER_STACK_TOP - USER_STACK_SIZE;
    try vmem.regions.put(allocator, "user stack", .{
        .name = "user stack",
        .start = stack_bottom - paging.PAGE_SIZE,
        .end = USER_STACK_TOP,
    });

    // Static TLS is allocated after mapping the images. Reserve its complete range now.
    var reader: std.Io.Reader = .fixed(data);
    const header = try elf.Header.read(&reader);
    var has_interpreter = false;
    var tls_memsz: ?u64 = null;
    var ph_iter = header.iterateProgramHeadersBuffer(data);
    while (try ph_iter.next()) |ph| {
        if (ph.type == .INTERP) has_interpreter = true;
        if (ph.type == .TLS) tls_memsz = @max(tls_memsz orelse 0, ph.memsz);
    }
    if (!has_interpreter) if (tls_memsz) |memsz| {
        const tls_end = std.math.add(u64, USER_TLS_BASE, try tlsAllocationSize(memsz)) catch return error.InvalidElf;
        if (tls_end > stack_bottom - paging.PAGE_SIZE) return error.InvalidElf;
        try vmem.regions.put(allocator, "user TLS", .{
            .name = "user TLS",
            .start = USER_TLS_BASE,
            .end = tls_end,
        });
    };

    const fs = root.fs.FileSystem.getGlobal();

    const app = try mapElf(allocator, data, &vmem, &regions, options.load_bias, .EXEC);
    const interp: ?LoadedElf = if (app.interp_path) |path| blk: {
        var interp_file = try fs.open(path);
        defer interp_file.close();

        const interp_data = try interp_file.readAlloc(allocator);
        defer allocator.free(interp_data);

        const interp = try mapElf(allocator, interp_data, &vmem, &regions, INTERPRETER_BASE, .DYN);

        if (interp.interp_path) |path2| {
            log.err("Interpreter {s} has an interpreter {s}, which is not supported", .{ path, path2 });
            return error.InvalidInterpreter;
        }

        break :blk interp;
    } else null;

    const stack_pages = (USER_STACK_SIZE + paging.PAGE_SIZE - 1) / paging.PAGE_SIZE;
    const stack_phys = try pmem.user().allocPages(stack_pages);

    regions.append(allocator, .{
        .phys = stack_phys,
        .page_count = stack_pages,
    }) catch |err| {
        // Not tracked yet, so the outer cleanup cannot release this allocation.
        pmem.user().freePages(stack_phys, stack_pages);
        return err;
    };

    vmem.mapRange(stack_bottom, stack_phys, USER_STACK_SIZE, .{ .present = true, .user = true, .writeable = true, .execute_disable = true });
    vmem.addRegion2(allocator, "user stack", stack_bottom, USER_STACK_TOP);
    vmem.addGuardPage(allocator, "user stack overflow", stack_bottom - 4096);

    const user_sp = loadStack(stack_phys, ElfInfo{
        .entry = app.entry,
        .phdr_vaddr = app.phdr_vaddr,
        .phent = app.phent,
        .phnum = app.phnum,
        .interp_base = if (interp) |i| i.load_bias else 0,
    }, allocator, options.args, options.env);

    // we need to align the end address to a page boundary
    // then we add one page since we will use the first page as a guard page
    const aligned_end_addr = std.math.add(u64, app.mapped_end, paging.PAGE_SIZE) catch return error.InvalidElf;
    if (aligned_end_addr > USER_SPACE_END) return error.InvalidElf;
    if (vmem.get(app.mapped_end, false, false) != null or
        vmem.getGuardPage(app.mapped_end) != null or
        vmem.findRegion(app.mapped_end) != null)
    {
        log.err("ELF brk guard overlaps reserved or mapped memory at {x}", .{app.mapped_end});
        return error.InvalidElf;
    }

    vmem.addGuardPage(allocator, "brk end", aligned_end_addr - paging.PAGE_SIZE);

    var tls_total_size: usize = 0;
    var tcb_addr: usize = 0;
    if (interp == null) if (app.tls) |tls| {
        // // allocate tls:
        const tls_size = tls.memsz;
        tls_total_size = try tlsAllocationSize(tls_size);
        // The checked allocation-size calculation above also bounds this alignment.
        const tcb_offset = std.mem.alignForward(usize, tls_size, @alignOf(Tcb));

        const tls_pages = tls_total_size / paging.PAGE_SIZE;
        const tls_phys = try pmem.user().allocPages(tls_pages);

        regions.append(allocator, .{
            .phys = tls_phys,
            .page_count = tls_pages,
        }) catch |err| {
            pmem.user().freePages(tls_phys, tls_pages);
            return err;
        };

        const tls_virt = bootinfo.toVirtualHHDM(tls_phys);
        const tls_mem_ptr: [*]u8 = @ptrFromInt(tls_virt);

        const tls_memory = tls_mem_ptr[0..tls_total_size];

        @memset(tls_memory, 0);

        if (tls.filesz > 0) {
            const src = data[tls.file_offset..][0..tls.filesz];
            @memcpy(tls_memory[0..src.len], src);
        }

        vmem.mapRange(USER_TLS_BASE, tls_phys, tls_total_size, .{ .present = true, .user = true, .writeable = true, .execute_disable = true });

        const tcb_phys = tls_phys + tcb_offset;
        tcb_addr = USER_TLS_BASE + tcb_offset;
        const tcb: *Tcb = @ptrFromInt(bootinfo.toVirtualHHDM(tcb_phys));
        tcb.self = tcb_addr;

        log.info("tls_vaddr={x}", .{tls.vaddr});
        log.info("tls_base={x}", .{USER_TLS_BASE});
        log.info("tls_size={x}", .{tls_size});
        log.info("tcb_offset={x}", .{tcb_offset});
        log.info("tcb_addr={x}", .{tcb_addr});
    };

    return Self{
        .entry = if (interp) |i| i.entry else app.entry,
        .stack_top = user_sp,
        .regions = regions,
        .vmem = vmem,
        .brk_base = aligned_end_addr,
        .brk_current = aligned_end_addr,
        .tls_base = USER_TLS_BASE,
        .tls_size = tls_total_size,
        .tcb_base = tcb_addr,
        .cwd = try .open(allocator, options.cwd.fs, options.cwd.path),
    };
}

fn tlsAllocationSize(memsz: u64) error{InvalidElf}!usize {
    const padded = std.math.add(u64, memsz, @alignOf(Tcb) - 1) catch return error.InvalidElf;
    const tcb_offset = std.mem.alignBackward(u64, padded, @alignOf(Tcb));
    const total = std.math.add(u64, tcb_offset, @sizeOf(Tcb)) catch return error.InvalidElf;
    const rounded = std.math.add(u64, total, paging.PAGE_SIZE - 1) catch return error.InvalidElf;
    return std.mem.alignBackward(u64, rounded, paging.PAGE_SIZE);
}

const ElfSegmentRange = struct {
    vaddr: u64,
    start: u64,
    end: u64, // Exclusive, rounded up to a page boundary.
};

fn elfSegmentRange(ph: elf.Elf64.Phdr, data_len: usize, load_bias: usize) error{InvalidElf}!ElfSegmentRange {
    if (ph.filesz > ph.memsz or ph.offset > data_len or ph.filesz > data_len - ph.offset)
        return error.InvalidElf;

    const vaddr = std.math.add(u64, ph.vaddr, load_bias) catch return error.InvalidElf;
    const end = std.math.add(u64, vaddr, ph.memsz) catch return error.InvalidElf;
    if (vaddr >= USER_SPACE_END or end > USER_SPACE_END)
        return error.InvalidElf;

    const alignment = ph.@"align";
    if (alignment > 1) {
        if (!std.math.isPowerOfTwo(alignment)) return error.InvalidElf;
        if (ph.vaddr % alignment != ph.offset % alignment or load_bias % alignment != 0)
            return error.InvalidElf;
    }
    if (vaddr % paging.PAGE_SIZE != ph.offset % paging.PAGE_SIZE)
        return error.InvalidElf;

    const start = std.mem.alignBackward(u64, vaddr, paging.PAGE_SIZE);
    // Reject mappings covering the null page, not just an exact null address.
    if (ph.memsz != 0 and start == 0) return error.InvalidElf;

    const rounded_end = std.math.add(u64, end, paging.PAGE_SIZE - 1) catch return error.InvalidElf;
    return .{
        .vaddr = vaddr,
        .start = start,
        .end = std.mem.alignBackward(u64, rounded_end, paging.PAGE_SIZE),
    };
}

fn mapElf(allocator: std.mem.Allocator, data: []const u8, vmem: *VirtualSpace, regions: *std.ArrayList(MemoryRegion), load_bias: usize, @"type": std.elf.ET) !LoadedElf {
    var first_load_seen = false;
    var first_load_mapped_addr: usize = 0;

    var tls: ?LoadedTLS = null;

    var end_addr: u64 = 0;

    var reader: std.Io.Reader = std.Io.Reader.fixed(data);
    const header = try elf.Header.read(&reader);

    if (header.machine != .X86_64) {
        log.err("Unsupported machine type: {s}", .{@tagName(header.machine)});
        return error.UnsupportedMachineType;
    }

    if (!header.is_64) return error.Not64Bit;
    if (header.type != @"type") {
        log.err("Invalid header type, expected {s}(0x{x}), found {s}(0x{x})", .{
            std.enums.tagName(std.elf.ET, @"type") orelse "Unknown",
            @backingInt(@"type"),
            std.enums.tagName(std.elf.ET, header.type) orelse "Unknown",
            @backingInt(header.type),
        });

        return error.InvalidElf;
    }

    const entry = std.math.add(u64, header.entry, load_bias) catch return error.InvalidElf;
    if (entry == 0 or entry >= USER_SPACE_END) return error.InvalidElf;

    const phdr_size = std.math.mul(u64, header.phnum, header.phentsize) catch return error.InvalidElf;
    const phdr_end = std.math.add(u64, header.phoff, phdr_size) catch return error.InvalidElf;

    if (phdr_size == 0 or phdr_end > data.len) return error.InvalidElf;

    var phdr_vaddr: ?u64 = null;

    // Validate segment addresses before allocating or mapping any of this image.
    var validation_iter = header.iterateProgramHeadersBuffer(data);
    while (try validation_iter.next()) |ph| {
        if (ph.type == .LOAD or ph.type == .TLS)
            _ = try elfSegmentRange(ph, data.len, load_bias);
    }

    var interpter_path: ?[]const u8 = null;

    var entry_validated = false;
    var ph_iter = header.iterateProgramHeadersBuffer(data);
    while (try ph_iter.next()) |ph| {
        if (ph.type == .LOAD or ph.type == .TLS) {
            if (ph.offset > data.len) {
                log.err("ELF segment offset {d} exceeds file size {d}", .{ ph.offset, data.len });
                return error.InvalidElf;
            }
            if (ph.filesz > data.len - ph.offset) {
                log.err("ELF segment size {d} at offset {d} exceeds file size {d}", .{ ph.filesz, ph.offset, data.len });
                return error.InvalidElf;
            }
        }
        switch (ph.type) {
            .LOAD => {
                if (ph.memsz < ph.filesz) {
                    log.err("ph.memsz < ph.filesz, {d} < {d}", .{ ph.memsz, ph.filesz });
                    return error.InvalidElf;
                }

                const range = try elfSegmentRange(ph, data.len, load_bias);
                if (ph.memsz == 0) continue;
                const seg_start = range.start;
                const seg_end = range.end;

                if (seg_start >= USER_SPACE_END or seg_end > USER_SPACE_END) {
                    log.err("ELF segment range {x}-{x} exceeds user space limit {x}", .{ seg_start, seg_end, USER_SPACE_END });
                    return error.InvalidElf;
                }

                if (!entry_validated and entry >= seg_start and entry < seg_end and ph.flags.X) {
                    entry_validated = true;
                }

                const file_end = ph.offset + ph.filesz;

                if (header.phoff >= ph.offset and phdr_end <= file_end) {
                    const offset_in_seg = header.phoff - ph.offset;

                    phdr_vaddr = std.math.add(u64, range.vaddr, offset_in_seg) catch return error.InvalidElf;
                }

                if (!first_load_seen) {
                    first_load_seen = true;
                    first_load_mapped_addr = seg_start;
                } else {
                    first_load_mapped_addr = @min(first_load_mapped_addr, seg_start);
                }

                end_addr = @max(end_addr, seg_end);
                try ptLoad(allocator, ph, data, regions, vmem, load_bias);
            },
            .TLS => {
                if (ph.memsz < ph.filesz) {
                    log.err("ph.memsz < ph.filesz, {d} < {d}", .{ ph.memsz, ph.filesz });
                    return error.InvalidElf;
                }

                log.info("Tls segment found at V{x}, phys {x}", .{ ph.vaddr, ph.paddr });
                log.info("TLS memsz={x} filesz={x} align={x}", .{
                    ph.memsz,
                    ph.filesz,
                    ph.@"align",
                });
                tls = .{
                    .memsz = ph.memsz,
                    .filesz = ph.filesz,
                    .alignment = ph.@"align",
                    .file_offset = ph.offset,
                    .vaddr = (try elfSegmentRange(ph, data.len, load_bias)).vaddr,
                };
            },
            .INTERP => {
                if (interpter_path != null or ph.filesz < 2)
                    return error.InvalidElf;

                if (ph.offset > data.len or ph.filesz > data.len - ph.offset) {
                    log.err("ELF INTERP segment size {d} at offset {d} exceeds file size {d}", .{ ph.filesz, ph.offset, data.len });
                    return error.InvalidElf;
                }

                const bytes = data[ph.offset..][0..ph.filesz];
                if (bytes[ph.filesz - 1] != 0) {
                    log.err("ELF INTERP segment is not null-terminated", .{});
                    return error.InvalidElf;
                }

                const path = bytes[0 .. ph.filesz - 1];
                if (std.mem.indexOfScalar(u8, path, 0) != null) {
                    log.err("ELF INTERP segment contains null byte in the middle", .{});
                    return error.InvalidElf;
                }

                interpter_path = path;
                log.info("ELF INTERP segment: {s}", .{interpter_path.?});
            },
            else => {
                log.warn("Ignoring ELF segment of type 0x{x}", .{@backingInt(ph.type)}); // ??? do we need to log this?
                continue;
            },
        }
    }

    if (!entry_validated) {
        log.err("ELF entry point {x} is not in any executable LOAD segment", .{entry});
        return error.InvalidElf;
    }

    if (!first_load_seen) {
        log.err("No LOAD segments found in ELF", .{});
        return error.InvalidElf;
    }

    return .{
        .entry = entry,
        .load_bias = load_bias,
        .mapped_start = first_load_mapped_addr,
        .mapped_end = end_addr,
        .phdr_vaddr = phdr_vaddr orelse {
            log.err("ELF program header table not mapped in any LOAD segment", .{});
            return error.InvalidElf;
        },
        .phent = header.phentsize,
        .phnum = header.phnum,
        .interp_path = interpter_path,
        .tls = tls,
    };
}

// NOTE: should only be called by scheduler
pub fn queueSignal(self: *Self, signal: u8) bool {
    if (signal == 0 or signal > 64) {
        log.err("Signal id to big, counting as invalid and returning false", .{});
        return false;
    }
    self.pending_signals |= @as(u64, 1) << @as(u6, @intCast(signal - 1));
    return true;
}

pub fn ownedPageIndex(self: *const Self, virt: usize) ?usize {
    for (self.owned_pages.items, 0..) |page, i| {
        if (page.virt == virt) return i;
    }
    return null;
}

/// EOF faults are SIGBUS only when the mapping permits the attempted access.
pub fn isFileEofFault(self: *const Self, addr: usize, write: bool, execute: bool) bool {
    const page_addr = std.mem.alignBackward(usize, addr, root.PAGE_SIZE);
    const index = self.ownedPageIndex(page_addr) orelse return false;
    const page = self.owned_pages.items[index];
    return page.file_eof and page.permissions.present and
        (!write or page.permissions.writeable) and
        (!execute or !page.permissions.execute_disable);
}

pub fn freeAnonymousPage(self: *Self, index: usize) void {
    const page = self.owned_pages.swapRemove(index);
    if (page.phys) |phys| {
        self.vmem.unmapPage(page.virt);
        pmem.user().freePage(phys);
    }
}

pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
    for (self.regions.items) |region| {
        // ELF segments, user stacks, and TLS use the user physical allocator.
        pmem.user().freePages(region.phys, region.page_count);
    }
    self.regions.deinit(allocator);

    // Anonymous frames use the same allocator but have separate ownership
    // records so munmap/brk can release them independently of loader regions.
    for (self.owned_pages.items) |page| {
        if (page.phys) |phys| pmem.user().freePage(phys);
    }
    self.owned_pages.deinit(allocator);

    self.vmem.safeDeinit();

    self.cwd.close(allocator);

    for (self.fd_table.table) |file| {
        if (file) |f| f.shared.decref();
    }
}

fn ptLoad(allocator: std.mem.Allocator, ph: elf.Elf64.Phdr, data: []const u8, regions: *std.ArrayList(MemoryRegion), vmem: *VirtualSpace, load_bais: usize) !void {
    const range = try elfSegmentRange(ph, data.len, load_bais);
    if (ph.memsz == 0) return; // don't load it

    const aligned_vaddr = range.start;
    const offset = range.vaddr - aligned_vaddr;

    const total_size = range.end - range.start;

    // Never silently replace another image, a stack, or a guard/reserved page.
    // Shared boundary pages between LOAD segments need separate merge support.
    var page = range.start;
    while (page < range.end) : (page += paging.PAGE_SIZE) {
        if (vmem.get(page, false, false) != null or vmem.getGuardPage(page) != null or vmem.findRegion(page) != null) {
            log.err("ELF segment overlaps existing memory at {x}", .{page});
            return error.InvalidElf;
        }
    }

    const pages = total_size / paging.PAGE_SIZE;
    const phys = try pmem.user().allocPages(pages);
    errdefer pmem.user().freePages(phys, pages);

    try regions.append(allocator, .{
        .phys = phys,
        .page_count = pages,
    });

    const virt = bootinfo.toVirtualHHDM(phys);
    const mem_ptr: [*]u8 = @ptrFromInt(virt);

    const memory = mem_ptr[0..total_size];

    @memset(memory, 0);

    if (ph.filesz > 0) {
        const src = data[ph.offset..][0..ph.filesz];
        @memcpy(memory[offset..][0..src.len], src);
    }

    const bss_start = offset + ph.filesz;
    const bss_size = ph.memsz - ph.filesz;

    if (bss_size > 0) {
        @memset(memory[bss_start..][0..bss_size], 0);
    }

    const flags = paging.PageFlags{
        .present = true,
        .user = true,
        .writeable = ph.flags.W,
        .execute_disable = !ph.flags.X,
    };

    const user_virt = aligned_vaddr;
    vmem.mapRange(user_virt, phys, total_size, flags);

    const section_name = switch (@as(u32, @bitCast(ph.flags))) {
        elf.PF_X => "user text",
        elf.PF_W => "user data",
        else => "user rodata",
    };

    vmem.addRegion(allocator, section_name, user_virt, total_size);

    log.info("loaded {s} at vaddr: {x}, phys: {x}, size: {x}", .{ section_name, user_virt, phys, total_size });
}

const AT_NULL: u64 = 0;
const AT_PHDR: u64 = 3;
const AT_PHENT: u64 = 4;
const AT_PHNUM: u64 = 5;
const AT_PAGESZ: u64 = 6;
const AT_BASE: u64 = 7;
const AT_FLAGS: u64 = 8;
const AT_ENTRY: u64 = 9;
const AT_UID: u64 = 11;
const AT_EUID: u64 = 12;
const AT_GID: u64 = 13;
const AT_EGID: u64 = 14;
const AT_PLATFORM: u64 = 15;
const AT_SECURE: u64 = 23;
const AT_RANDOM: u64 = 25;

pub const ElfInfo = struct {
    phdr_vaddr: u64,
    phent: u64,
    phnum: u64,
    interp_base: u64,
    entry: u64,
};

fn loadStack(stack_phys: usize, info: ElfInfo, alloactor: std.mem.Allocator, args: []const []const u8, env: []const []const u8) usize {
    const hhdm_base: usize = bootinfo.toVirtualHHDM(stack_phys);
    const hhdm_top: usize = hhdm_base + USER_STACK_SIZE - 0x1000;

    // the matching user virtual address will be USER_STACK_TOP - (stack_top - sp)
    // since (stack_top - sp) is the offset from the top of the stack to the stack pointer
    var sp = hhdm_top;

    const helpers = struct {
        fn pushU64(stack: *usize, val: u64) void {
            stack.* -= 8;
            @as(*u64, @ptrFromInt(stack.*)).* = val;
        }

        fn pushBytes(stack: *usize, bytes: []const u8) void {
            stack.* -= bytes.len;
            const dst: [*]u8 = @ptrFromInt(stack.*);
            @memcpy(dst[0..bytes.len], bytes);
        }

        fn toUser(top: u64, stack: u64) u64 {
            return USER_STACK_USABLE - (top - stack);
        }
    };

    const pushU64 = helpers.pushU64;
    const pushBytes = helpers.pushBytes;
    const toUser = helpers.toUser;

    pushBytes(&sp, "x86_64\x00");
    const platform_addr = toUser(hhdm_top, sp);

    const random_data = [16]u8{
        0xbe, 0xba, 0xfe, 0xca, 0xef, 0xbe, 0xad, 0xde,
        0xef, 0xcd, 0xab, 0x90, 0x78, 0x56, 0x34, 0x12,
    };
    sp -= 16;
    @memcpy(@as([*]u8, @ptrFromInt(sp))[0..16], &random_data);
    const at_random_addr = toUser(hhdm_top, sp);

    const argv = alloactor.alloc(u64, args.len) catch @panic("OOM");
    defer alloactor.free(argv);

    const env_addrs = alloactor.alloc(u64, env.len) catch @panic("OOM");
    defer alloactor.free(env_addrs);

    for (args, 0..) |arg, i| {
        pushBytes(&sp, "\x00");
        pushBytes(&sp, arg);
        argv[i] = toUser(hhdm_top, sp);
    }

    for (env, 0..) |env_var, i| {
        pushBytes(&sp, "\x00");
        pushBytes(&sp, env_var);
        env_addrs[i] = toUser(hhdm_top, sp);
    }

    sp &= ~@as(usize, 0xF); // align to 16

    // Your auxiliary vector has 15 pairs = 30 words.
    // Also account for argc, argv pointers, and two terminators.
    const startup_words = 30 + args.len + env.len + 3;
    if (startup_words % 2 != 0) {
        sp -= 8;
    }

    pushU64(&sp, 0);
    pushU64(&sp, AT_NULL);

    pushU64(&sp, platform_addr);
    pushU64(&sp, AT_PLATFORM);

    pushU64(&sp, at_random_addr);
    pushU64(&sp, AT_RANDOM);

    pushU64(&sp, 0);
    pushU64(&sp, AT_SECURE);
    pushU64(&sp, 0);
    pushU64(&sp, AT_EGID);
    pushU64(&sp, 0);
    pushU64(&sp, AT_GID);
    pushU64(&sp, 0);
    pushU64(&sp, AT_EUID);
    pushU64(&sp, 0);
    pushU64(&sp, AT_UID);
    pushU64(&sp, info.entry);
    pushU64(&sp, AT_ENTRY);
    pushU64(&sp, 0);
    pushU64(&sp, AT_FLAGS);
    pushU64(&sp, info.interp_base);
    pushU64(&sp, AT_BASE);
    pushU64(&sp, info.phnum);
    pushU64(&sp, AT_PHNUM);
    pushU64(&sp, info.phent);
    pushU64(&sp, AT_PHENT);
    pushU64(&sp, info.phdr_vaddr);
    pushU64(&sp, AT_PHDR);
    pushU64(&sp, 4096);
    pushU64(&sp, AT_PAGESZ);

    pushU64(&sp, 0); // envp NULL terminator

    var env_i: usize = env_addrs.len;
    while (env_i > 0) {
        env_i -= 1;
        pushU64(&sp, env_addrs[env_i]);
    }

    pushU64(&sp, 0); // argv term

    var arg_i: usize = argv.len;
    while (arg_i > 0) {
        arg_i -= 1;
        pushU64(&sp, argv[arg_i]);
    }
    pushU64(&sp, args.len); // argc = 0

    return toUser(hhdm_top, sp);
}
