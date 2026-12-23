const std = @import("std");
const root = @import("root");
const Disk = root.dev.Disk;

pub const Creds = root.proc.Credentials; // Creds also accessible via FS.Creds, but this is more convenient for the filesystem implementation

const Iso9660 = @import("Iso9660.zig");
const Ext2 = @import("Ext2.zig");

pub const File = @import("File.zig");

/// Returns an allocated absolute path. The caller owns the result.
/// Normalizes separators, '.' and '..'; does not check existence or follow symlinks.
pub fn resolvePath(allocator: std.mem.Allocator, cwd: []const u8, path: []const u8) ![]u8 {
    if (!std.fs.path.isAbsolutePosix(cwd)) return error.InvalidWorkingDirectory;
    return std.fs.path.resolvePosix(allocator, &.{ cwd, path });
}

pub const WorkingDirectory = struct {
    fs: *AnyFs,
    handle: Handle,
    path: []const u8, // is owned by this struct

    pub fn open(allocator: std.mem.Allocator, fs: *AnyFs, cwd: []const u8) !WorkingDirectory {
        if (cwd.len == 0 or cwd[0] != '/') {
            std.log.err("Must be a abs path", .{});
            return error.InvalidWorkingDirectory;
        }

        const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};

        const handle = try fs.vtable.open_file(fs, null, cwd, .{ .executable = true }, creds);
        errdefer if (fs.vtable.close_file) |func| {
            func(fs, &handle);
        };

        if (handle.metadata.kind != .directory) return error.NotDirectory;

        // Normalize only after lookup has checked every original path component.
        const resolved = try std.fs.path.resolvePosix(allocator, &.{cwd});

        return WorkingDirectory{
            .fs = fs,
            .handle = handle,
            .path = resolved,
        };
    }

    pub fn copy(self: *WorkingDirectory, allocator: std.mem.Allocator) !WorkingDirectory {
        const copy_path = try allocator.dupe(u8, self.path);
        errdefer allocator.free(copy_path);

        const handle = if (self.fs.vtable.dupe_handle) |func| try func(self.fs, &self.handle) else self.handle;
        return WorkingDirectory{
            .fs = self.fs,
            .handle = handle,
            .path = copy_path,
        };
    }

    pub fn close(self: *WorkingDirectory, allocator: std.mem.Allocator) void {
        if (self.fs.vtable.close_file) |func| {
            func(self.fs, &self.handle);
        }
        allocator.free(self.path);
    }

    /// Accepts an absolute path or a path relative to this working directory.
    pub fn updateCWD(self: *WorkingDirectory, allocator: std.mem.Allocator, new: []const u8) !void {
        if (new.len == 0) return error.FileNotFound;

        const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
        const handle = try self.fs.vtable.open_file(self.fs, &self.handle, new, .{ .executable = true }, creds);
        errdefer if (self.fs.vtable.close_file) |func| {
            func(self.fs, &handle);
        };

        if (handle.metadata.kind != .directory) return error.NotDirectory;

        // Keep '..' intact during lookup so it cannot bypass directory search checks.
        const resolved = try resolvePath(allocator, self.path, new);

        if (self.fs.vtable.close_file) |func| {
            func(self.fs, &self.handle);
        }

        self.handle = handle;

        allocator.free(self.path);
        self.path = resolved;
    }
};

pub const FileType = enum { file, directory };

pub const FileKind = enum(u8) {
    regular,
    directory,
    character_device,
    block_device,
    symlink,
    pipe,
    socket,
};

pub const Timestep = struct {
    seconds: i64,
    nanoseconds: u32,

    pub fn fromUNIX(unix: u32) Timestep {
        return .{
            .seconds = unix,
            .nanoseconds = 0,
        };
    }
};

// Synthetic filesystem identities are stable for this boot. Reserve 1 for TTYs.
pub const TTY_DEVICE_ID: u64 = 1;
var next_device_id = std.atomic.Value(u64).init(2);

pub fn allocateDeviceId() u64 {
    return next_device_id.fetchAdd(1, .monotonic);
}

