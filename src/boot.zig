// Bare-metal handover: build our own IDT, then release the firmware.
//
// After ExitBootServices nothing from Boot Services works any more - no
// filesystem, no con_out, no keyboard, no timers. The GOP framebuffer is
// memory-mapped I/O, so drawing into it still works and becomes our only
// way to report progress.

const std = @import("std");
const uefi = std.os.uefi;
const gop = @import("gop.zig");

fn readCs() u16 {
    return asm volatile ("mov %%cs, %[out]"
        : [out] "=r" (-> u16),
    );
}

pub fn halt() noreturn {
    while (true) {
        asm volatile ("cli; hlt");
    }
}

/// Last line of defence: if we fault after the firmware is gone there is
/// nobody to report it, so paint the reason ourselves and stop.
fn exceptionHandler() callconv(.C) void {
    asm volatile ("cli");
    gop.fillRect(0, 0, 700, 80, 0x800000);
    gop.drawText(16, 12, "CPU EXCEPTION - system halted", 0xFFFFFF);
    gop.drawText(16, 36, "This happened after boot services were released.", 0xFFDDDD);
    gop.drawText(16, 56, "Reset the machine to boot again.", 0xFFDDDD);
    halt();
}

const IdtEntry = packed struct {
    offset_low: u16,
    selector: u16,
    ist: u3,
    zero: u5,
    gate_type: u8,
    offset_mid: u16,
    offset_high: u32,
    reserved: u32,
};

var idt: [256]IdtEntry = undefined;

const IdtPtr = packed struct {
    limit: u16,
    base: u64,
};

fn buildIdt() void {
    const cs = readCs();
    const handler = @intFromPtr(&exceptionHandler);
    for (0..256) |i| {
        idt[i] = .{
            .offset_low = @truncate(handler),
            .selector = cs,
            .ist = 0,
            .zero = 0,
            .gate_type = 0x8E, // present, DPL=0, 64-bit interrupt gate
            .offset_mid = @truncate(handler >> 16),
            .offset_high = @truncate(handler >> 32),
            .reserved = 0,
        };
    }
    var ptr = IdtPtr{
        .limit = @sizeOf(@TypeOf(idt)) - 1,
        .base = @intFromPtr(&idt),
    };
    asm volatile ("lidt (%[p])"
        :
        : [p] "r" (&ptr),
        : "memory"
    );
}

// Progress dots written straight to the framebuffer: a crash inside the
// handover leaves the last one visible, which tells us exactly which call died.
var g_fb: [*]u32 = undefined;
var g_stride: u32 = 0;

fn dot(x: usize, color: u32) void {
    const off: usize = 420 * @as(usize, g_stride) + x;
    g_fb[off] = color;
}

/// Runs on the new stack, after the firmware is gone. This stack lives in
/// EfiRuntimeServicesData, which ExitBootServices preserves, so ordinary
/// function calls are safe again.
fn afterExit(fb_addr: usize) callconv(.C) noreturn {
    // Nothing here may depend on globals or rodata until we know whether the
    // firmware wiped them: the framebuffer address arrives in a register.
    const fb: [*]u32 = @ptrFromInt(fb_addr);
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        fb[i] = if (i % 2 == 0) 0x0000FF00 else 0x00FF0000;
    }

    while (true) {
        asm volatile ("cli; hlt");
    }
}

/// Switch to a stack that survives ExitBootServices, then never return:
/// there is no valid return address left once rsp moves.
fn handover(new_sp: usize, handle: usize, map_key: usize, exit_fn: usize, after_fn: usize, fb_value: usize) noreturn {
    asm volatile (
        "mov %[sp], %%rsp\n" ++
        "xor %%rbp, %%rbp\n" ++
        "mov %[h], %%rdi\n" ++
        "mov %[k], %%rsi\n" ++
        "call *%[efn]\n" ++
        "mov %[fbv], %%rdi\n" ++
        "call *%[aft]\n" ++
        "2: cli\n" ++
        "hlt\n" ++
        "jmp 2b\n"
        :
        : [sp] "r" (new_sp),
          [h] "r" (handle),
          [k] "r" (map_key),
          [efn] "r" (exit_fn),
          [aft] "r" (after_fn),
          [fbv] "r" (fb_value),
        : "rax", "rdi", "rsi", "rcx", "rdx", "r8", "r9", "r10", "r11", "memory"
    );
    unreachable;
}

