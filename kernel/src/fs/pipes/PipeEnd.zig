const Pipe = @import("../Pipe.zig");

pub const Kind = enum {
    read,
    write,
};

pipe: *Pipe,
kind: Kind,
// may need to keep track of life time?
