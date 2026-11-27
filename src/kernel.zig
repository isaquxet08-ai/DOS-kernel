// MiniOS v2 - a DOS-like shell running on UEFI firmware
// Target: x86_64-uefi
//
// New in v2:
//   - Syscall table published via UEFI ConfigurationTable
//   - Loads and runs applications (HELLO.COM etc) from the FAT filesystem
//   - Interactive shell: DIR, TYPE, HELP, CLS, REBOOT, EXIT, <program>

const std = @import("std");
const uefi = std.os.uefi;
const abi = @import("syscalls.zig");
const gui = @import("gui.zig");
const gop = @import("gop.zig");
const boot = @import("boot.zig");

// ---------- serial console (COM1) ----------
// A serial log is the only debugging channel that survives a triple fault:
// the VM's screen dies, but the file keeps whatever was written.

fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[val], %[port]"
        :
        : [val] "{al}" (value),
          [port] "{dx}" (port),
        : "memory"
    );
}

fn inb(port: u16) u8 {
    return asm volatile ("inb %[port], %[result]"
        : [result] "={al}" (-> u8),
        : [port] "{dx}" (port),
    );
}

// Flip to true only after the VM really exposes COM1; writing to a port the
// hypervisor has not wired up upsets the firmware.
const serial_enabled = false;

fn serialInit() void {
    outb(0x3F9, 0x00); // no interrupts
    outb(0x3FB, 0x80); // DLAB on
    outb(0x3F8, 0x01); // divisor 1 = 115200
    outb(0x3F9, 0x00);
    outb(0x3FB, 0x03); // 8N1
    outb(0x3FA, 0xC7); // FIFO on, clear
    outb(0x3FC, 0x0B); // DTR + RTS
}

fn serialPutc(c: u8) void {
    if (!serial_enabled) return;
    var spins: usize = 0;
    while ((inb(0x3FD) & 0x20) == 0 and spins < 200000) : (spins += 1) {}
    outb(0x3F8, c);
}

fn serialPuts(s: []const u8) void {
    if (!serial_enabled) return;
    for (s) |c| {
        if (c == '\n') serialPutc('\r');
        serialPutc(c);
    }
}

fn serialHex(v: u64) void {
    if (!serial_enabled) return;
    const hex = "0123456789ABCDEF";
    serialPuts("0x");
    var shift: u6 = 60;
    while (true) {
        serialPutc(hex[@intCast((v >> shift) & 0xF)]);
        if (shift == 0) break;
        shift -= 4;
    }
}

// ---------- console helpers ----------

fn con() *const uefi.protocol.SimpleTextOutput {
    return uefi.system_table.con_out.?;
}

const FG_WHITE: usize = 0x0F;
const FG_CYAN: usize = 0x0B;
const FG_GREEN: usize = 0x0A;
const FG_YELLOW: usize = 0x0E;
const FG_RED: usize = 0x0C;
const BG_BLACK: usize = 0x00;

fn attr(fg: usize, bg: usize) usize {
    return fg | (bg << 4);
}

// ---------- terminal buffer (GUI DOS prompt) ----------
// With term_mode on, put/putln write into this character grid instead of the
// firmware console, so every existing command works inside a window unchanged.

const TERM_COLS = 92;
const TERM_ROWS = 26;

var term_mode = false;
var term_chars: [TERM_ROWS][TERM_COLS]u8 = undefined;
var term_attrs: [TERM_ROWS][TERM_COLS]u32 = undefined;
var term_cx: usize = 0;
var term_cy: usize = 0;
var term_color: u32 = 0xFFFFFF;
var term_origin_x: i32 = 0;
var term_origin_y: i32 = 0;
var term_dirty = true;

fn paletteColor(fg: usize) u32 {
    return switch (fg) {
        FG_CYAN => 0x00FFFF,
        FG_GREEN => 0x00FF00,
        FG_YELLOW => 0xFFFF00,
        FG_RED => 0xFF0000,
        else => 0xFFFFFF,
    };
}

fn termClear() void {
    for (0..TERM_ROWS) |r| {
        for (0..TERM_COLS) |c| {
            term_chars[r][c] = ' ';
            term_attrs[r][c] = 0xFFFFFF;
        }
    }
    term_cx = 0;
    term_cy = 0;
    term_dirty = true;
}

fn termNewline() void {
    term_cx = 0;
    if (term_cy + 1 < TERM_ROWS) {
        term_cy += 1;
    } else {
        var r: usize = 1;
        while (r < TERM_ROWS) : (r += 1) {
            term_chars[r - 1] = term_chars[r];
            term_attrs[r - 1] = term_attrs[r];
        }
        for (0..TERM_COLS) |c| {
            term_chars[TERM_ROWS - 1][c] = ' ';
            term_attrs[TERM_ROWS - 1][c] = 0xFFFFFF;
        }
    }
    term_dirty = true;
}

fn termPutc(ch: u8, color: u32) void {
    if (ch == '\r') return;
    if (ch == '\n') {
        termNewline();
        return;
    }
    if (term_cx >= TERM_COLS) termNewline();
    term_chars[term_cy][term_cx] = ch;
    term_attrs[term_cy][term_cx] = color;
    term_cx += 1;
    term_dirty = true;
}

fn termPuts(s: []const u8, color: u32) void {
    for (s) |c| termPutc(c, color);
}

fn termRender() void {
    // Wipe the whole client area first: a grid smaller than the window would
    // otherwise let old screen content show through on the right/bottom.
    gop.fillRect(term_origin_x - 6, term_origin_y - 6, gui.client_w, gui.client_h, 0x000000);
    for (0..TERM_ROWS) |r| {
        const y = term_origin_y + @as(i32, @intCast(r)) * 16;
        for (0..TERM_COLS) |c| {
            const x = term_origin_x + @as(i32, @intCast(c)) * 8;
            gop.fillRect(x, y, 8, 16, 0x000000);
            gop.drawChar(x, y, term_chars[r][c], term_attrs[r][c]);
        }
    }
    term_dirty = false;
}

fn put(s: []const u8) void {
    var buf: [256:0]u16 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == 0 or n >= buf.len - 1) break;
        buf[n] = c;
        n += 1;
    }
    buf[n] = 0;
    _ = con().outputString(&buf);
}

fn putln(s: []const u8) void {
    if (term_mode) {
        termPuts(s, term_color);
        termNewline();
        return;
    }
    put(s);
    const nl = [3:0]u16{ '\r', '\n', 0 };
    _ = con().outputString(&nl);
}

/// Single character through the same redirection as put/putln.
fn putChar(ch: u8) void {
    if (term_mode) {
        termPutc(ch, term_color);
        return;
    }
    var cb: [2:0]u16 = .{ ch, 0 };
    _ = con().outputString(&cb);
}

fn putUtf16(s: []const u16) void {
    if (term_mode) {
        for (s) |c| {
            if (c == 0) break;
            termPutc(if (c < 128) @intCast(c) else '?', term_color);
        }
        return;
    }
    var buf: [256:0]u16 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == 0 or n >= buf.len - 1) break;
        buf[n] = if (c < 128) c else '?';
        n += 1;
    }
    buf[n] = 0;
    _ = con().outputString(&buf);
}

fn printHex(value: u64) void {
    const hex = "0123456789ABCDEF";
    var buf: [18]u8 = undefined;
    buf[0] = '0';
    buf[1] = 'x';
    var v = value;
    var i: usize = 18;
    while (i > 2) {
        i -= 1;
        buf[i] = hex[@intCast(v & 0xF)];
        v >>= 4;
    }
    put(buf[2..]);
}

fn printDec(value: u64) void {
    var buf: [20]u8 = undefined;
    var v = value;
    if (v == 0) {
        put("0");
        return;
    }
    var i: usize = 20;
    while (v > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
    put(buf[i..]);
}

fn clearScreen() void {
    _ = con().clearScreen();
}

fn setColor(fg: usize, bg: usize) void {
    term_color = paletteColor(fg);
    if (term_mode) return;
    _ = con().setAttribute(attr(fg, bg));
}

// ---------- keyboard ----------

fn readKey() ?uefi.protocol.SimpleTextInput.Key.Input {
    const con_in = uefi.system_table.con_in orelse return null;
    var events = [_]uefi.Event{con_in.wait_for_key};
    var index: usize = 0;
    _ = uefi.system_table.boot_services.?.waitForEvent(1, &events, &index);
    var key: uefi.protocol.SimpleTextInput.Key.Input = undefined;
    if (con_in.readKeyStroke(&key) == .Success) return key;
    return null;
}

fn readLine(buf: []u8) usize {
    var n: usize = 0;
    while (n < buf.len - 1) {
        const k = readKey() orelse continue;
        if (k.unicode_char == '\r' or k.unicode_char == '\n') break;
        if (k.unicode_char == 0x08) {
            if (n > 0) {
                n -= 1;
                put("\x08 \x08");
            }
            continue;
        }
        if (k.unicode_char >= 32 and k.unicode_char < 127) {
            buf[n] = @intCast(k.unicode_char);
            n += 1;
            var ch: [2:0]u16 = .{ k.unicode_char, 0 };
            _ = con().outputString(&ch);
        }
    }
    buf[n] = 0;
    putln("");
    return n;
}

// ---------- syscall implementations ----------

fn sysPutc(ch: u8) callconv(.C) void {
    if (term_mode) {
        termPutc(ch, term_color);
        return;
    }
    var b: [2:0]u16 = .{ ch, 0 };
    _ = con().outputString(&b);
}

fn sysPuts(s: [*:0]const u8) callconv(.C) void {
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) sysPutc(s[i]);
}

