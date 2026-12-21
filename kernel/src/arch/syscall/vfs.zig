const std = @import("std");
const root = @import("root");
const sys = @import("../syscall.zig");
const SyscallFrame = @import("../syscall.zig").SyscallFrame;
const errno = @import("errno.zig");
const scheduler = root.proc.scheduler;
const File = root.fs.File;
const FS = root.fs.FileSystem;
const safety = root.safety;
const Mode = FS.Mode;

const log = std.log.scoped(._sysvfs);

const LinuxStat = extern struct {
    st_dev: u64,
    st_ino: u64,
    st_nlink: u64,
    st_mode: u32,
    st_uid: u32,
    st_gid: u32,
    pad0: u32,
    st_rdev: u64,
    st_size: i64,
    st_blksize: i64,
    st_blocks: i64,
    st_atime: u64,
    st_atime_nsec: u64,
    st_mtime: u64,
    st_mtime_nsec: u64,
    st_ctime: u64,
    st_ctime_nsec: u64,
    unused: [3]i64,

    pub fn fromMetadata(meta: *const root.fs.FileSystem.Metadata) error{Overflow}!LinuxStat {
        const type_bits: u32 = switch (meta.kind) {
            .regular => 0o100000,
            .directory => 0o040000,
            .character_device => 0o020000,
            .block_device => 0o060000,
            .symlink => 0o120000,
            .pipe => 0o010000,
            .socket => 0o140000,
        };

        const size = std.math.cast(i64, meta.size) orelse
            return error.Overflow;
        const block_size = std.math.cast(i64, meta.block_size) orelse
            return error.Overflow;
        const blocks = std.math.cast(i64, meta.blocks) orelse
            return error.Overflow;

        return LinuxStat{
            .st_ino = meta.inode,
            .st_mode = type_bits | @as(u32, meta.perm & 0o7777),
            .st_blksize = block_size,
            .st_blocks = blocks,
            .st_gid = meta.gid,
            .st_uid = meta.uid,
            .st_size = size,
            .st_dev = meta.device_id,
            .st_rdev = meta.special_device_id,
            .st_atime = @bitCast(meta.accessed.seconds),
            .st_atime_nsec = meta.accessed.nanoseconds,
            .st_ctime = @bitCast(meta.changed.seconds),
            .st_ctime_nsec = meta.changed.nanoseconds,
            .st_mtime = @bitCast(meta.modified.seconds),
            .st_mtime_nsec = meta.modified.nanoseconds,
            .st_nlink = meta.link_count,
            .pad0 = 0,
            .unused = std.mem.zeroes([3]i64),
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(LinuxStat) == 144);
    std.debug.assert(@offsetOf(LinuxStat, "st_mode") == 24);
    std.debug.assert(@offsetOf(LinuxStat, "st_size") == 48);
    std.debug.assert(@offsetOf(LinuxStat, "st_atime") == 72);
}

const validateUserRange = safety.validateUserRange;
const copyNTArray = safety.copyNTArray;
const copyUserIovecs = safety.copyUserIovecs;

const MAX_PATH = safety.MAX_PATH;
const MAX_IOVECS = safety.MAX_IOVECS;

pub fn read(frame: *SyscallFrame, restartable: *bool) i64 {
    const fd = frame.rdi;
    const count = frame.rdx;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = process.getFile(@intCast(fd)) orelse {
        log.err("Invalid file descriptor {d}", .{fd});
        return errno.EBADF;
    };

    if (!file.handle.flags.mode.readable) return errno.EACCES;
    if (count == 0) return 0;
    if (count > std.math.maxInt(isize)) return errno.EINVAL;
    if (!validateUserRange(frame.rsi, count, .write)) return errno.EFAULT;

    const ptr: [*]u8 = @ptrFromInt(frame.rsi);
    const n = file.read(ptr[0..count]) catch |err| switch (err) {
        error.RestartableInterrupted => {
            restartable.* = true;
            return errno.EINTR;
        },
        else => return errno.convertErrorToErrno(err),
    };

    return @intCast(n);
}

// TODO: make this real preadv right now syscall will just return ESPIPE
pub fn preadv(_: *SyscallFrame) i64 {
    return errno.ESPIPE;
}

pub fn readv(frame: *SyscallFrame, restartable: *bool) i64 {
    const fd = frame.rdi;

    const count = frame.rdx;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = process.getFile(@intCast(fd)) orelse {
        log.err("Invalid file descriptor {d}", .{fd});
        return errno.EBADF;
    };

    if (!file.handle.flags.mode.readable) return errno.EACCES;

    var iov: [safety.MAX_IOVECS]File.iovec = undefined;
    const status = copyUserIovecs(frame.rsi, count, .write, &iov);

    if (status != 0) return status;
    if (count == 0) return 0;
    const total = file.readv(iov[0..count]) catch |err| switch (err) {
        error.RestartableInterrupted => {
            restartable.* = true;
            return errno.EINTR;
        },
        else => return errno.convertErrorToErrno(err),
    };

    return @intCast(total);
}

// TODO: impl this
pub fn openat(frame: *SyscallFrame) i64 {
    const dirfd: i32 = @bitCast(@as(u32, @truncate(frame.rdi)));
    const pathname_addr = frame.rsi;

    const flags_int: u32 = @truncate(frame.rdx);
    const mode: u32 = @truncate(frame.r10);
    _ = mode;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    var path_buffer: [MAX_PATH]u8 = undefined;
    const path = copyNTArray(u8, pathname_addr, &path_buffer) catch |err| {
        return if (err == error.TooManyElements) errno.ENAMETOOLONG else errno.EFAULT;
    };

    if (path.len == 0) {
        log.err("openat: path is empty", .{});
        return errno.ENOENT;
    }

    // guard since we storing a pointer and we don't want it to be changed to a invalid handle after we checked it
    const io_flags = root.io.disableInterrupts();
    defer root.io.restoreFlags(io_flags);

    const dir_handle: ?*const FS.Handle = if (path[0] != '/') blk: {
        if (dirfd == std.os.linux.AT.FDCWD) break :blk &process.cwd.handle;
        if (dirfd > std.math.maxInt(u8) or dirfd < 0) return errno.EBADF;
        if (process.getFile(@intCast(dirfd))) |file| {
            if (file.handle.metadata.kind != .directory) return errno.ENOTDIR;
            break :blk &file.handle;
        }
        return errno.EBADF;
    } else null;

    const flags: std.os.linux.O = @bitCast(flags_int);
    const access_mode = Mode{
        .readable = flags.ACCMODE == .RDONLY or flags.ACCMODE == .RDWR,
        .writeable = flags.ACCMODE == .WRONLY or flags.ACCMODE == .RDWR,
        .executable = false,
    };

    var file = (if (dir_handle) |handle| FS.getGlobal().openFrom(handle, path, access_mode) else FS.getGlobal().open(path, access_mode)) catch |err| return errno.convertErrorToErrno(err);

    if (flags.DIRECTORY and file.handle.metadata.kind != .directory) {
        file.close();
        return errno.ENOTDIR;
    }

    file.handle.flags = .{
        .mode = access_mode,
        .seekable = true,
        .nonblocking = flags.NONBLOCK,
    };

    const fd = process.fd_table.allocAndSet(file) orelse {
        file.close();
        return errno.EMFILE;
    };

    process.fd_table.setFlags2(fd, .{ .close_on_exec = flags.CLOEXEC });

    return @intCast(fd);
}

pub fn ioctl(frame: *SyscallFrame) i64 {
    const fd = frame.rdi;
    const request = frame.rsi;
    const arg = frame.rdx;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = process.getFile(@intCast(fd)) orelse {
        return errno.EBADF;
    };

    if (request > std.math.maxInt(u32)) {
        log.err("request is to big: must be within u32 limit, request: 0x{x}, {0d}", .{request});
        return errno.EINVAL;
    }

    const info = file.ioctlInfo(@intCast(request)) orelse return errno.ENOTTY;
    const access: safety.UserAccess = @fromBackingInt(@intCast(@backingInt(info.access)));
    if (!validateUserRange(arg, info.size, access)) return errno.EFAULT;

    return file.ioctl(@intCast(request), arg) catch |err| {
        log.err("Failed to ioctl file {d}: {s}", .{ fd, @errorName(err) });
        return errno.EIO;
    };
}

pub fn write(frame: *SyscallFrame, restartable: *bool) i64 {
    const fd = frame.rdi;
    const count = frame.rdx;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = process.getFile(@intCast(fd)) orelse {
        return errno.EBADF;
    };

    if (!file.handle.flags.mode.writeable) return errno.EACCES;
    if (count == 0) return 0;
    if (count > std.math.maxInt(isize)) return errno.EINVAL;
    if (!validateUserRange(frame.rsi, count, .read)) return errno.EFAULT;

    const buf: [*]const u8 = @ptrFromInt(frame.rsi);
    const written = file.write(buf[0..count]) catch |err| switch (err) {
        error.RestartableInterrupted => {
            restartable.* = true;
            return errno.EINTR;
        },
        else => return errno.convertErrorToErrno(err),
    };

    return @intCast(written);
}

pub fn writev(frame: *SyscallFrame, restartable: *bool) i64 {
    const fd = frame.rdi;
    const count = frame.rdx;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = process.getFile(@intCast(fd)) orelse {
        return errno.EBADF;
    };

    if (!file.handle.flags.mode.writeable) return errno.EACCES;

    var iov: [MAX_IOVECS]File.iovec = undefined;
    const status = copyUserIovecs(frame.rsi, count, .read, &iov);

    if (status != 0) return status;
    if (count == 0) return 0;
    const n = file.writev(iov[0..count]) catch |err| switch (err) {
        error.RestartableInterrupted => {
            restartable.* = true;
            return errno.EINTR;
        },
        else => return errno.convertErrorToErrno(err),
    };
    return @intCast(n);
}

pub const O_RDONLY = 0;
pub const O_WRONLY = 1;
pub const O_RDWR = 2;
pub const O_ACCMODE = 3;
pub const O_NONBLOCK: u32 = 1 << 11; // 0x800
pub const O_CLOEXEC: u32 = 1 << 19; // 0x80000

pub fn open(frame: *SyscallFrame) i64 {
    var path_buffer: [MAX_PATH]u8 = undefined;
    const path = copyNTArray(u8, frame.rdi, &path_buffer) catch |err| {
        return if (err == error.TooManyElements) errno.ENAMETOOLONG else errno.EFAULT;
    };

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    log.info("Opening file: {s}", .{path});

    const flags: std.os.linux.O = @bitCast(@as(u32, @intCast(frame.rsi)));

    const mode = Mode{
        .readable = flags.ACCMODE == .RDONLY or flags.ACCMODE == .RDWR,
        .writeable = flags.ACCMODE == .WRONLY or flags.ACCMODE == .RDWR,
        .executable = false,
    };
    var file = root.fs.FileSystem.getGlobal().openFrom(&process.cwd.handle, path, mode) catch |err| {
        if (err == error.FileNotFound) {
            return errno.ENOENT;
        }
        log.err("Failed to open file {s}: {s}", .{ path, @errorName(err) });
        return errno.EIO;
    };

    if (flags.DIRECTORY and file.handle.metadata.kind != .directory) {
        file.close();
        return errno.ENOTDIR;
    }

    file.handle.flags = .{
        .mode = mode,
        .nonblocking = flags.NONBLOCK,
        .seekable = true,
    };

    if (process.fd_table.allocAndSet(file)) |fd| {
        process.fd_table.setFlags2(fd, .{ .close_on_exec = flags.CLOEXEC });
        return fd;
    } else {
        file.close();
        return errno.EMFILE;
    }
}

pub fn close(frame: *SyscallFrame) i64 {
    const fd = frame.rdi;
    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    if (process.getFile(@intCast(fd)) == null) return errno.EBADF;
    process.fd_table.freeHandle(@intCast(fd));

    return 0;
}

pub fn fstat(frame: *SyscallFrame) i64 {
    if (frame.rdi > std.math.maxInt(u8)) {
        return errno.EBADF;
    }

    const fd = frame.rdi;
    const addr = frame.rsi;

    if (!validateUserRange(addr, @sizeOf(LinuxStat), .write)) {
        return errno.EFAULT;
    }

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (process.getFile(@intCast(fd))) |file| {
        const meta = file.stat();
        const dest: [*]u8 = @ptrFromInt(addr);
        const result = LinuxStat.fromMetadata(&meta) catch return errno.EOVERFLOW;
        @memcpy(dest[0..@sizeOf(LinuxStat)], std.mem.asBytes(&result));
        return 0;
    }

    return errno.EBADF;
}

pub fn lstat(frame: *SyscallFrame) i64 {
    var path_buffer: [MAX_PATH]u8 = undefined;
    const path = copyNTArray(u8, frame.rdi, &path_buffer) catch |err| {
        return if (err == error.TooManyElements) errno.ENAMETOOLONG else errno.EFAULT;
    };

    const addr = frame.rsi;

    const meta = root.fs.FileSystem.getGlobal().stat(path) catch |err| return errno.convertErrorToErrno(err);

    if (!validateUserRange(addr, @sizeOf(LinuxStat), .write)) {
        return errno.EFAULT;
    }

    const result = LinuxStat.fromMetadata(&meta) catch return errno.EOVERFLOW;
    const dest: [*]u8 = @ptrFromInt(addr);
    @memcpy(dest[0..@sizeOf(LinuxStat)], std.mem.asBytes(&result));

    return 0;
}

pub fn getcwd(frame: *SyscallFrame) i64 {
    const buf_addr = frame.rdi;
    const size = frame.rsi;

    const proc = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    const needed = proc.cwd.path.len + 1;
    if (size < needed) return errno.ERANGE;

    if (!validateUserRange(buf_addr, needed, .write)) {
        return errno.EFAULT;
    }

    const dest: [*]u8 = @ptrFromInt(buf_addr);
    @memcpy(dest[0 .. needed - 1], proc.cwd.path);
    dest[needed - 1] = 0;

    return @intCast(needed);
}

pub fn chdir(frame: *SyscallFrame) i64 {
    var path_buffer: [MAX_PATH]u8 = undefined;
    const path = copyNTArray(u8, frame.rdi, &path_buffer) catch |err| {
        return if (err == error.TooManyElements) errno.ENAMETOOLONG else errno.EFAULT;
    };

    if (path.len == 0) {
        log.err("chdir: path is empty", .{});
        return errno.ENOENT;
    }

    const proc = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    const resolved_path = FS.resolvePath(root.heap.allocator(), proc.cwd.path, path) catch |err| {
        log.err("Failed to resolve path {s}: {s}", .{ path, @errorName(err) });
        return errno.EIO;
    };
    defer root.heap.allocator().free(resolved_path);

    proc.updateCWD(root.heap.allocator(), resolved_path) catch |err| {
        log.err("Failed to update CWD to {s}: {s}", .{ resolved_path, @errorName(err) });
        return errno.EIO;
    };

    return 0;
}

pub fn getdents64(frame: *SyscallFrame) i64 {
    const dirent64 = std.os.linux.dirent64;

    const fd = frame.rdi;
    const buf_addr = frame.rsi;
    const count = frame.rdx;

    const proc = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const file = proc.getFile(@intCast(fd)) orelse {
        return errno.EBADF;
    };

    if (!file.handle.flags.mode.readable) return errno.EACCES;
    if (file.handle.metadata.kind != .directory) return errno.ENOTDIR;

    if (count == 0) return errno.EINVAL;
    if (count > std.math.maxInt(isize)) return errno.EINVAL;
    if (!validateUserRange(buf_addr, count, .write)) return errno.EFAULT;

    const buf: [*]u8 = @ptrFromInt(buf_addr);
    const slice = buf[0..count];

    if (file.dir_iterator == null) {
        file.dir_iterator = file.it() catch |err| {
            log.err("Failed to get directory iterator for fd {d}: {s}", .{ fd, @errorName(err) });
            return errno.EIO;
        };
    }
    const it = &file.dir_iterator.?;

    var total_written: usize = 0;
    while (true) {
        if (file.dir_pending == null) {
            file.dir_pending = it.next() catch |err| {
                log.err("Failed to read directory entry for fd {d}: {s}", .{ fd, @errorName(err) });
                return if (total_written > 0) @intCast(total_written) else errno.EIO;
            };
        }
        // Keep the entry (and its borrowed name) until it has been copied.
        // Do not advance the iterator while an entry is pending.
        const entry = file.dir_pending orelse break;
        const name = entry.name;
        const name_offset = @offsetOf(dirent64, "name");
        const needed_unaligned = name_offset + name.len + 1;
        const needed = std.mem.alignForward(usize, needed_unaligned, 8);

        if (needed > std.math.maxInt(u16)) {
            log.err("Directory entry too large for fd {d}: needed {d} bytes", .{ fd, needed });
            return if (total_written > 0) @intCast(total_written) else errno.E2BIG;
        }

        if (needed > slice.len - total_written) {
            // Leave pending_entry untouched for the next syscall.
            if (total_written == 0) return errno.EINVAL;
            break;
        }

        const dest = slice[total_written .. total_written + needed];

        const dirent = dirent64{
            .ino = entry.info.inode,
            .off = file.dir_offset + 1,
            .reclen = @intCast(needed),
            .type = switch (entry.info.kind) {
                .regular => std.os.linux.DT.REG,
                .directory => std.os.linux.DT.DIR,
                .character_device => std.os.linux.DT.CHR,
                .block_device => std.os.linux.DT.BLK,
                .symlink => std.os.linux.DT.LNK,
                .pipe => std.os.linux.DT.FIFO,
                .socket => std.os.linux.DT.SOCK,
            },
            .name = undefined,
        };

        @memset(dest, 0);
        @memcpy(dest[0..name_offset], std.mem.asBytes(&dirent)[0..name_offset]);
        @memcpy(dest[name_offset .. name_offset + name.len], name);

        total_written += needed;
        file.dir_offset += 1;
        file.dir_pending = null;
    }

    return @intCast(total_written);
}

pub fn fcntl(frame: *SyscallFrame) i64 {
    const fd = frame.rdi;
    const cmd = frame.rsi;
    const arg = frame.rdx;

    log.debug("fcntl: fd={d}, cmd={d}, arg={x}", .{ fd, cmd, arg });

    if (fd > std.math.maxInt(u8)) return errno.EBADF;
    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    const file = process.getFile(@intCast(fd)) orelse {
        return errno.EBADF;
    };

    switch (cmd) {
        std.os.linux.F.GETFD => {
            return @intCast(process.fd_table.getFlags(@intCast(fd)));
        },
        std.os.linux.F.SETFD => {
            if (arg > std.math.maxInt(u32)) {
                log.err("fcntl: arg is too large for SETFD: {x}", .{arg});
                return errno.EINVAL;
            }
            // TODO: support other flags
            if (arg & ~@as(u64, std.os.linux.FD_CLOEXEC) != 0) {
                log.warn("fcntl: arg has unsupported flags for SETFD: {x}", .{arg});
            }
            process.fd_table.setFlags(@intCast(fd), @intCast(arg));
            return 0;
        },
        std.os.linux.F.GETFL => {
            return if (file.handle.flags.mode.readable and file.handle.flags.mode.writeable)
                O_RDWR
            else if (file.handle.flags.mode.readable)
                O_RDONLY
            else if (file.handle.flags.mode.writeable)
                O_WRONLY
            else
                0;
        },
        else => {
            log.err("Unsupported fcntl command: {d}", .{cmd});
            return errno.EINVAL;
        },
    }
}

fn getDirHandle(process: *root.proc.Process, dirfd: i32) !*root.fs.FileSystem.Handle {
    if (dirfd == std.os.linux.AT.FDCWD) {
        return &process.cwd.handle;
    }

    if (dirfd < 0 or dirfd > std.math.maxInt(u8)) {
        return error.InvalidFileDescriptor;
    }

    const file = process.getFile(@intCast(dirfd)) orelse {
        return error.InvalidFileDescriptor;
    };

    if (file.handle.metadata.kind != .directory) {
        return error.NotDirectory;
    }

    return &file.handle;
}

pub fn newfstatat(frame: *SyscallFrame) i64 {
    const dirfd: i32 = @bitCast(@as(u32, @truncate(frame.rdi)));
    const user_path = frame.rsi;
    const statbuf = frame.rdx;
    const flags = frame.r10;

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    var path_buffer: [MAX_PATH]u8 = undefined;
    const path = copyNTArray(u8, user_path, &path_buffer) catch |err| {
        return if (err == error.ToManyElements) errno.ENAMETOOLONG else errno.EFAULT;
    };

    if (!validateUserRange(statbuf, @sizeOf(LinuxStat), .write)) {
        return errno.EFAULT;
    }

    if (dirfd > std.math.maxInt(u8)) return errno.EBADF;

    const allowed_flags: u64 = std.os.linux.AT.SYMLINK_NOFOLLOW | std.os.linux.AT.EMPTY_PATH | std.os.linux.AT.NO_AUTOMOUNT;
    if (flags & ~allowed_flags != 0) {
        log.err("newfstatat: unsupported flags: {x}", .{flags});
        return errno.EINVAL;
    }

    if (flags & std.os.linux.AT.SYMLINK_NOFOLLOW != 0) {
        log.warn("newfstatat: AT_SYMLINK_NOFOLLOW is not supported, ignoring...", .{});
    }

    const meta = blk: {
        if (flags & std.os.linux.AT.EMPTY_PATH != 0 and path.len == 0) {
            const dir_handle = getDirHandle(process, dirfd) catch |err| {
                return errno.convertErrorToErrno(err);
            };
            break :blk dir_handle.metadata;
        }

        if (path[0] == '/') {
            // abs path ignore dirfd
            break :blk root.fs.FileSystem.getGlobal().stat(path) catch |err| return errno.convertErrorToErrno(err);
        } else {
            // relative path, use dirfd
            if (dirfd == std.os.linux.AT.FDCWD) {
                break :blk root.fs.FileSystem.getGlobal().statFrom(&process.cwd.handle, path) catch |err| return errno.convertErrorToErrno(err);
            }

            if (dirfd < 0) return errno.EBADF;

            const dir = process.getFile(@intCast(dirfd)) orelse {
                return errno.EBADF;
            };

            if (dir.handle.metadata.kind != .directory) return errno.ENOTDIR;

            break :blk root.fs.FileSystem.getGlobal().statFrom(&dir.handle, path) catch |err| return errno.convertErrorToErrno(err);
        }
    };

    const result = LinuxStat.fromMetadata(&meta) catch return errno.EOVERFLOW;

    const dest: [*]u8 = @ptrFromInt(statbuf);
    @memcpy(dest[0..@sizeOf(LinuxStat)], std.mem.asBytes(&result));

    return 0;
}

pub fn pipe(frame: *SyscallFrame) i64 {
    return genericPipe(frame.rdi, 0);
}

pub fn pipe2(frame: *SyscallFrame) i64 {
    if (frame.rsi > std.math.maxInt(u32)) return errno.EINVAL;
    return genericPipe(frame.rdi, @intCast(frame.rsi));
}

// We have genericPipe to avoid code duplication between pipe and pipe2
fn genericPipe(fd_addr: usize, flags: u32) i64 {
    if (!validateUserRange(fd_addr, 2 * @sizeOf(i32), .write)) {
        log.err("FD addr for pipe is invalid: {x}, size: {d}", .{ fd_addr, 2 * @sizeOf(i32) });
        return errno.EFAULT;
    }

    const allowed_flags: u32 = O_CLOEXEC | O_NONBLOCK;
    if (flags & ~allowed_flags != 0) {
        log.err("pipe2: unsupported flags: {x}", .{flags});
        return errno.EINVAL;
    }

    const process = scheduler.getCurrentProcess() orelse {
        @branchHint(.cold);
        log.err("No current process", .{});
        return errno.EAGAIN;
    };

    const allocator = root.heap.allocator();
    const pip = allocator.create(root.fs.Pipe) catch |err| {
        log.err("Failed to allocate pipe: {s}", .{@errorName(err)});
        return errno.ENOMEM;
    };
    pip.* = .{};

    var read_file, var write_file = pip.open(allocator) catch |err| {
        log.err("Failed to open pipe ends: {s}", .{@errorName(err)});
        allocator.destroy(pip);
        return errno.ENOMEM;
    };

    if (flags & O_NONBLOCK != 0) {
        read_file.handle.flags.nonblocking = true;
        write_file.handle.flags.nonblocking = true;
    }

    const read_fd = process.fd_table.allocAndSet(read_file) orelse {
        log.err("Failed to allocate read end of pipe", .{});
        read_file.close();
        write_file.close();
        // no need to destory pip, as close will free it if both ends are closed
        return errno.EMFILE; // Too many open files
    };

    const write_fd = process.fd_table.allocAndSet(write_file) orelse {
        log.err("Failed to allocate write end of pipe", .{});
        process.fd_table.freeHandle(read_fd);
        write_file.close();
        return errno.EMFILE; // Too many open files
    };

    if (flags & O_CLOEXEC != 0) {
        process.fd_table.setFlags(read_fd, std.os.linux.FD_CLOEXEC);
        process.fd_table.setFlags(write_fd, std.os.linux.FD_CLOEXEC);
    }

    const dest: [*]align(1) i32 = @ptrFromInt(fd_addr);
    dest[0] = @intCast(read_fd);
    dest[1] = @intCast(write_fd);

    return 0;
}