fn releaseBootServices(bs: *uefi.tables.BootServices) bool {
    // The buffer is pool-allocated rather than a static array: a 32 KiB
    // global would be zero-filled into the PE file. Allocating first is fine
    // - only allocations *between* GetMemoryMap and ExitBootServices would
    // invalidate the map key.
    dot(100, 0x00FFFF);
    const cap: usize = 32768;
    var map_ptr: [*]align(8) u8 = undefined;
    if (bs.allocatePool(.LoaderData, cap, &map_ptr) != .Success) {
        dot(100, 0xFF0000);
        return false;
    }
    dot(120, 0x00FFFF);

    var map_size: usize = cap;
    var map_key: usize = 0;
    var desc_size: usize = 0;
    var desc_ver: u32 = 0;

    const gs = bs.getMemoryMap(&map_size, @ptrCast(map_ptr), &map_key, &desc_size, &desc_ver);
    if (gs != .Success) {
        dot(120, 0xFF0000);
        return false;
    }

    dot(140, 0x00FFFF);

    // Move onto memory the firmware keeps after handover.
    const stack_size: usize = 65536;
    var stack_mem: [*]align(16) u8 = undefined;
    if (bs.allocatePool(.RuntimeServicesData, stack_size, &stack_mem) != .Success) {
        dot(140, 0xFF0000);
        return false;
    }
    dot(160, 0x00FFFF);

    const new_sp = @intFromPtr(stack_mem) + stack_size - 64;

    handover(
        new_sp,
        @intFromPtr(uefi.handle),
        map_key,
        @intFromPtr(bs.exitBootServices),
        @intFromPtr(&afterExit),
        @intFromPtr(g_fb),
    );
}

pub fn enter() bool {
    // Initialise GOP here rather than trusting a flag: the shell never
    // touches graphics, so gop.ready would still be false.
    if (!gop.init()) return false;

    const w: i32 = @intCast(gop.width);
    const h: i32 = @intCast(gop.height);
    gop.fillRect(0, 0, w, h, 0x000000);

    gop.drawText(24, 30, "MiniOS kernel mode", 0x00FF00);
    gop.drawText(24, 54, "Leaving the firmware behind.", 0xAAAAAA);

    gop.drawText(24, 100, "step 1  build IDT (256 gates)", 0x00FFFF);
    buildIdt();
    gop.drawText(24, 122, "        done", 0x00AA00);

    gop.drawText(24, 154, "step 2  release boot services", 0x00FFFF);
    g_fb = gop.fbBase();
    g_stride = gop.stride;

    // Mask interrupts before handing control over. The firmware disarms its
    // own controllers, but the CPU's IF flag can still be set, and a stray
    // timer interrupt would land in our IDT before we are ready to iretq.
    asm volatile ("cli");

    const bs = uefi.system_table.boot_services orelse return false;
    if (!releaseBootServices(bs)) {
        gop.drawText(24, 176, "        FAILED - ExitBootServices was rejected", 0xFF4040);
        gop.drawText(24, 198, "        The memory map changed; nothing was lost.", 0xAAAAAA);
        return false;
    }

    // Boot Services are gone. The stack may now live in memory the firmware
    // just freed, so from here on we may not call any function - every call
    // would push to a dead stack. Write a marker pixel directly and stop.
    const fb = gop.fbBase();
    const marker: [*]u32 = @ptrCast(fb);
    marker[0] = 0x0000FF00; // green square: we survived the handover

    while (true) {
        asm volatile ("cli; hlt");
    }
}