fn sysNewline() callconv(.C) void {
    if (term_mode) {
        termNewline();
        return;
    }
    const nl = [3:0]u16{ '\r', '\n', 0 };
    _ = con().outputString(&nl);
}

fn sysClear() callconv(.C) void {
    if (term_mode) {
        termClear();
        return;
    }
    _ = con().clearScreen();
}

fn sysSetColor(fg: u8, bg: u8) callconv(.C) void {
    if (term_mode) {
        term_color = paletteColor(@intCast(fg));
        return;
    }
    _ = con().setAttribute(attr(fg, bg));
}

fn sysGetc() callconv(.C) u8 {
    const k = readKey() orelse return 0;
    return @truncate(k.unicode_char);
}

fn sysExit() callconv(.C) void {}

fn sysUptime() callconv(.C) u64 {
    return 0;
}

// v2 syscalls
var g_args: [256]u8 = [_]u8{0} ** 256;

fn sysArgs() callconv(.C) [*:0]const u8 {
    return @ptrCast(&g_args);
}

fn sysGettime(out: *abi.MiniTime) callconv(.C) void {
    var t: uefi.Time = undefined;
    if (uefi.system_table.runtime_services.getTime(&t, null) == .Success) {
        out.year = t.year;
        out.month = t.month;
        out.day = t.day;
        out.hour = t.hour;
        out.minute = t.minute;
        out.second = t.second;
    } else {
        out.* = .{ .year = 0, .month = 0, .day = 0, .hour = 0, .minute = 0, .second = 0 };
    }
}

var g_syscalls: abi.Syscalls = .{
    .putc = sysPutc,
    .puts = sysPuts,
    .newline = sysNewline,
    .clear = sysClear,
    .setcolor = sysSetColor,
    .getc = sysGetc,
    .exit = sysExit,
    .uptime = sysUptime,
    .magic = 0x4D494E494F533031,
    .version = 3,
    .args = sysArgs,
    .gettime = sysGettime,
    .fscreate = sysFscreate,
    .fsdelete = sysFsdelete,
};

// ---------- filesystem / drives ----------

const MAX_DRIVES = 4; // A: .. D:

var drives: [MAX_DRIVES]?*const uefi.protocol.File = .{ null, null, null, null };
var cur_drive: usize = 0;

fn driveLetter(idx: usize) u8 {
    return 'A' + @as(u8, @intCast(idx));
}

fn curRoot() ?*const uefi.protocol.File {
    if (cur_drive >= MAX_DRIVES) return null;
    return drives[cur_drive];
}

fn hasEntry(dir: *const uefi.protocol.File, name: []const u8) bool {
    var name16: [256]u16 = undefined;
    var probe: *const uefi.protocol.File = undefined;
    if (dir.open(&probe, asciiToUtf16(name, &name16), FILE_MODE_READ, 0) != .Success) return false;
    _ = probe.close();
    return true;
}

// Walk every FAT volume once and classify them:
//   BIN\ present        -> A: (system disk, the 1.44 MB floppy)
//   MINIOS.SYS present  -> C: (data disk, our 64 MB FAT16 volume)
// Volumes we do not recognise are closed again.
fn initFilesystem() bool {
    const bs = uefi.system_table.boot_services orelse return false;

    var count: usize = 0;
    var handles_ptr: [*]uefi.Handle = undefined;
    const ls = bs.locateHandleBuffer(.ByProtocol, @alignCast(&uefi.protocol.SimpleFileSystem.guid), null, &count, &handles_ptr);
    if (ls != .Success or count == 0) {
        putln("WARN: no FAT filesystems found");
        return false;
    }

    var found = false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        var iface: ?*anyopaque = null;
        if (bs.handleProtocol(handles_ptr[i], @alignCast(&uefi.protocol.SimpleFileSystem.guid), &iface) != .Success) continue;
        if (iface == null) continue;

        const fs: *const uefi.protocol.SimpleFileSystem = @ptrCast(@alignCast(iface.?));
        var root: *const uefi.protocol.File = undefined;
        if (fs.openVolume(&root) != .Success) continue;

        if (drives[0] == null and hasEntry(root, "BIN")) {
            drives[0] = root;
            found = true;
            continue;
        }
        if (drives[2] == null and hasEntry(root, "MINIOS.SYS")) {
            drives[2] = root;
            found = true;
            continue;
        }
        _ = root.close();
    }

    if (!found) {
        putln("WARN: no MiniOS volume found");
        return false;
    }

    // When the data disk is present, start there - it is the roomy one.
    if (drives[2] != null) cur_drive = 2;
    return true;
}

fn asciiToUtf16(src: []const u8, dst: []u16) [*:0]const u16 {
    var i: usize = 0;
    while (i < src.len and i < dst.len - 1) : (i += 1) dst[i] = src[i];
    dst[i] = 0;
    return @ptrCast(dst.ptr);
}

fn readFileToBuffer(name: [*:0]const u16, buf: []u8) ?usize {
    const root = curRoot() orelse return null;
    var file: *const uefi.protocol.File = undefined;
    if (root.open(&file, name, 1, 0) != .Success) return null;
    defer _ = file.close();
    var size: usize = buf.len;
    if (file.read(&size, buf.ptr) != .Success) return null;
    return size;
}

// Read a file from A:\BIN (where all our apps live), regardless of the
// current drive, so programs can be started from anywhere.
fn readBinFile(name: []const u8, buf: []u8) ?usize {
    const root = drives[0] orelse curRoot() orelse return null;
    var bin_path: [256]u16 = undefined;
    var bin: *const uefi.protocol.File = undefined;
    if (root.open(&bin, asciiToUtf16("BIN", &bin_path), 1, 0) != .Success) return null;
    defer _ = bin.close();

    var name16: [256]u16 = undefined;
    var file: *const uefi.protocol.File = undefined;
    if (bin.open(&file, asciiToUtf16(name, &name16), 1, 0) != .Success) return null;
    defer _ = file.close();

    var size: usize = buf.len;
    if (file.read(&size, buf.ptr) != .Success) return null;
    return size;
}

// ---------- current directory ----------
// Only two levels exist (A:\ and A:\BIN), so the path is one component.
var cwd: [64]u8 = [_]u8{0} ** 64;
var cwd_len: usize = 0;

fn cwdLabel() void {
    var head: [3]u8 = .{ driveLetter(cur_drive), ':', '\\' };
    put(&head);
    if (cwd_len > 0) {
        put(cwd[0..cwd_len]);
        put("\\");
    }
}

// Resolve `arg` into a normalized absolute path (no leading separator).
//   - relative paths start from the current directory
//   - ".." pops one component, "." and empty parts are skipped
//   - leading "\" makes it absolute
// Returns the length written to `out`, or null when the path is too deep.
fn resolvePath(arg: []const u8, out: *[128]u8) ?usize {
    const max_depth = 16;
    var stack: [max_depth][]const u8 = undefined;
    var depth: usize = 0;

    if (arg.len == 0 or (arg[0] != '\\' and arg[0] != '/')) {
        var it0 = std.mem.splitScalar(u8, cwd[0..cwd_len], '\\');
        while (it0.next()) |part| {
            if (part.len == 0) continue;
            if (depth >= max_depth) return null;
            stack[depth] = part;
            depth += 1;
        }
    }

    var it = std.mem.splitAny(u8, arg, "\\/");
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth > 0) depth -= 1;
            continue;
        }
        if (depth >= max_depth) return null;
        stack[depth] = part;
        depth += 1;
    }

    var n: usize = 0;
    for (stack[0..depth], 0..) |part, idx| {
        if (idx > 0) {
            if (n >= out.len) return null;
            out[n] = '\\';
            n += 1;
        }
        for (part) |c| {
            if (n >= out.len) return null;
            out[n] = std.ascii.toUpper(c);
            n += 1;
        }
    }
    return n;
}

