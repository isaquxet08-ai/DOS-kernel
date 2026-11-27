// HELLO - a MiniOS application in Arduino style
//
// Just like Arduino sketches: setup() runs once, loop() runs forever.
// The "Serial.print" equivalent is sc.puts().
//
// Build: zig build-exe hello.zig -target x86_64-uefi -O ReleaseSmall
//        -femit-bin=HELLO.COM

const std = @import("std");
const sys = @import("syscalls.zig");

var sc: *const sys.Syscalls = undefined;

// Arduino: Serial.println()
fn println(s: [*:0]const u8) void {
    sc.puts(s);
    sc.newline();
}

// Arduino: setup() - runs once
fn setup() void {
    sc.setcolor(0x0B, 0x00); // cyan
    println("+------------------------------------------+");
    println("|  HELLO from a MiniOS application!        |");
    println("+------------------------------------------+");
    println("");
    sc.setcolor(0x0F, 0x00); // white
    println("Written in Arduino style: setup() + loop().");
    println("Compiled to x86_64, loaded by MiniOS kernel.");
    println("");
}

// Arduino: loop() - runs forever (but our loop exits on keypress)
fn loop() void {
    sc.setcolor(0x0A, 0x00); // green
    println("Press any key to return to MiniOS...");
    _ = sc.getc();
    sc.exit();
}

pub fn main() void {
    sc = sys.getSyscalls() orelse return;
    if (sc.magic != 0x4D494E494F533031) return;
    setup();
    loop();
}