pub const Metadata = struct {
    device_id: u64,
    inode: u64,
    perm: u16,
    uid: u32,
    gid: u32,
    link_count: u64,

    size: u64,
    block_size: u64,
    blocks: u64,

    kind: FileKind,

    special_device_id: u64,

    accessed: Timestep,
    modified: Timestep,
    changed: Timestep,
};

pub const Mode = packed struct {
    readable: bool = false,
    writeable: bool = false,
    executable: bool = false,

    pub fn alwaysX(self: Mode) Mode {
        return Mode{
            .readable = self.readable,
            .writeable = self.writeable,
            .executable = true,
        };
    }
};

pub const FileFlags = packed struct {
    mode: Mode = .{},
    seekable: bool = false,
    nonblocking: bool = false,
};

pub const Handle = struct {
    pos: u32 = 0,
    size: u64 = 0,
    ctx: u64 = 0, // LBA for iso9660, inode for ext2
    opened: bool = false,
    flags: FileFlags = .{},
    metadata: Metadata,
};

pub const FileSysetmType = enum { iso9660, ext2 };
pub const FsVtable = struct {
    read_file: *const fn (fs: *AnyFs, handle: *Handle, buf: []u8) anyerror!usize,
    read_file_at: ?*const fn (fs: *AnyFs, handle: *const Handle, buf: []u8, offset: u64) anyerror!usize = null,
    open_file: *const fn (fs: *AnyFs, cwd: ?*const Handle, path: []const u8, mode: Mode, creds: Creds) anyerror!Handle,
    close_file: ?*const fn (fs: *AnyFs, handle: *const Handle) void = null,
    stat: *const fn (fs: *AnyFs, cwd: ?*const Handle, path: []const u8, creds: Creds) anyerror!Metadata,
    stat_file: ?*const fn (fs: *AnyFs, handle: *Handle) anyerror!Metadata = null,
    iter_dir: *const fn (fs: *AnyFs, path: []const u8, creds: Creds) anyerror!DirIterator,
    iter_dir_handle: *const fn (fs: *AnyFs, handle: *const Handle) anyerror!DirIterator,
    dupe_handle: ?*const fn (fs: *AnyFs, handle: *const Handle) anyerror!Handle = null,
};

pub const DirIterator = struct {
    fs: *AnyFs,
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        next: *const fn (ctx: *anyopaque) anyerror!?Entry,
        reset: *const fn (ctx: *anyopaque) void,

        deinit: *const fn (ctx: *anyopaque) void,
    };

    pub const Entry = struct {
        name: []const u8,
        info: Metadata,
    };

    pub fn next(self: *DirIterator) !?Entry {
        return self.vtable.next(self.ctx);
    }

    pub fn reset(self: *DirIterator) void {
        self.vtable.reset(self.ctx);
    }

    pub fn deinit(self: *DirIterator) void {
        self.vtable.deinit(self.ctx);
    }
};

pub const AnyFs = struct {
    pub const state_size = 4096;

    vtable: FsVtable,
    fs_type: FileSysetmType,

    state: [state_size]u8 align(8) = undefined, // filesystem state manage by the filesystem
};

pub const MAX_HANDLES = 256;

const Self = @This();

pub const Error = error{
    UnknownFileSystem,
    PermissionDenied,
    NoFreeHandles,
    FileNotFound,
    NotFile,
    NotDirectory,
    IsADirectory,
    ReadOnlyDisk,
    UnalignedBuffer,
    BadFileHandle,
    Unexpected,
    InvalidSeek,
    Unseekable,
    NotImplemented,
    Interrupted,
    RestartableInterrupted,
    Closed,
    WouldBlock,
    BrokenPipe,
} || Disk.DiskError;

inner: AnyFs,

var global: ?Self = null;

pub fn init(disk: *Disk) Error!Self {
    const anyfs = if (try detectIso9660(disk)) blk: {
        break :blk Iso9660.mount(disk) catch |err| return convertToError(err);
    } else if (Ext2.detectExt2(disk)) blk: {
        break :blk Ext2.mount(disk) catch |err| return convertToError(err);
    } else return error.UnknownFileSystem;
    return Self{
        .inner = anyfs,
    };
}

