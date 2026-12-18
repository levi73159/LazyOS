const std = @import("std");
const root = @import("root");

const File = root.fs.File;

const log = std.log.scoped(._fd_table);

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
const FdTable = @This();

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