const FILE_MODE_READ: u64 = 0x0000000000000001;
const FILE_MODE_WRITE: u64 = 0x0000000000000002;
const FILE_MODE_CREATE: u64 = 0x8000000000000000;
// UEFI requires READ whenever WRITE or CREATE is set, otherwise Open()
// fails with EFI_INVALID_PARAMETER (0x8000000000000002).
const FILE_MODE_RW: u64 = FILE_MODE_READ | FILE_MODE_WRITE;
// EFI_FILE_ARCHIVE - the usual attribute for a regular data file.
const FILE_ATTR_ARCHIVE: u64 = 0x20;

fn readFileIn(dir: *const uefi.protocol.File, name: []const u8, buf: []u8) ?usize {
    var name16: [256]u16 = undefined;
    var file: *const uefi.protocol.File = undefined;
    if (dir.open(&file, asciiToUtf16(name, &name16), FILE_MODE_READ, 0) != .Success) return null;
    defer _ = file.close();
    var size: usize = buf.len;
    if (file.read(&size, buf.ptr) != .Success) return null;
    return size;
}

// Read a file by path, relative to the current directory or absolute.
fn readRootFile(name: []const u8, buf: []u8) ?usize {
    const root = curRoot() orelse return null;
    var resolved: [128]u8 = undefined;
    const n = resolvePath(name, &resolved) orelse return null;
    if (n == 0) return null;
    return readFileIn(root, resolved[0..n], buf);
}

// UEFI's CREATE flag opens an existing file without truncating it, so we
// delete first and then create — that gives clean overwrite semantics.
fn writeFileIn(dir: *const uefi.protocol.File, name: []const u8, data: [*]const u8, len: usize) u64 {
    var name16: [256]u16 = undefined;
    const path = asciiToUtf16(name, &name16);

    var old: *const uefi.protocol.File = undefined;
    if (dir.open(&old, path, FILE_MODE_RW, 0) == .Success) {
        _ = old.delete();
    }

    var file: *const uefi.protocol.File = undefined;
    const st = dir.open(&file, path, FILE_MODE_CREATE | FILE_MODE_RW, FILE_ATTR_ARCHIVE);
    if (st != .Success) return @intFromEnum(st);

    var sz: usize = len;
    const ws = file.write(&sz, data);
    _ = file.flush();
    _ = file.close();
    if (ws != .Success) return @intFromEnum(ws);
    return 0;
}

// Write a file by path (relative to cwd or absolute), overwriting.
fn writeRootFile(name: []const u8, data: [*]const u8, len: usize) u64 {
    const root = curRoot() orelse return 1;
    var resolved: [128]u8 = undefined;
    const n = resolvePath(name, &resolved) orelse return 3;
    if (n == 0) return 4;
    return writeFileIn(root, resolved[0..n], data, len);
}

fn deleteFileIn(dir: *const uefi.protocol.File, name: []const u8) u64 {
    var name16: [256]u16 = undefined;
    var file: *const uefi.protocol.File = undefined;
    const st = dir.open(&file, asciiToUtf16(name, &name16), FILE_MODE_RW, 0);
    if (st != .Success) return @intFromEnum(st);
    const ds = file.delete();
    if (ds != .Success) return @intFromEnum(ds);
    return 0;
}

fn deleteRootFile(name: []const u8) u64 {
    const root = curRoot() orelse return 1;
    var resolved: [128]u8 = undefined;
    const n = resolvePath(name, &resolved) orelse return 3;
    if (n == 0) return 4;
    return deleteFileIn(root, resolved[0..n]);
}

// v3 syscalls
fn sysFscreate(name: [*:0]const u8, data: [*]const u8, len: usize) callconv(.C) u64 {
    var i: usize = 0;
    var name_slice: [256]u8 = undefined;
    while (i < name_slice.len - 1 and name[i] != 0) : (i += 1) name_slice[i] = name[i];
    return writeRootFile(name_slice[0..i], data, len);
}

fn sysFsdelete(name: [*:0]const u8) callconv(.C) u64 {
    var i: usize = 0;
    var name_slice: [256]u8 = undefined;
    while (i < name_slice.len - 1 and name[i] != 0) : (i += 1) name_slice[i] = name[i];
    return deleteRootFile(name_slice[0..i]);
}

// ---------- run an application ----------

const APP_BUFFER_SIZE: usize = 1024 * 1024;

fn runProgram(name: []const u8) void {
    const bs = uefi.system_table.boot_services.?;

    // Allocate the load buffer from UEFI pool so the kernel image itself
    // stays small (a static 1 MB array would be zero-filled into the PE).
    var buf_ptr: [*]align(8) u8 = undefined;
    const alloc_st = bs.allocatePool(.LoaderData, APP_BUFFER_SIZE, &buf_ptr);
    if (alloc_st != .Success) {
        setColor(FG_RED, BG_BLACK);
        putln("Out of memory.");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }
    defer _ = bs.freePool(buf_ptr);
    const buf = buf_ptr[0..APP_BUFFER_SIZE];

    // Look in the current directory first, then fall back to BIN\.
    var maybe_size = readRootFile(name, buf);
    if (maybe_size == null) maybe_size = readBinFile(name, buf);
    if (maybe_size == null) {
        setColor(FG_RED, BG_BLACK);
        put("File not found: ");
        put(name);
        putln("");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }
    const size = maybe_size.?;
    if (size < 2 or buf[0] != 'M' or buf[1] != 'Z') {
        setColor(FG_RED, BG_BLACK);
        putln("Not a valid PE program (no MZ header).");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }

    var image_handle: ?uefi.Handle = null;
    const ls = bs.loadImage(false, uefi.handle, null, buf.ptr, size, &image_handle);
    if (ls != .Success or image_handle == null) {
        setColor(FG_RED, BG_BLACK);
        put("Load failed (status ");
        printHex(@intFromEnum(ls));
        putln(")");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }

    setColor(FG_GREEN, BG_BLACK);
    put("Running ");
    put(name);
    putln(" ...");
    setColor(FG_WHITE, BG_BLACK);

    _ = bs.startImage(image_handle.?, null, null);
    _ = bs.unloadImage(image_handle.?);
    putln("");
}

// Route a shell command to MBOX.COM, passing the whole command line via args.
fn launchMbox(cmd: []const u8) void {
    var i: usize = 0;
    while (i < cmd.len and i < g_args.len - 1) : (i += 1) g_args[i] = cmd[i];
    g_args[i] = 0;
    runProgram("MBOX.COM");
}

// ---------- shell commands ----------

fn cmdHelp() void {
    setColor(FG_CYAN, BG_BLACK);
    putln("Commands:");
    setColor(FG_WHITE, BG_BLACK);
    putln("  A: / C:       switch drive (A:=floppy, C:=data disk)");
    putln("  DIR [path]    list a directory");
    putln("  CD <dir>      change directory (CD .. or CD \\ = root)");
    putln("  TYPE <file>   show a text file (CAT also works)");
    putln("  EDIT <file>   create/overwrite a text file (end with '.')");
    putln("  DEL <file>    delete a file");
    putln("  <name>        run a program from BIN\\, e.g. HELLO.COM");
    putln("  SYSINFO       firmware info");
    putln("  GUI           Windows 3.1 style desktop");
    putln("  NETINFO       network interfaces");
    putln("  KERNELMODE    release the firmware (one way)");
    putln("  DOS           shell inside a GUI window");
    putln("  CLS           clear screen");
    putln("  REBOOT        restart");
    putln("  EXIT          back to UEFI Shell");
    putln("");
}

// Print one directory's entries, skipping the "." and ".." pseudo-entries.
fn listDir(dir: *const uefi.protocol.File) void {
    while (true) {
        var info: [2048]u8 align(8) = undefined;
        var sz: usize = info.len;
        const rs = dir.read(&sz, &info);
        if (rs != .Success or sz == 0) break;
        // EFI_FILE_INFO: Size(8) FileSize(8) PhysicalSize(8)
        // CreateTime(16) LastAccess(16) LastWrite(16) Attr(8) = FileName @ 80
        const np: [*]const u16 = @ptrCast(@alignCast(info[80..].ptr));
        if (np[0] == '.' and (np[1] == 0 or (np[1] == '.' and np[2] == 0))) continue;
        put("  ");
        var j: usize = 0;
        while (j < 64 and np[j] != 0) : (j += 1) {
            putChar(if (np[j] < 128) @intCast(np[j]) else '?');
        }
        putln("");
    }
}