pub fn setGlobal(fs: Self) void {
    global = fs;
}

pub fn getGlobal() *Self {
    return &global.?;
}

pub fn isInitialized() bool {
    return global != null;
}

fn convertToError(err: anyerror) Error {
    inline for (@typeInfo(Error).error_set.error_names.?) |f| {
        if (err == @field(Error, f)) return @field(Error, f);
    }

    std.log.err("Unexpected error: {any}", .{err});
    return error.Unexpected;
}

pub fn open(self: *Self, path: []const u8, mode: Mode) Error!File {
    const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
    const handle = self.inner.vtable.open_file(&self.inner, null, path, mode, creds) catch |err| return convertToError(err);

    return File{
        .handle = handle,
        .private = &self.inner,
        .f_ops = &file_ops,
    };
}

pub fn openFrom(self: *Self, dir: *const Handle, path: []const u8, mode: Mode) Error!File {
    const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
    const handle = self.inner.vtable.open_file(&self.inner, dir, path, mode, creds) catch |err| return convertToError(err);

    return File{
        .handle = handle,
        .private = &self.inner,
        .f_ops = &file_ops,
    };
}

const file_ops = File.FileOps{
    .it = fileIterator,
    .read = read,
    .readAt = readAt,
    .write = write,
    .close = close,
    .seek = seek,
    .ioctl = null,
};

fn fileIterator(file: *File) Error!DirIterator {
    const fs: *AnyFs = @ptrCast(@alignCast(file.private));
    return fs.vtable.iter_dir_handle(fs, &file.handle) catch |err| return convertToError(err);
}

pub fn read(self: *File, buf: []u8) Error!usize {
    const h: *Handle = &self.handle;
    const any_fs: *AnyFs = @ptrCast(@alignCast(self.private));

    return any_fs.vtable.read_file(@ptrCast(@alignCast(self.private)), h, buf) catch |err| return convertToError(err);
}

pub fn readAt(self: *File, buf: []u8, offset: u64) Error!usize {
    const fs: *AnyFs = @ptrCast(@alignCast(self.private));
    const func = fs.vtable.read_file_at orelse return error.Unseekable;
    return func(fs, &self.handle, buf, offset) catch |err| return convertToError(err);
}

pub fn write(_: *File, _: []const u8) Error!usize {
    return error.NotImplemented;
}

pub fn stat(self: *Self, path: []const u8) Error!Metadata {
    const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
    return self.inner.vtable.stat(&self.inner, null, path, creds) catch |err| return convertToError(err);
}

pub fn statFrom(self: *Self, dir: *const Handle, path: []const u8) Error!Metadata {
    const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
    return self.inner.vtable.stat(&self.inner, dir, path, creds) catch |err| return convertToError(err);
}

pub fn statFile(self: *File) Error!Metadata {
    const h: *Handle = &self.handle;
    const any_fs: *AnyFs = @ptrCast(@alignCast(self.private));

    if (any_fs.vtable.stat_file) |func| {
        @branchHint(.unlikely);
        return func(any_fs, h) catch |err| return convertToError(err);
    } else {
        return h.metadata;
    }
}

pub fn seek(self: *File, offset: u32) Error!void {
    const h = &self.handle;

    if (offset > h.size) return error.InvalidSeek;
    h.pos = offset;
}

pub fn close(self: *File) void {
    self.handle.opened = false;
    self.handle.pos = 0;
    self.handle.size = 0;
}

pub fn it(self: *Self, path: []const u8) Error!DirIterator {
    const creds: Creds = if (root.proc.scheduler.getCurrentProcess()) |proc| proc.creds else .{};
    const iter = self.inner.vtable.iter_dir(&self.inner, path, creds) catch |err| return convertToError(err);
    return iter;
}

// DETECTION FUNCTIONS
fn detectIso9660(disk: *Disk) Disk.DiskError!bool {
    var buf: [2048]u8 = undefined;
    try disk.readAll(16, &buf); // sector 16
    return std.mem.eql(u8, buf[1..6], "CD001");
}
