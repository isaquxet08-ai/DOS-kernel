// Shared ABI between MiniOS kernel and applications.
// Applications find this table via a UEFI ConfigurationTable with a
// custom GUID, so no linker tricks or fixed addresses are needed.
//
// ABI history: new fields are APPENDED, so old programs keep working.
//   v1: putc..uptime + magic
//   v2: version, args, gettime
//   v3: fscreate, fsdelete   (write files to A:\ )

const std = @import("std");

pub const MiniTime = extern struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};

pub const Syscalls = extern struct {
    // ---- v1 fields (frozen layout) ----
    putc: *const fn (ch: u8) callconv(.C) void,
    puts: *const fn (s: [*:0]const u8) callconv(.C) void,
    newline: *const fn () callconv(.C) void,
    clear: *const fn () callconv(.C) void,
    setcolor: *const fn (fg: u8, bg: u8) callconv(.C) void,
    getc: *const fn () callconv(.C) u8,
    exit: *const fn () callconv(.C) void,
    uptime: *const fn () callconv(.C) u64,
    magic: u64 = 0x4D494E494F533031, // "MINIOS01"

    // ---- v2 fields (appended) ----
    version: u64 = 3,
    args: *const fn () callconv(.C) [*:0]const u8,
    gettime: *const fn (out: *MiniTime) callconv(.C) void,

    // ---- v3 fields (appended) ----
    // Write a file into the root directory (A:\). Overwrites if it exists.
    // Returns 0 on success, otherwise the UEFI status code.
    fscreate: *const fn (name: [*:0]const u8, data: [*]const u8, len: usize) callconv(.C) u64,
    // Delete a file from the root directory. Returns 0 on success.
    fsdelete: *const fn (name: [*:0]const u8) callconv(.C) u64,
};

// GUID that identifies our syscall table in the UEFI configuration table.
// {8A6F3B21-4C2D-4E7A-9F18-2D5C8B1A0E44}
pub const guid = std.os.uefi.Guid{
    .time_low = 0x8A6F3B21,
    .time_mid = 0x4C2D,
    .time_high_and_version = 0x4E7A,
    .clock_seq_high_and_reserved = 0x9F,
    .clock_seq_low = 0x18,
    .node = .{ 0x2D, 0x5C, 0x8B, 0x1A, 0x0E, 0x44 },
};

// Look up the syscall table from the UEFI system table.
pub fn getSyscalls() ?*const Syscalls {
    const st = std.os.uefi.system_table;
    var i: usize = 0;
    while (i < st.number_of_table_entries) : (i += 1) {
        const entry = &st.configuration_table[i];
        if (std.mem.eql(u8, std.mem.asBytes(&entry.vendor_guid), std.mem.asBytes(&guid))) {
            return @alignCast(@ptrCast(entry.vendor_table));
        }
    }
    return null;
}