fn cmdDir(arg: []const u8) void {
    const root = curRoot() orelse {
        putln("No filesystem.");
        return;
    };

    // Target is the current directory unless a path is given.
    var path_buf: [128]u8 = undefined;
    var dir_path: []const u8 = cwd[0..cwd_len];
    if (arg.len > 0) {
        const n = resolvePath(arg, &path_buf) orelse {
            putln("Path too deep.");
            return;
        };
        dir_path = path_buf[0..n];
    }

    var dir: *const uefi.protocol.File = root;
    var owned = false;
    if (dir_path.len > 0) {
        var c16: [256]u16 = undefined;
        if (root.open(&dir, asciiToUtf16(dir_path, &c16), FILE_MODE_READ, 0) != .Success) {
            setColor(FG_RED, BG_BLACK);
            put("Not found: ");
            putln(arg);
            setColor(FG_WHITE, BG_BLACK);
            return;
        }
        owned = true;
    }
    defer {
        if (owned) _ = dir.close();
    }

    setColor(FG_CYAN, BG_BLACK);
    put(" Directory of ");
    var head: [3]u8 = .{ driveLetter(cur_drive), ':', '\\' };
    put(&head);
    if (dir_path.len > 0) {
        put(dir_path);
        put("\\");
    }
    putln("");
    setColor(FG_WHITE, BG_BLACK);
    putln("");

    listDir(dir);
    putln("");
}

fn cmdType(name: []const u8) void {
    var buf: [8192]u8 = undefined;
    const n = readRootFile(name, &buf) orelse readBinFile(name, &buf) orelse {
        setColor(FG_RED, BG_BLACK);
        put("File not found: ");
        put(name);
        putln("");
        setColor(FG_WHITE, BG_BLACK);
        return;
    };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const c = buf[i];
        if (c == '\r') continue;
        if (c == '\n') {
            putln("");
            continue;
        }
        putChar(c);
    }
    putln("");
}

// A tiny line editor: every entered line is appended, a lone "." saves.
fn cmdEdit(name: []const u8) void {
    if (curRoot() == null) {
        putln("No filesystem.");
        return;
    }
    var buf: [4096]u8 = undefined;
    var total: usize = 0;

    setColor(FG_CYAN, BG_BLACK);
    put("EDIT ");
    put(name);
    putln(" - type lines, a single '.' saves and exits");
    setColor(FG_WHITE, BG_BLACK);

    var linebuf: [256]u8 = undefined;
    var linenum: u64 = 1;
    while (true) {
        setColor(FG_YELLOW, BG_BLACK);
        put("  ");
        printDec(linenum);
        put("> ");
        setColor(FG_WHITE, BG_BLACK);

        const n = readLine(&linebuf);
        if (n == 1 and linebuf[0] == '.') break;
        if (total + n + 2 > buf.len) {
            setColor(FG_RED, BG_BLACK);
            putln("Buffer full - saving what we have.");
            setColor(FG_WHITE, BG_BLACK);
            break;
        }
        for (linebuf[0..n]) |c| {
            buf[total] = c;
            total += 1;
        }
        buf[total] = '\r';
        total += 1;
        buf[total] = '\n';
        total += 1;
        linenum += 1;
    }

    if (total == 0) {
        putln("Empty file - nothing written.");
        return;
    }

    const st = writeRootFile(name, &buf, total);
    if (st == 0) {
        setColor(FG_GREEN, BG_BLACK);
        put("Saved ");
        printDec(total);
        put(" bytes to ");
        cwdLabel();
        put(name);
        putln("");
    } else {
        setColor(FG_RED, BG_BLACK);
        put("Write failed, status ");
        printHex(st);
        putln("");
    }
    setColor(FG_WHITE, BG_BLACK);
}

fn cmdDel(name: []const u8) void {
    if (curRoot() == null) {
        putln("No filesystem.");
        return;
    }
    const st = deleteRootFile(name);
    if (st == 0) {
        setColor(FG_GREEN, BG_BLACK);
        put("Deleted ");
        cwdLabel();
        put(name);
        putln("");
    } else {
        setColor(FG_RED, BG_BLACK);
        put("Cannot delete A:\\");
        put(name);
        put("  (status ");
        printHex(st);
        putln(")");
    }
    setColor(FG_WHITE, BG_BLACK);
}

// CD — supports "CD EFI\BOOT", "CD \EFI\BOOT", "CD ..", "CD ..\BIN",
// "CD ." and bare "CD" (which prints the current directory).
fn cmdCd(arg: []const u8) void {
    const root = curRoot() orelse {
        putln("No filesystem.");
        return;
    };

    if (arg.len == 0) {
        // DOS behaviour: show where we are.
        cwdLabel();
        putln("");
        return;
    }

    var resolved: [128]u8 = undefined;
    const n = resolvePath(arg, &resolved) orelse {
        setColor(FG_RED, BG_BLACK);
        putln("Path too deep.");
        setColor(FG_WHITE, BG_BLACK);
        return;
    };

    if (n == 0) {
        cwd_len = 0;
        return;
    }

    // The target must exist and be a directory.
    var name16: [256]u16 = undefined;
    var dir: *const uefi.protocol.File = undefined;
    if (root.open(&dir, asciiToUtf16(resolved[0..n], &name16), FILE_MODE_READ, 0) != .Success) {
        setColor(FG_RED, BG_BLACK);
        put("Not a directory: ");
        put(arg);
        putln("");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }
    _ = dir.close();

    @memcpy(cwd[0..n], resolved[0..n]);
    cwd_len = n;
}

fn banner() void {
    clearScreen();
    setColor(FG_CYAN, BG_BLACK);
    putln("  =============================================");
    putln("            M I N I O S   v 2 . 0");
    putln("  =============================================");
    setColor(FG_WHITE, BG_BLACK);
    putln("");
    putln("  A DOS-like shell running on UEFI firmware");
    putln("  Type HELP for commands.");
    putln("");
}

fn reboot() noreturn {
    uefi.system_table.runtime_services.resetSystem(.ResetCold, .Success, 0, null);
}

fn eqci(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toUpper(x) != std.ascii.toUpper(y)) return false;
    }
    return true;
}

// Commands handled by MBOX.COM (BusyBox-style multi-call binary)
fn isMboxCmd(cmd: []const u8) bool {
    const words = [_][]const u8{ "ECHO", "DATE", "VER" };
    for (words) |w| {
        if (cmd.len >= w.len and eqci(cmd[0..w.len], w)) {
            if (cmd.len == w.len or cmd[w.len] == ' ' or cmd[w.len] == '\t') return true;
        }
    }
    return false;
}

// ---------- network probe ----------

// Service binding GUIDs from the UEFI spec, used to see which layers the
// firmware actually provides.
const guid_tcp4_sb = uefi.Guid{
    .time_low = 0x0072064b,
    .time_mid = 0x7e57,
    .time_high_and_version = 0x4b4e,
    .clock_seq_high_and_reserved = 0x9a,
    .clock_seq_low = 0x37,
    .node = .{ 0xd7, 0xf9, 0xa3, 0xb4, 0xb7, 0xd6 },
};
const guid_ip4_sb = uefi.Guid{
    .time_low = 0xc51711e7,
    .time_mid = 0xb4bf,
    .time_high_and_version = 0x404a,
    .clock_seq_high_and_reserved = 0xbf,
    .clock_seq_low = 0xb8,
    .node = .{ 0x22, 0x67, 0x8a, 0xa8, 0x8e, 0x22 },
};
const guid_tcp4 = uefi.Guid{
    .time_low = 0x65530bc7,
    .time_mid = 0xa359,
    .time_high_and_version = 0x410f,
    .clock_seq_high_and_reserved = 0xb0,
    .clock_seq_low = 0x10,
    .node = .{ 0x5a, 0xad, 0xc7, 0xec, 0x2b, 0x62 },
};

fn countProtocol(guid: *const uefi.Guid) usize {
    const bs = uefi.system_table.boot_services orelse return 0;
    var count: usize = 0;
    var handles: [*]uefi.Handle = undefined;
    if (bs.locateHandleBuffer(.ByProtocol, @alignCast(guid), null, &count, &handles) != .Success) return 0;
    return count;
}

fn reportProtocol(label: []const u8, guid: *const uefi.Guid) void {
    put("  ");
    put(label);
    put(" ... ");
    const n = countProtocol(guid);
    printDec(n);
    if (n == 0) {
        setColor(FG_RED, BG_BLACK);
        putln("  (absent)");
        setColor(FG_WHITE, BG_BLACK);
    } else {
        setColor(FG_GREEN, BG_BLACK);
        putln("  ok");
        setColor(FG_WHITE, BG_BLACK);
    }
}

