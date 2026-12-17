const std = @import("std");

const Self = @This();

// Real: the process user/group identity.
// Effective: the identity used for permission checks.
// Saved: an identity the process may restore after dropping its effective privileges.

ruid: u32 = 0,
euid: u32 = 0,
suid: u32 = 0,

rgid: u32 = 0,
egid: u32 = 0,
sgid: u32 = 0,

pub fn isRoot(self: Self) bool {
    return self.euid == 0;
}
