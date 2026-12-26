const std = @import("std");

const Self = @This();

pub const MAX_GROUPS = 32;

// Real: the process user/group identity.
// Effective: the identity used for permission checks.
// Saved: an identity the process may restore after dropping its effective privileges.

ruid: u32 = 0,
euid: u32 = 0,
suid: u32 = 0,

rgid: u32 = 0,
egid: u32 = 0,
sgid: u32 = 0,

sup_groups: [MAX_GROUPS]u32 = @splat(0),
sup_groups_count: u32 = 0,

pub fn init(ruid: u32, rgid: u32) Self {
    return Self{
        .ruid = ruid,
        .euid = ruid,
        .suid = ruid,

        .rgid = rgid,
        .egid = rgid,
        .sgid = rgid,

        .sup_groups = @splat(0),
        .sup_groups_count = 0,
    };
}

pub fn isRoot(self: Self) bool {
    return self.euid == 0;
}

pub inline fn getGroups(self: *const Self) []const u32 {
    return self.sup_groups[0..self.sup_groups_count];
}
