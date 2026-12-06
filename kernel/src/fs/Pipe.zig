//! This is the main pipe calss, with all the data inside of a pipe, if u want to access the Pipe Interface that uses file see "pipes/PipeInterface.zig"
const std = @import("std");
const root = @import("root");

const Allocator = std.mem.Allocator;
const File = root.fs.File;

pub const PIPE_SIZE = 4096;
pub const PIPE_BUF = 4096; // Maximum write guaranteed not to interleave.

// linux defined
pub const READ_END = 0;
pub const WRITE_END = 1;

const Self = @This();

pub const PipeEnd = @import("pipes/PipeEnd.zig");
pub const PipeInterface = @import("pipes/PipeInterface.zig");

buffer: [PIPE_SIZE]u8 = undefined,
read_pos: usize = 0,
write_pos: usize = 0,
count: usize = 0,

read_open: bool = false,
write_open: bool = false,

// I don't know if it will be smart to keep track of our pipe ends in our Pipe struct
// we already have keep track of it some what via File since our File.private is our PipeEnd
// ends: [2]?*PipeEnd
pub fn openWriteEnd(self: *Self, allocator: Allocator) !*PipeEnd {
    if (self.write_open) return error.AlreadyOpen;

    const end = try allocator.create(PipeEnd);
    end.* = PipeEnd{
        .pipe = self,
        .kind = .write,
    };

    self.write_open = true;
    return end;
}

pub fn openReadEnd(self: *Self, allocator: Allocator) !*PipeEnd {
    if (self.read_open) return error.AlreadyOpen;

    const end = try allocator.create(PipeEnd);
    end.* = PipeEnd{
        .pipe = self,
        .kind = .read,
    };

    self.read_open = true;
    return end;
}

fn convertToFile(end: *PipeEnd) File {
    return File{
        .f_ops = &PipeInterface.vtable,
        .handle = PipeInterface.getHandle(end),
        .private = @ptrCast(@alignCast(end)),
    };
}

pub fn open(self: *Self, allocator: Allocator) !struct { File, File } {
    const read_end = try self.openReadEnd(allocator);
    errdefer {
        self.read_open = false;
        allocator.destroy(read_end);
    }
    const write_end = try self.openWriteEnd(allocator);

    return .{
        convertToFile(read_end),
        convertToFile(write_end),
    };
}
