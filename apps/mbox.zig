// MBOX.COM - MiniOS BusyBox
// A multi-call binary: one program, many applets, chosen by the first word
// of the command line (passed in via the args syscall).
//
// Applets: echo, date, ver, help, clear
//
// Build: zig build-exe mbox.zig -target x86_64-uefi -O ReleaseSmall -femit-bin=MBOX.COM

const std = @import("std");
const sys = @import("syscalls.zig");

var sc: *const sys.Syscalls = undefined;

fn println(s: [*:0]const u8) void {
    sc.puts(s);
    sc.newline();
}

fn printn(n: u64) void {
    var buf: [20]u8 = undefined;
    var v = n;
    if (v == 0) {
        sc.putc('0');
        return;
    }
    var i: usize = 20;
    while (v > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (v % 10));
        v /= 10;
    }
    for (buf[i..]) |c| sc.putc(c);
}

fn eqci(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.ascii.toUpper(x) != std.ascii.toUpper(y)) return false;
    }
    return true;
}

// Split the command line into first word + rest.
fn splitArgs(line: []const u8) struct { word: []const u8, rest: []const u8 } {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    const start = i;
    while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
    const word = line[start..i];
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) {}
    return .{ .word = word, .rest = std.mem.trimRight(u8, line[i..], " ") };
}

// ---------- applets ----------

fn appletEcho(rest: []const u8) void {
    for (rest) |c| sc.putc(c);
    sc.newline();
}

fn appletDate() void {
    var t: sys.MiniTime = undefined;
    sc.gettime(&t);
    printn(t.year);
    sc.putc('-');
    if (t.month < 10) sc.putc('0');
    printn(t.month);
    sc.putc('-');
    if (t.day < 10) sc.putc('0');
    printn(t.day);
    sc.putc(' ');
    if (t.hour < 10) sc.putc('0');
    printn(t.hour);
    sc.putc(':');
    if (t.minute < 10) sc.putc('0');
    printn(t.minute);
    sc.putc(':');
    if (t.second < 10) sc.putc('0');
    printn(t.second);
    sc.newline();
}

fn appletVer() void {
    sc.setcolor(0x0B, 0x00);
    println("MiniOS v2.1 - BusyBox-style multi-call binary");
    println("Architecture: x86_64  |  Platform: UEFI");
    println("Syscall ABI: v3 (file write)  |  Build: Zig 0.12.0");
    sc.setcolor(0x0F, 0x00);
}

fn appletHelp() void {
    sc.setcolor(0x0B, 0x00);
    println("MBOX.COM applets:");
    sc.setcolor(0x0F, 0x00);
    println("  echo <text>   print text");
    println("  date          show current date/time");
    println("  ver           version info");
    println("  help          this help");
    println("  clear         clear screen");
}

fn appletClear() void {
    sc.clear();
}

// ---------- main: dispatch ----------

pub fn main() void {
    sc = sys.getSyscalls() orelse return;
    if (sc.magic != 0x4D494E494F533031) return;
    if (sc.version < 2) {
        sc.puts("MBOX needs syscall ABI v2");
        sc.newline();
        return;
    }

    const line = std.mem.span(sc.args());
    const parts = splitArgs(line);

    if (eqci(parts.word, "ECHO")) {
        appletEcho(parts.rest);
    } else if (eqci(parts.word, "DATE")) {
        appletDate();
    } else if (eqci(parts.word, "VER")) {
        appletVer();
    } else if (eqci(parts.word, "HELP")) {
        appletHelp();
    } else if (eqci(parts.word, "CLEAR")) {
        appletClear();
    } else {
        sc.setcolor(0x0C, 0x00);
        sc.puts("MBOX: unknown applet: ");
        for (parts.word) |c| sc.putc(c);
        sc.newline();
        sc.setcolor(0x0F, 0x00);
    }
}
