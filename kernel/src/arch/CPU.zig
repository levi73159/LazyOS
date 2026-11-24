//! generate a struct that represents a CPU
const std = @import("std");
const builtin = @import("builtin");

const Self = @This();

const Error = error{
    NotCompatible,
};

const log = std.log.scoped(.CPU);

const CpuidResults = struct {
    eax: u32,
    ebx: u32,
    ecx: u32,
    edx: u32,
};

const CpuidInfoHolder = struct {
    basic: [32]CpuidResults,
    extended: [32]CpuidResults,
};

const CpuFlags = struct {
    sse: bool,
    sse2: bool,
    sse3: bool,
    sse4_1: bool,
    sse4_2: bool,
    avx: bool,
    avx2: bool,
};

const CpuVendor = enum {
    intel,
    amd,
    unknown,
};

pub const unknown = Self{
    .vendor_str = .{0} ** 12,
    .vendor = .unknown,
    .brand_str = .{0} ** 48,
};

vendor_str: [12:0]u8,
vendor: CpuVendor,
brand_str: [48:0]u8,
// TODO: add info about TLB/caches and so on and features

inline fn as(comptime cmd: []const u8) []const u8 {
    if (builtin.cpu.arch != .x86_64)
        return cmd;

    comptime {
        return replaceAll(cmd);
    }
}

fn replaceAll(comptime s: []const u8) []const u8 {
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    var o: usize = 0;

    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], "pushf")) {
            buf[o..][0..6].* = "pushfq".*;
            i += 5;
            o += 6;
        } else if (std.mem.startsWith(u8, s[i..], "popf")) {
            buf[o..][0..5].* = "popfq".*;
            i += 4;
            o += 5;
        } else if (std.mem.startsWith(u8, s[i..], "push ")) {
            buf[o..][0..6].* = "pushq ".*;
            i += 5;
            o += 6;
        } else if (std.mem.startsWith(u8, s[i..], "pop ")) {
            buf[o..][0..5].* = "popq ".*;
            i += 4;
            o += 5;
        } else {
            buf[o] = s[i];
            i += 1;
            o += 1;
        }
    }

    return buf[0..o];
}

fn checkCompatibility() bool {
    const ID_BIT: u64 = 1 << 21;

    // get current EFLAGS
    const eflags = asm volatile (as(
            \\ pushf
            \\ pop %[out]
        )
        : [out] "=r" (-> usize),
    );

    // Invert the ID bit
    const modified = eflags ^ ID_BIT;

    // write modified EFLAGS
    asm volatile (as(
            \\ push %[in]
            \\ popf
        )
        :
        : [in] "r" (modified),
    );

    const updated = asm volatile (as(
            \\ pushf
            \\ pop %[out]
        )
        : [out] "=r" (-> usize),
    );

    // Restore the original flags (to avoid messing up system state)
    asm volatile (as(
            \\ push %[in]
            \\ popf
        )
        :
        : [in] "r" (eflags),
    );

    // If the ID bit changed, CPUID is supported
    return (updated ^ eflags) & ID_BIT != 0;
}

fn cpuid(leaf: u32, subleaf: u32) CpuidResults {
    var eax: u32 = leaf;
    var ebx: u32 = 0;
    var ecx: u32 = subleaf;
    var edx: u32 = 0;
    asm volatile (
        \\ cpuid
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (leaf),
          [subleaf] "{ecx}" (subleaf),
    );

    return .{
        .eax = eax,
        .ebx = ebx,
        .ecx = ecx,
        .edx = edx,
    };
}

pub fn init() Error!Self {
    if (!checkCompatibility()) {
        return error.NotCompatible;
    }
    @import("fpu.zig").init();

    var self = std.mem.zeroes(Self);
    var rawinfo = std.mem.zeroes(CpuidInfoHolder);

    fillRawInfo(&rawinfo);
    fillCpuInfo(&rawinfo, &self);

    return self;
}

fn fillRawInfo(info: *CpuidInfoHolder) void {
    for (0..info.basic.len) |i| {
        info.basic[i] = cpuid(@intCast(i), 0);
        info.extended[i] = cpuid(@intCast(0x8000_0000 + i), 0);
    }
}

fn fillCpuInfo(info: *const CpuidInfoHolder, self: *Self) void {
    const vendor_info = info.basic[0];
    @memcpy(self.vendor_str[0..][0..4], @as([*]const u8, @ptrCast(&vendor_info.ebx)));
    @memcpy(self.vendor_str[4..][0..4], @as([*]const u8, @ptrCast(&vendor_info.edx)));
    @memcpy(self.vendor_str[8..][0..4], @as([*]const u8, @ptrCast(&vendor_info.ecx)));
    self.vendor_str[12] = 0;

    const VendorMatchTable = struct { key: []const u8, vendor: CpuVendor };
    const vendor_matches = [_]VendorMatchTable{
        .{ .key = "GenuineIntel", .vendor = .intel },
        .{ .key = "AuthenticAMD", .vendor = .amd },
    };

    inline for (vendor_matches) |match| {
        if (std.mem.eql(u8, self.vendor_str[0..], match.key)) {
            self.vendor = match.vendor;
            break;
        }
    } else {
        log.warn("Unknown CPU vendor: {s}", .{self.vendor_str[0..]});
        self.vendor = .unknown;
    }

    log.info("vendor: {s} enum({s})", .{ self.vendor_str[0..], @tagName(self.vendor) });

    // brand string available in leaves 0x8000_0002 to 0x8000_0004
    if (info.extended[0].eax >= 0x8000_0004) {
        for (2..5) |index| {
            const leaf = info.extended[index];
            log.debug("inedx: {}", .{index});

            const offset = (index - 2) * @sizeOf(@TypeOf(leaf));

            @memcpy(self.brand_str[offset + 0 ..][0..4], @as([*]const u8, @ptrCast(&leaf.eax)));
            @memcpy(self.brand_str[offset + 4 ..][0..4], @as([*]const u8, @ptrCast(&leaf.ebx)));
            @memcpy(self.brand_str[offset + 8 ..][0..4], @as([*]const u8, @ptrCast(&leaf.ecx)));
            @memcpy(self.brand_str[offset + 12 ..][0..4], @as([*]const u8, @ptrCast(&leaf.edx)));
        }

        self.brand_str[48] = 0;
        log.info("brand: {s}", .{self.brand_str[0..]});
    } else {
        log.warn("brand: unknown", .{});
    }
}
