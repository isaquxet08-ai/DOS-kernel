// Minimal framebuffer graphics on top of UEFI GOP.
// Colours are given as 0x00RRGGBB and converted to the framebuffer's own
// byte order once, so callers never think about pixel formats.

const std = @import("std");
const uefi = std.os.uefi;
const font = @import("font8x16.zig");

pub var width: u32 = 0;
pub var height: u32 = 0;
pub var stride: u32 = 0;
pub var ready: bool = false;

var fb: [*]u32 = undefined;
var swap_rb: bool = false;
// Hard limit in pixels, from frame_buffer_size. Writing past this hits
// unmapped memory and takes the machine down - which is what can happen when
// the firmware's stride is wider than the visible width.
var max_pixels: usize = 0;

pub fn init() bool {
    const bs = uefi.system_table.boot_services orelse return false;
    var iface: ?*anyopaque = null;
    if (bs.locateProtocol(@alignCast(&uefi.protocol.GraphicsOutput.guid), null, &iface) != .Success) return false;
    if (iface == null) return false;

    const gop: *uefi.protocol.GraphicsOutput = @ptrCast(@alignCast(iface.?));
    const info = gop.mode.info;
    width = info.horizontal_resolution;
    height = info.vertical_resolution;
    stride = info.pixels_per_scan_line;
    // Most x86 firmware stores B,G,R,X in memory, which matches 0x00RRGGBB
    // when read as a little-endian u32. Only RGB layouts need a swap.
    swap_rb = (info.pixel_format == .RedGreenBlueReserved8BitPerColor);
    fb = @ptrFromInt(gop.mode.frame_buffer_base);
    max_pixels = gop.mode.frame_buffer_size / 4;

    // Never let row arithmetic run past the buffer.
    if (height > 0 and stride > max_pixels / height) {
        stride = @intCast(max_pixels / height);
    }
    ready = width > 0 and height > 0 and stride >= width and max_pixels > 0;
    return ready;
}

inline fn conv(color: u32) u32 {
    if (!swap_rb) return color;
    const r = (color >> 16) & 0xFF;
    const g = (color >> 8) & 0xFF;
    const b = color & 0xFF;
    return (b << 16) | (g << 8) | r;
}

pub fn putPixel(x: i32, y: i32, color: u32) void {
    if (x < 0 or y < 0) return;
    const ux: u32 = @intCast(x);
    const uy: u32 = @intCast(y);
    if (ux >= width or uy >= height) return;
    const off: usize = @as(usize, uy) * stride + ux;
    if (off >= max_pixels) return;
    fb[off] = conv(color);
}

pub fn fbBase() [*]u32 {
    return fb;
}

pub fn getPixel(x: i32, y: i32) u32 {
    if (x < 0 or y < 0) return 0;
    const ux: u32 = @intCast(x);
    const uy: u32 = @intCast(y);
    if (ux >= width or uy >= height) return 0;
    const off: usize = @as(usize, uy) * stride + ux;
    if (off >= max_pixels) return 0;
    const v = fb[off];
    if (!swap_rb) return v;
    const r = v & 0xFF;
    const g = (v >> 8) & 0xFF;
    const b = (v >> 16) & 0xFF;
    return (r << 16) | (g << 8) | b;
}

pub fn fillRect(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    const c = conv(color);
    const iw: i32 = @intCast(width);
    const ih: i32 = @intCast(height);
    var yy = y;
    const y_end = y + h;
    while (yy < y_end) : (yy += 1) {
        if (yy < 0 or yy >= ih) continue;
        const row: usize = @as(usize, @intCast(yy)) * stride;
        var xx = x;
        const x_end = x + w;
        while (xx < x_end) : (xx += 1) {
            if (xx < 0 or xx >= iw) continue;
            const off = row + @as(usize, @intCast(xx));
            if (off >= max_pixels) continue;
            fb[off] = c;
        }
    }
}

pub fn hline(x: i32, y: i32, w: i32, color: u32) void {
    fillRect(x, y, w, 1, color);
}

pub fn vline(x: i32, y: i32, h: i32, color: u32) void {
    fillRect(x, y, 1, h, color);
}

pub fn frame(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    hline(x, y, w, color);
    hline(x, y + h - 1, w, color);
    vline(x, y, h, color);
    vline(x + w - 1, y, h, color);
}

/// Two-tone 3D edge, the classic Windows 3.x / Win95 look.
pub fn bevel(x: i32, y: i32, w: i32, h: i32, raised: bool, tl: u32, br: u32) void {
    const top_left = if (raised) tl else br;
    const bottom_right = if (raised) br else tl;
    hline(x, y, w, top_left);
    vline(x, y, h, top_left);
    hline(x, y + h - 1, w, bottom_right);
    vline(x + w - 1, y, h, bottom_right);
}

pub fn drawChar(x: i32, y: i32, ch: u8, color: u32) void {
    if (ch < 32 or ch > 126) return;
    const glyph = font.font8x16[ch - 32];
    var gy: i32 = 0;
    for (glyph) |row| {
        var bit: u3 = 0;
        while (true) {
            if (row & (@as(u8, 0x80) >> bit) != 0) {
                putPixel(x + @as(i32, @intCast(bit)), y + gy, color);
            }
            if (bit == 7) break;
            bit += 1;
        }
        gy += 1;
    }
}

pub fn drawText(x: i32, y: i32, s: []const u8, color: u32) void {
    var cx = x;
    for (s) |ch| {
        drawChar(cx, y, ch, color);
        cx += @intCast(font.glyph_w);
    }
}

pub fn textWidth(s: []const u8) i32 {
    return @as(i32, @intCast(s.len)) * @as(i32, @intCast(font.glyph_w));
}

/// Filled rectangle with a 3D raised edge, used for buttons and panels.
pub fn panel(x: i32, y: i32, w: i32, h: i32, face: u32, hi: u32, lo: u32) void {
    fillRect(x, y, w, h, face);
    bevel(x, y, w, h, true, hi, lo);
}