/// Minimal EFI_TCP4_PROTOCOL layout: only the first two methods matter here.
const Tcp4Protocol = extern struct {
    _get_mode_data: *const fn (self: *const Tcp4Protocol, tcp4_mode: ?*anyopaque, ip4_mode: ?*anyopaque, mnp_mode: ?*anyopaque, snp_mode: ?*anyopaque) callconv(.C) uefi.Status,
    _configure: *const fn (self: *const Tcp4Protocol, settings: ?*const anyopaque) callconv(.C) uefi.Status,
    _routes: *const fn (self: *const Tcp4Protocol, delete_route: bool, subnet: ?*const anyopaque, mask: ?*const anyopaque, gateway: ?*const anyopaque) callconv(.C) uefi.Status,
    _connect: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _accept: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _transmit: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _receive: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _close: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _cancel: *const fn (self: *const Tcp4Protocol, token: ?*const anyopaque) callconv(.C) uefi.Status,
    _poll: *const fn (self: *const Tcp4Protocol) callconv(.C) uefi.Status,
};

fn printIp4(p: [*]const u8) void {
    printDec(p[0]);
    put(".");
    printDec(p[1]);
    put(".");
    printDec(p[2]);
    put(".");
    printDec(p[3]);
}

const Ip4Addr = extern struct { a: [4]u8 };

const Tcp4AccessPoint = extern struct {
    use_default_address: u8,
    station_address: Ip4Addr,
    subnet_mask: Ip4Addr,
    station_port: u16,
    remote_address: Ip4Addr,
    remote_port: u16,
    active_flag: u8,
};

const Tcp4ConfigData = extern struct {
    type_of_service: u8,
    time_to_live: u8,
    access_point: Tcp4AccessPoint,
    control_option: ?*anyopaque,
};

fn tcp4Configure(tcp: *Tcp4Protocol, use_default: bool, ip: [4]u8, mask: [4]u8, port: u16) uefi.Status {
    var cfg = Tcp4ConfigData{
        .type_of_service = 0,
        .time_to_live = 64,
        .access_point = .{
            .use_default_address = if (use_default) 1 else 0,
            .station_address = .{ .a = ip },
            .subnet_mask = .{ .a = mask },
            .station_port = port,
            .remote_address = .{ .a = .{ 0, 0, 0, 0 } },
            .remote_port = 0,
            .active_flag = 0, // passive: this is a listening socket
        },
        .control_option = null,
    };
    return tcp._configure(tcp, &cfg);
}

fn cmdNettcp() void {
    const bs = uefi.system_table.boot_services orelse return;

    var count: usize = 0;
    var handles: [*]uefi.Handle = undefined;
    if (bs.locateHandleBuffer(.ByProtocol, @alignCast(&guid_tcp4), null, &count, &handles) != .Success or count == 0) {
        putln("No TCP4 instance.");
        return;
    }

    var iface: ?*anyopaque = null;
    if (bs.handleProtocol(handles[0], @alignCast(&guid_tcp4), &iface) != .Success or iface == null) {
        putln("handleProtocol failed.");
        return;
    }
    const tcp: *Tcp4Protocol = @ptrCast(@alignCast(iface.?));

    // Attempt 1: let the stack use whatever address it already has.
    const st1 = tcp4Configure(tcp, true, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 2222);
    serialPuts("[net] configure(default) = ");
    serialHex(@intFromEnum(st1));
    serialPuts("\n");
    put("configure(default) ");
    printHex(@intFromEnum(st1));
    putln("");

    // Attempt 2: static address, in case the stack has none.
    const st2 = tcp4Configure(tcp, false, .{ 192, 168, 1, 100 }, .{ 255, 255, 255, 0 }, 2222);
    serialPuts("[net] configure(static)  = ");
    serialHex(@intFromEnum(st2));
    serialPuts("\n");
    put("configure(static)  ");
    printHex(@intFromEnum(st2));
    putln("");

    if (st1 != .Success and st2 != .Success) {
        setColor(FG_RED, BG_BLACK);
        putln("TCP4 configure failed.");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }

    var tcp_mode: [192]u8 align(8) = undefined;
    var ip4_mode: [256]u8 align(8) = undefined;
    const gs = tcp._get_mode_data(tcp, &tcp_mode, &ip4_mode, null, null);
    put("GetModeData ");
    printHex(@intFromEnum(gs));
    putln("");
    if (gs != .Success) return;

    const state: u32 = std.mem.readInt(u32, tcp_mode[0..4], .little);
    put("TCP state   ");
    printDec(state);
    putln("   (1=listen)");

    put("Station IP  ");
    printIp4(ip4_mode[8..].ptr);
    putln("");
    put("Subnet mask ");
    printIp4(ip4_mode[12..].ptr);
    putln("");
}

const Tcp4CompletionToken = extern struct {
    event: uefi.Event,
    status: uefi.Status,
    union_data: ?*anyopaque,
};

const Tcp4ListenToken = extern struct {
    completion_token: Tcp4CompletionToken,
    new_child_handle: ?uefi.Handle,
};

const Tcp4CloseToken = extern struct {
    completion_token: Tcp4CompletionToken,
    abort_on_close: u8,
};

fn cmdTcpServe() void {
    const bs = uefi.system_table.boot_services orelse return;

    var count: usize = 0;
    var handles: [*]uefi.Handle = undefined;
    if (bs.locateHandleBuffer(.ByProtocol, @alignCast(&guid_tcp4), null, &count, &handles) != .Success or count == 0) {
        putln("No TCP4 instance.");
        return;
    }
    var iface: ?*anyopaque = null;
    if (bs.handleProtocol(handles[0], @alignCast(&guid_tcp4), &iface) != .Success or iface == null) {
        putln("handleProtocol failed.");
        return;
    }
    const tcp: *Tcp4Protocol = @ptrCast(@alignCast(iface.?));

    const cst = tcp4Configure(tcp, true, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 2222);
    put("configure ");
    printHex(@intFromEnum(cst));
    putln("");
    serialPuts("[tcp] configure=");
    serialHex(@intFromEnum(cst));
    serialPuts("\n");
    if (cst != .Success) return;

    var event: uefi.Event = undefined;
    if (bs.createEvent(0, 0, null, null, &event) != .Success) {
        putln("createEvent failed.");
        return;
    }

    var token = Tcp4ListenToken{
        .completion_token = .{ .event = event, .status = .Success, .union_data = null },
        .new_child_handle = null,
    };

    const ast = tcp._accept(tcp, &token);
    put("accept    ");
    printHex(@intFromEnum(ast));
    putln("");
    serialPuts("[tcp] accept=");
    serialHex(@intFromEnum(ast));
    serialPuts("\n");
    if (ast != .Success) return;

    setColor(FG_CYAN, BG_BLACK);
    putln("Listening on port 2222 - connect with: nc <vm-ip> 2222");
    setColor(FG_WHITE, BG_BLACK);
    serialPuts("[tcp] listening on 2222\n");

    // Poll the completion event instead of blocking in waitForEvent: the
    // firmware's event wait path is another place this TCP4 stack misbehaves.
    var spins: usize = 0;
    while (spins < 2400) : (spins += 1) {
        if (bs.checkEvent(event) == .Success) break;
        _ = bs.stall(50_000);
    }

    const cstatus = token.completion_token.status;
    put("status    ");
    printHex(@intFromEnum(cstatus));
    putln("");
    serialPuts("[tcp] accept completed, status=");
    serialHex(@intFromEnum(cstatus));
    serialPuts("\n");

    if (cstatus == .Success and token.new_child_handle != null) {
        setColor(FG_GREEN, BG_BLACK);
        putln("CLIENT CONNECTED");
        setColor(FG_WHITE, BG_BLACK);
        serialPuts("[tcp] client connected\n");
    }

    _ = bs.stall(500_000);

    var close_event: uefi.Event = undefined;
    _ = bs.createEvent(0, 0, null, null, &close_event);
    var close_token = Tcp4CloseToken{
        .completion_token = .{ .event = close_event, .status = .Success, .union_data = null },
        .abort_on_close = 1,
    };
    const clst = tcp._close(tcp, &close_token);
    put("close     ");
    printHex(@intFromEnum(clst));
    putln("");
    serialPuts("[tcp] close=");
    serialHex(@intFromEnum(clst));
    serialPuts("\n");
}

// ---------- TCP client ----------

