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

const Self = @This();

pub const AnonymousPage = struct {
    virt: usize,
    phys: ?u64, // null for a PROT_NONE reservation
    kind: enum { mmap, brk },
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
anonymous_pages: std.ArrayList(AnonymousPage) = .empty,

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
    var reader: std.Io.Reader = std.Io.Reader.fixed(data);
    const header = try elf.Header.read(&reader);

    var regions = try std.ArrayList(MemoryRegion).initCapacity(allocator, 3); // we know there will be at least 3 (code, data, stack)
    errdefer regions.deinit(allocator);

    if (header.machine != .X86_64) {
        log.err("Unsupported machine type: {s}", .{@tagName(header.machine)});
        return error.UnsupportedMachineType;
    }

    if (!header.is_64) return error.Not64Bit;

    var vmem = paging.createUserVmem();

    var first_load_seen = false;
    var phdr_vaddr: u64 = 0;
    var first_load_mapped_addr: usize = 0;

    var tls_memz: u64 = 0;
    var tls_align: u64 = 0;
    var tls_filesz: u64 = 0;
    var tls_offset: u64 = 0;
    var tls_vaddr: u64 = 0;

    var end_addr: u64 = 0;

    var ph_iter = header.iterateProgramHeadersBuffer(data);
    while (try ph_iter.next()) |ph| {
        if (ph.memsz < ph.filesz) {
            log.err("ph.memsz < ph.filesz, {d} < {d}", .{ ph.memsz, ph.filesz });
            return error.InvalidElf;
        }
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
                if (!first_load_seen) {
                    const mapped_virt = std.mem.alignBackward(u64, ph.vaddr + options.load_bias, paging.PAGE_SIZE);
                    phdr_vaddr = (ph.vaddr - ph.offset) + header.phoff + options.load_bias;
                    first_load_seen = true;
                    first_load_mapped_addr = mapped_virt;
                }
                end_addr = @max(end_addr, ph.vaddr + ph.memsz + options.load_bias, paging.PAGE_SIZE);
                try ptLoad(allocator, ph, data, &regions, &vmem, options.load_bias);
            },
            .TLS => {
                log.info("Tls segment found at V{x}, phys {x}", .{ ph.vaddr, ph.paddr });
                log.info("TLS memsz={x} filesz={x} align={x}", .{
                    ph.memsz,
                    ph.filesz,
                    ph.@"align",
                });
                tls_memz = ph.memsz;
                tls_filesz = ph.filesz;
                tls_align = ph.@"align";
                tls_offset = ph.offset;
                tls_vaddr = ph.vaddr + options.load_bias;
            },
            else => {},
        }
    }

    const stack_pages = (USER_STACK_SIZE + paging.PAGE_SIZE - 1) / paging.PAGE_SIZE;
    const stack_phys = try pmem.user().allocPages(stack_pages);

    try regions.append(allocator, .{
        .phys = stack_phys,
        .page_count = stack_pages,
    });

    const stack_bottom = USER_STACK_TOP - USER_STACK_SIZE;

    vmem.mapRange(stack_bottom, stack_phys, USER_STACK_SIZE, .{ .present = true, .user = true, .writeable = true, .execute_disable = true });
    vmem.addRegion2(allocator, "user stack", stack_bottom, USER_STACK_TOP);
    vmem.addGuardPage(allocator, "user stack overflow", stack_bottom - 4096);

    const user_sp = loadStack(stack_phys, ElfInfo{
        .entry = header.entry,
        .phdr_vaddr = phdr_vaddr,
        .phent = header.phentsize,
        .phnum = header.phnum,
        .interp_base = 0,
    }, allocator, options.args, options.env);

    // we need to align the end address to a page boundary
    // then we add one page since we will use the first page as a guard page
    const aligned_end_addr = std.mem.alignForward(u64, end_addr, paging.PAGE_SIZE) + paging.PAGE_SIZE;

    vmem.addGuardPage(allocator, "brk end", aligned_end_addr - paging.PAGE_SIZE);

    // // allocate tls:
    const tls_size = tls_memz;
    const tcb_offset = std.mem.alignForward(usize, tls_size, @alignOf(Tcb));
    const tls_total_size = std.mem.alignForward(usize, tcb_offset + @sizeOf(Tcb), root.PAGE_SIZE);

    const tls_pages = tls_total_size / paging.PAGE_SIZE;
    const tls_phys = try pmem.user().allocPages(tls_pages);

    try regions.append(allocator, .{
        .phys = tls_phys,
        .page_count = tls_pages,
    });

    const tls_virt = bootinfo.toVirtualHHDM(tls_phys);
    const tls_mem_ptr: [*]u8 = @ptrFromInt(tls_virt);

    const tls_memory = tls_mem_ptr[0..tls_total_size];

    @memset(tls_memory, 0);

    if (tls_filesz > 0) {
        const src = data[tls_offset..][0..tls_filesz];
        @memcpy(tls_memory[0..src.len], src);
    }

    vmem.mapRange(USER_TLS_BASE, tls_phys, tls_total_size, .{ .present = true, .user = true, .writeable = true, .execute_disable = true });

    const tcb_phys = tls_phys + tcb_offset;
    const tcb_addr = USER_TLS_BASE + tcb_offset;
    const tcb: *Tcb = @ptrFromInt(bootinfo.toVirtualHHDM(tcb_phys));
    tcb.self = tcb_addr;

    log.info("tls_vaddr={x}", .{tls_vaddr});
    log.info("tls_base={x}", .{USER_TLS_BASE});
    log.info("tls_size={x}", .{tls_size});
    log.info("tcb_offset={x}", .{tcb_offset});
    log.info("tcb_addr={x}", .{tcb_addr});

    return Self{
        .entry = header.entry + options.load_bias,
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

// NOTE: should only be called by scheduler
pub fn queueSignal(self: *Self, signal: u8) bool {
    if (signal == 0 or signal > 64) {
        log.err("Signal id to big, counting as invalid and returning false", .{});
        return false;
    }
    self.pending_signals |= @as(u64, 1) << @as(u6, @intCast(signal - 1));
    return true;
}

pub fn anonymousPageIndex(self: *const Self, virt: usize) ?usize {
    for (self.anonymous_pages.items, 0..) |page, i| {
        if (page.virt == virt) return i;
    }
    return null;
}

pub fn freeAnonymousPage(self: *Self, index: usize) void {
    const page = self.anonymous_pages.swapRemove(index);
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
    for (self.anonymous_pages.items) |page| {
        if (page.phys) |phys| pmem.user().freePage(phys);
    }
    self.anonymous_pages.deinit(allocator);

    self.vmem.safeDeinit();

    self.cwd.close(allocator);

    for (self.fd_table.table) |file| {
        if (file) |f| f.shared.decref();
    }
}

fn ptLoad(allocator: std.mem.Allocator, ph: elf.Elf64.Phdr, data: []const u8, regions: *std.ArrayList(MemoryRegion), vmem: *VirtualSpace, load_bais: usize) !void {
    if (ph.memsz == 0) return; // don't load it

    const vaddr = ph.vaddr + load_bais;
    const aligned_vaddr = std.mem.alignBackward(u64, vaddr, paging.PAGE_SIZE);
    const offset = vaddr - aligned_vaddr;

    const total_size = std.mem.alignForward(
        u64,
        ph.memsz + offset,
        paging.PAGE_SIZE,
    );

    const pages = total_size / paging.PAGE_SIZE;
    const phys = try pmem.user().allocPages(pages);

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

    const user_virt = std.mem.alignBackward(u64, ph.vaddr, paging.PAGE_SIZE);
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