fn parseIp4(s: []const u8, out: *[4]u8) bool {
    var parts: [4]u8 = undefined;
    var idx: usize = 0;
    var val: u32 = 0;
    var digits: usize = 0;
    for (s) |c| {
        if (c == '.') {
            if (idx >= 3 or digits == 0) return false;
            parts[idx] = @intCast(val);
            idx += 1;
            val = 0;
            digits = 0;
        } else if (c >= '0' and c <= '9') {
            val = val * 10 + (c - '0');
            digits += 1;
            if (val > 255) return false;
        } else return false;
    }
    if (idx != 3 or digits == 0) return false;
    parts[3] = @intCast(val);
    out.* = parts;
    return true;
}

fn parsePort(s: []const u8) ?u16 {
    if (s.len == 0) return null;
    var v: u32 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') return null;
        v = v * 10 + (c - '0');
        if (v > 65535) return null;
    }
    return @intCast(v);
}

const Tcp4ConnectionToken = extern struct {
    completion_token: Tcp4CompletionToken,
};

const Tcp4FragmentData = extern struct {
    fragment_length: u32,
    fragment_buffer: ?*anyopaque,
};

const Tcp4TransmitData = extern struct {
    push: u32,
    urgent: u32,
    data_length: u32,
    fragment_count: u32,
    fragment_table: [1]Tcp4FragmentData,
};

const Tcp4IoToken = extern struct {
    completion_token: Tcp4CompletionToken,
    packet: ?*anyopaque,
};

// Global, so the DMA-visible addresses stay low. A stack address near 4 GB
// made Transmit reject the whole token with EFI_INVALID_PARAMETER.
var g_tx_data: Tcp4TransmitData = undefined;
var g_tx_buf: [64]u8 = undefined;
var g_rx_buf: [1024]u8 align(8) = undefined;
var g_rx_data: Tcp4ReceiveData = undefined;

const Tcp4ReceiveData = extern struct {
    time_stamp: [16]u8, // EFI_TIME
    recycle_signal: ?uefi.Event,
    data_length: u32,
    fragment_table: [1]Tcp4FragmentData,
};

fn waitEvent(bs: *uefi.tables.BootServices, event: uefi.Event, polls: usize) bool {
    var spins: usize = 0;
    while (spins < polls) : (spins += 1) {
        if (bs.checkEvent(event) == .Success) return true;
        _ = bs.stall(50_000);
    }
    return false;
}

fn cmdTcpConnect(ip: [4]u8, port: u16) void {
    const bs = uefi.system_table.boot_services orelse return;

    var count: usize = 0;
    var handles: [*]uefi.Handle = undefined;
    if (bs.locateHandleBuffer(.ByProtocol, @alignCast(&guid_tcp4), null, &count, &handles) != .Success or count == 0) {
        putln("No TCP4 instance.");
        return;
    }
    var iface: ?*anyopaque = null;
    if (bs.handleProtocol(handles[0], @alignCast(&guid_tcp4), &iface) != .Success or iface == null) return;
    const tcp: *Tcp4Protocol = @ptrCast(@alignCast(iface.?));

    var cfg = Tcp4ConfigData{
        .type_of_service = 0,
        .time_to_live = 64,
        .access_point = .{
            .use_default_address = 1,
            .station_address = .{ .a = .{ 0, 0, 0, 0 } },
            .subnet_mask = .{ .a = .{ 0, 0, 0, 0 } },
            .station_port = 0,
            .remote_address = .{ .a = ip },
            .remote_port = port,
            .active_flag = 1, // active: we dial out
        },
        .control_option = null,
    };
    const cst = tcp._configure(tcp, &cfg);
    put("configure ");
    printHex(@intFromEnum(cst));
    putln("");
    if (cst != .Success) return;

    var event: uefi.Event = undefined;
    const ev_st = bs.createEvent(0, 8, null, null, &event);
    put("event     ");
    printHex(@intFromEnum(ev_st));
    putln("");
    if (ev_st != .Success) return;

    var conn_token = Tcp4ConnectionToken{
        .completion_token = .{ .event = event, .status = .NotReady, .union_data = null },
    };
    const cont = tcp._connect(tcp, &conn_token);
    put("connect   ");
    printHex(@intFromEnum(cont));
    putln("");
    if (cont != .Success) return;

    setColor(FG_CYAN, BG_BLACK);
    put("Dialing ");
    printIp4(ip[0..].ptr);
    put(":");
    printDec(port);
    putln(" ...");
    setColor(FG_WHITE, BG_BLACK);

    _ = waitEvent(bs, event, 200);
    const cstatus = conn_token.completion_token.status;
    put("status    ");
    printHex(@intFromEnum(cstatus));
    putln("");
    if (cstatus != .Success) {
        setColor(FG_RED, BG_BLACK);
        putln("Connect failed.");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }

    setColor(FG_GREEN, BG_BLACK);
    putln("CONNECTED to peer");
    setColor(FG_WHITE, BG_BLACK);

    // Give the stack a moment to move into Established before queueing data.
    _ = bs.stall(200_000);

    const msg = "Hello from MiniOS\n";
    var n: usize = 0;
    while (n < msg.len and n < g_tx_buf.len) : (n += 1) g_tx_buf[n] = msg[n];
    g_tx_data = Tcp4TransmitData{
        .push = 1,
        .urgent = 0,
        .data_length = @intCast(n),
        .fragment_count = 1,
        .fragment_table = .{.{ .fragment_length = @intCast(n), .fragment_buffer = @ptrCast(&g_tx_buf) }},
    };
    var tx_event: uefi.Event = undefined;
    const tx_ev = bs.createEvent(0, 8, null, null, &tx_event);
    if (tx_ev != .Success) {
        put("tx event  ");
        printHex(@intFromEnum(tx_ev));
        putln("");
        return;
    }
    var tx_token = Tcp4IoToken{
        .completion_token = .{ .event = tx_event, .status = .NotReady, .union_data = null },
        .packet = &g_tx_data,
    };
    put("tok size  ");
    printDec(@sizeOf(Tcp4IoToken));
    put("  pkt=");
    printHex(@intFromPtr(&g_tx_data));
    put("  buf=");
    printHex(@intFromPtr(&g_tx_buf));
    putln("");

    const tst = tcp._transmit(tcp, &tx_token);
    put("transmit  ");
    printHex(@intFromEnum(tst));
    putln("");

    _ = waitEvent(bs, tx_event, 100);
    put("tx status ");
    printHex(@intFromEnum(tx_token.completion_token.status));
    putln("");

    // Listen for whatever the peer sends back: real devices usually reply in
    // their own protocol, so show the raw bytes as text plus a hex dump.
    g_rx_data = Tcp4ReceiveData{
        .time_stamp = [_]u8{0} ** 16,
        .recycle_signal = null,
        .data_length = g_rx_buf.len,
        .fragment_table = .{.{ .fragment_length = g_rx_buf.len, .fragment_buffer = @ptrCast(&g_rx_buf) }},
    };
    var rx_event: uefi.Event = undefined;
    const rx_ev = bs.createEvent(0, 8, null, null, &rx_event);
    if (rx_ev != .Success) {
        put("rx event  ");
        printHex(@intFromEnum(rx_ev));
        putln("");
        return;
    }
    var rx_token = Tcp4IoToken{
        .completion_token = .{ .event = rx_event, .status = .NotReady, .union_data = null },
        .packet = &g_rx_data,
    };
    const rst = tcp._receive(tcp, &rx_token);
    put("receive   ");
    printHex(@intFromEnum(rst));
    putln("");

    setColor(FG_CYAN, BG_BLACK);
    putln("Waiting up to 3s for a reply...");
    setColor(FG_WHITE, BG_BLACK);

    if (waitEvent(bs, rx_event, 60) and rx_token.completion_token.status == .Success) {
        const rxn: usize = @intCast(g_rx_data.data_length);
        setColor(FG_GREEN, BG_BLACK);
        put("Received ");
        printDec(rxn);
        putln(" bytes:");
        setColor(FG_WHITE, BG_BLACK);
        for (g_rx_buf[0..rxn]) |c| {
            if (c >= 32 and c < 127) putChar(c) else putChar('.');
        }
        putln("");
        put("hex: ");
        for (g_rx_buf[0..rxn]) |c| {
            printByteHex(c);
            put(" ");
        }
        putln("");
    } else {
        setColor(FG_YELLOW, BG_BLACK);
        putln("(no reply - device may speak a different protocol)");
        setColor(FG_WHITE, BG_BLACK);
    }

    _ = bs.stall(300_000);

    var close_event: uefi.Event = undefined;
    _ = bs.createEvent(0, 0, null, null, &close_event);
    var close_token = Tcp4CloseToken{
        .completion_token = .{ .event = close_event, .status = .NotReady, .union_data = null },
        .abort_on_close = 0,
    };
    _ = tcp._close(tcp, &close_token);
    putln("closed");
}

fn cmdTcpConnectArgs(args: []const u8) void {
    var it = std.mem.splitScalar(u8, args, ' ');
    const ip_s = it.next() orelse {
        putln("usage: TCPCONNECT <ip> <port>");
        return;
    };
    var port_s: []const u8 = "";
    while (it.next()) |part| {
        if (part.len > 0) {
            port_s = part;
            break;
        }
    }
    if (port_s.len == 0) {
        putln("usage: TCPCONNECT <ip> <port>");
        return;
    }
    var ip: [4]u8 = undefined;
    if (!parseIp4(ip_s, &ip)) {
        putln("Bad IP address.");
        return;
    }
    const port = parsePort(port_s) orelse {
        putln("Bad port.");
        return;
    };
    cmdTcpConnect(ip, port);
}

fn printByteHex(v: u8) void {
    const h = "0123456789ABCDEF";
    var b: [2]u8 = .{ h[v >> 4], h[v & 0x0F] };
    put(&b);
}

fn cmdNetinfo() void {
    const bs = uefi.system_table.boot_services orelse return;

    var count: usize = 0;
    var handles: [*]uefi.Handle = undefined;
    const ls = bs.locateHandleBuffer(.ByProtocol, @alignCast(&uefi.protocol.SimpleNetwork.guid), null, &count, &handles);
    if (ls != .Success or count == 0) {
        setColor(FG_RED, BG_BLACK);
        putln("No SimpleNetwork interfaces found.");
        setColor(FG_WHITE, BG_BLACK);
        return;
    }

    setColor(FG_GREEN, BG_BLACK);
    put("Network interfaces: ");
    printDec(count);
    putln("");
    setColor(FG_WHITE, BG_BLACK);

    var i: usize = 0;
    while (i < count) : (i += 1) {
        var iface: ?*anyopaque = null;
        if (bs.handleProtocol(handles[i], @alignCast(&uefi.protocol.SimpleNetwork.guid), &iface) != .Success) continue;
        if (iface == null) continue;

        const snp: *uefi.protocol.SimpleNetwork = @ptrCast(@alignCast(iface.?));
        const m = snp.mode;

        put("  [");
        printDec(i);
        putln("]");
        put("    MAC     ");
        var j: usize = 0;
        while (j < m.hw_address_size and j < 8) : (j += 1) {
            printByteHex(m.current_address[j]);
            if (j + 1 < m.hw_address_size) put(":");
        }
        putln("");
        put("    State   ");
        printDec(@intFromEnum(m.state));
        put("   Media ");
        put(if (m.media_present) "up" else "down");
        put("   Type ");
        printDec(m.if_type);
        putln("");
        put("    MTU     ");
        printDec(m.max_packet_size);
        putln("");

    }

    putln("");
    setColor(FG_CYAN, BG_BLACK);
    putln("Protocol layers:");
    setColor(FG_WHITE, BG_BLACK);
    reportProtocol("TCP4 service binding", &guid_tcp4_sb);
    reportProtocol("TCP4 protocol       ", &guid_tcp4);
    reportProtocol("IPv4 service binding", &guid_ip4_sb);
}

// ---------- GUI DOS prompt ----------

fn termPrintPrompt() void {
    setColor(FG_YELLOW, BG_BLACK);
    cwdLabel();
    put(">");
    setColor(FG_WHITE, BG_BLACK);
}

/// Read one line from the keyboard straight into the terminal grid.
fn termReadLine(buf: []u8) usize {
    const bs = uefi.system_table.boot_services orelse return 0;
    const con_in = uefi.system_table.con_in orelse return 0;
    var n: usize = 0;
    while (true) {
        var key: uefi.protocol.SimpleTextInput.Key.Input = undefined;
        if (con_in.readKeyStroke(&key) == .Success) {
            if (key.unicode_char == 13 or key.unicode_char == 10) break;
            if (key.unicode_char == 8) {
                if (n > 0) {
                    n -= 1;
                    if (term_cx > 0) {
                        term_cx -= 1;
                        term_chars[term_cy][term_cx] = ' ';
                        term_dirty = true;
                    }
                }
            } else if (key.unicode_char >= 32 and key.unicode_char < 127 and n < buf.len - 1) {
                buf[n] = @intCast(key.unicode_char);
                n += 1;
                termPutc(@intCast(key.unicode_char), 0xFFFFFF);
            }
            termRender();
        }
        _ = bs.setWatchdogTimer(300, 0, 0, null);
        _ = bs.stall(8_000);
    }
    buf[n] = 0;
    termNewline();
    termRender();
    return n;
}

/// Line editor inside the GUI terminal: '.' on its own line saves.
fn termEdit(name: []const u8) void {
    var buf: [4096]u8 = undefined;
    var total: usize = 0;

    setColor(FG_CYAN, BG_BLACK);
    put("EDIT ");
    put(name);
    putln(" - type lines, a single '.' saves");
    setColor(FG_WHITE, BG_BLACK);
    termRender();

    var linebuf: [256]u8 = undefined;
    var lineno: u64 = 1;
    while (true) {
        setColor(FG_YELLOW, BG_BLACK);
        put("  ");
        printDec(lineno);
        put("> ");
        setColor(FG_WHITE, BG_BLACK);
        termRender();

        const n = termReadLine(&linebuf);
        if (n == 1 and linebuf[0] == '.') break;
        if (total + n + 2 > buf.len) {
            putln("Buffer full - saving what we have.");
            break;
        }
        for (linebuf[0..n]) |c| {
            buf[total] = c;
            total += 1;
        }
        buf[total] = '\r';
        total += 1;
        buf[total] = '\n';
        total += 1;
        lineno += 1;
    }

    if (total == 0) {
        putln("Nothing written.");
        termRender();
        return;
    }

    const st = writeRootFile(name, &buf, total);
    if (st == 0) {
        setColor(FG_GREEN, BG_BLACK);
        put("Saved ");
        printDec(total);
        put(" bytes to ");
        cwdLabel();
        put(name);
        putln("");
    } else {
        setColor(FG_RED, BG_BLACK);
        put("Write failed, status ");
        printHex(st);
        putln("");
    }
    setColor(FG_WHITE, BG_BLACK);
    termRender();
}

fn termExec(cmd: []const u8) void {
    if (cmd.len == 0) return;
    if (eqci(cmd, "HELP") or eqci(cmd, "?")) {
        cmdHelp();
    } else if (eqci(cmd, "DIR") or eqci(cmd, "LS")) {
        cmdDir("");
    } else if (cmd.len > 4 and eqci(cmd[0..4], "DIR ")) {
        cmdDir(std.mem.trim(u8, cmd[4..], " "));
    } else if (cmd.len > 3 and eqci(cmd[0..3], "LS ")) {
        cmdDir(std.mem.trim(u8, cmd[3..], " "));
    } else if (cmd.len > 5 and eqci(cmd[0..5], "TYPE ")) {
        cmdType(std.mem.trim(u8, cmd[5..], " "));
    } else if (cmd.len > 4 and eqci(cmd[0..4], "CAT ")) {
        cmdType(std.mem.trim(u8, cmd[4..], " "));
    } else if (cmd.len > 5 and eqci(cmd[0..5], "EDIT ")) {
        termEdit(std.mem.trim(u8, cmd[5..], " "));
    } else if (eqci(cmd, "REBOOT")) {
        term_mode = false;
        reboot();
    } else if (eqci(cmd, "CLS") or eqci(cmd, "CLEAR")) {
        termClear();
    } else if (eqci(cmd, "PWD")) {
        cwdLabel();
        putln("");
    } else if (eqci(cmd, "CD")) {
        cwdLabel();
        putln("");
    } else if (cmd.len > 3 and eqci(cmd[0..3], "CD ")) {
        cmdCd(std.mem.trim(u8, cmd[3..], " "));
    } else if (cmd.len == 2 and cmd[1] == ':') {
        const letter = std.ascii.toUpper(cmd[0]);
        if (letter >= 'A' and letter <= 'A' + MAX_DRIVES - 1) {
            const idx: usize = letter - 'A';
            if (drives[idx] != null) {
                cur_drive = idx;
                cwd_len = 0;
            } else {
                putln("No such drive");
            }
        }
    } else if (eqci(cmd, "SYSINFO")) {
        put("Firmware: ");
        putUtf16(std.mem.span(uefi.system_table.firmware_vendor));
        putln("");
    } else if (eqci(cmd, "EXIT")) {
        putln("Press ESC to leave the GUI.");
    } else if (isMboxCmd(cmd)) {
        launchMbox(cmd);
    } else if (cmd.len >= 4 and eqci(cmd[cmd.len - 4 ..], ".COM")) {
        // Programs write through the syscall table, which now honours
        // term_mode, so they run fine inside the GUI terminal.
        runProgram(cmd);
    } else {
        putln("Unknown command. Type HELP.");
    }
}

/// Windows 3.1 style "MS-DOS Prompt": the shell, rendered into a window.
pub fn guiTerminal() bool {
    if (!gui.shellScene("MS-DOS Prompt - MiniOS")) return false;

    term_mode = true;
    termClear();
    term_origin_x = gui.client_x + 6;
    term_origin_y = gui.client_y + 6;

    setColor(FG_CYAN, BG_BLACK);
    putln("MiniOS DOS Prompt - ESC to return");
    putln("Type HELP for commands.");
    putln("");
    termPrintPrompt();
    termRender();

    const bs = uefi.system_table.boot_services orelse {
        term_mode = false;
        return false;
    };
    const con_in = uefi.system_table.con_in orelse {
        term_mode = false;
        return false;
    };

    var line: [120]u8 = undefined;
    var len: usize = 0;

    while (true) {
        var key: uefi.protocol.SimpleTextInput.Key.Input = undefined;
        if (con_in.readKeyStroke(&key) == .Success) {
            if (key.unicode_char == 27 or key.scan_code == 0x17) break;
            if (key.unicode_char == 13 or key.unicode_char == 10) {
                termNewline();
                line[len] = 0;
                termExec(line[0..len]);
                len = 0;
                termPrintPrompt();
            } else if (key.unicode_char == 8) {
                if (len > 0) {
                    len -= 1;
                    if (term_cx > 0) term_cx -= 1;
                    term_chars[term_cy][term_cx] = ' ';
                    term_dirty = true;
                }
            } else if (key.unicode_char >= 32 and key.unicode_char < 127 and len < line.len - 1) {
                line[len] = @intCast(key.unicode_char);
                len += 1;
                termPutc(@intCast(key.unicode_char), 0xFFFFFF);
            }
            termRender();
        }
        _ = bs.setWatchdogTimer(300, 0, 0, null);
        _ = bs.stall(10_000);
    }

    term_mode = false;
    return true;
}

// ---------- main ----------

pub fn main() void {
    if (serial_enabled) {
        serialInit();
        serialPuts("\n[MiniOS] boot\n");
    }

    const bs = uefi.system_table.boot_services.?;

    // UEFI arms a ~5 minute watchdog at boot. If the application never pets
    // it, the firmware hard-resets the machine - which kills a long editing
    // session mid-keystroke. Disarm it for the whole run.
    _ = bs.setWatchdogTimer(0, 0, 0, null);

    const cfg_guid: *align(8) const uefi.Guid = @alignCast(&abi.guid);
    _ = bs.installConfigurationTable(cfg_guid, &g_syscalls);
    banner();
    _ = initFilesystem();
    putln("");

    var line: [256]u8 = undefined;
    while (true) {
        setColor(FG_YELLOW, BG_BLACK);
        cwdLabel();
        put(">");
        setColor(FG_WHITE, BG_BLACK);

        const len = readLine(&line);
        if (len == 0) continue;
        const cmd = line[0..len];

        // Drive switch: "A:", "C:", ...
        if (cmd.len == 2 and cmd[1] == ':') {
            const letter = std.ascii.toUpper(cmd[0]);
            if (letter >= 'A' and letter <= 'A' + MAX_DRIVES - 1) {
                const idx: usize = letter - 'A';
                if (drives[idx] != null) {
                    cur_drive = idx;
                    cwd_len = 0;
                } else {
                    setColor(FG_RED, BG_BLACK);
                    put("No such drive: ");
                    put(cmd);
                    putln("");
                    setColor(FG_WHITE, BG_BLACK);
                }
            }
            continue;
        }

        if (eqci(cmd, "HELP") or eqci(cmd, "?")) {
            cmdHelp();
        } else if (eqci(cmd, "DIR") or eqci(cmd, "LS")) {
            cmdDir("");
        } else if (cmd.len > 4 and eqci(cmd[0..4], "DIR ")) {
            cmdDir(std.mem.trim(u8, cmd[4..], " "));
        } else if (cmd.len > 3 and eqci(cmd[0..3], "LS ")) {
            cmdDir(std.mem.trim(u8, cmd[3..], " "));
        } else if (eqci(cmd, "CD")) {
            cwd_len = 0;
        } else if (cmd.len > 3 and eqci(cmd[0..3], "CD ")) {
            cmdCd(std.mem.trim(u8, cmd[3..], " "));
        } else if (eqci(cmd, "CLS") or eqci(cmd, "CLEAR")) {
            banner();
        } else if (eqci(cmd, "REBOOT")) {
            reboot();
        } else if (eqci(cmd, "EXIT") or eqci(cmd, "Q")) {
            return;
        } else if (eqci(cmd, "NETINFO") or eqci(cmd, "NET")) {
            cmdNetinfo();
        } else if (eqci(cmd, "NETTCP")) {
            cmdNettcp();
        } else if (eqci(cmd, "TCPSERVE") or eqci(cmd, "LISTEN")) {
            cmdTcpServe();
        } else if (cmd.len > 11 and eqci(cmd[0..11], "TCPCONNECT ")) {
            cmdTcpConnectArgs(std.mem.trim(u8, cmd[11..], " "));
        } else if (eqci(cmd, "KERNELMODE") or eqci(cmd, "BARE")) {
            if (!boot.enter()) {
                setColor(FG_RED, BG_BLACK);
                putln("Kernel mode failed (no GOP, or ExitBootServices rejected).");
                setColor(FG_WHITE, BG_BLACK);
            }
        } else if (eqci(cmd, "MOUSETEST") or eqci(cmd, "MSTATE")) {
            if (!gui.mouseTest()) {
                setColor(FG_RED, BG_BLACK);
                putln("Mouse test unavailable (no SimplePointer).");
                setColor(FG_WHITE, BG_BLACK);
            } else {
                reboot();
            }
        } else if (eqci(cmd, "DOS") or eqci(cmd, "TERM") or eqci(cmd, "COMMAND")) {
            if (!guiTerminal()) {
                setColor(FG_RED, BG_BLACK);
                putln("GUI unavailable: no Graphics Output Protocol.");
                setColor(FG_WHITE, BG_BLACK);
            } else {
                reboot();
            }
        } else if (eqci(cmd, "GUI") or eqci(cmd, "WIN")) {
            // Program Manager and the terminal are two scenes; the Terminal
            // icon hands control back here, and ESC from the terminal returns
            // to Program Manager instead of dropping out of the GUI entirely.
            var started = false;
            while (true) {
                switch (gui.run()) {
                    .unavailable => {
                        if (!started) {
                            setColor(FG_RED, BG_BLACK);
                            putln("GUI unavailable: no Graphics Output Protocol.");
                            setColor(FG_WHITE, BG_BLACK);
                        }
                        break;
                    },
                    .terminal => {
                        started = true;
                        _ = guiTerminal();
                    },
                    .exit => {
                        started = true;
                        break;
                    },
                }
            }
            if (started) reboot();
        } else if (eqci(cmd, "SYSINFO")) {
            setColor(FG_GREEN, BG_BLACK);
            putln("[ System information ]");
            setColor(FG_WHITE, BG_BLACK);
            put("  Firmware vendor : ");
            putUtf16(std.mem.span(uefi.system_table.firmware_vendor));
            putln("");
            put("  Firmware version: ");
            printHex(uefi.system_table.firmware_revision);
            putln("");
            putln("");
        } else if (cmd.len > 5 and eqci(cmd[0..5], "TYPE ")) {
            cmdType(std.mem.trim(u8, cmd[5..], " "));
        } else if (cmd.len > 4 and eqci(cmd[0..4], "CAT ")) {
            cmdType(std.mem.trim(u8, cmd[4..], " "));
        } else if (eqci(cmd, "PWD")) {
            cwdLabel();
            putln("");
        } else if (cmd.len > 5 and eqci(cmd[0..5], "EDIT ")) {
            cmdEdit(std.mem.trim(u8, cmd[5..], " "));
        } else if (cmd.len > 4 and eqci(cmd[0..4], "DEL ")) {
            cmdDel(std.mem.trim(u8, cmd[4..], " "));
        } else if (isMboxCmd(cmd)) {
            launchMbox(cmd);
        } else {
            runProgram(cmd);
        }
    }
}
