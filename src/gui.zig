// A Windows 3.1-flavoured desktop with a live mouse cursor.
// Prefers AbsolutePointer (absolute coordinates, no delta accumulation);
// falls back to SimplePointer when only relative movement is available.

const std = @import("std");
const uefi = std.os.uefi;
const gop = @import("gop.zig");

const DESKTOP: u32 = 0x008080;
const FACE: u32 = 0xC0C0C0;
const LIGHT: u32 = 0xFFFFFF;
const SHADOW: u32 = 0x808080;
const DARK: u32 = 0x000000;
const TITLE_BG: u32 = 0x000080;
const TITLE_FG: u32 = 0xFFFFFF;
const CLIENT: u32 = 0xFFFFFF;
const WARN: u32 = 0x800000;

pub fn drawWindow(x: i32, y: i32, w: i32, h: i32, title: []const u8) void {
    gop.fillRect(x, y, w, h, FACE);
    gop.bevel(x, y, w, h, true, LIGHT, DARK);
    gop.bevel(x + 1, y + 1, w - 2, h - 2, true, LIGHT, SHADOW);

    const tb_h: i32 = 20;
    gop.fillRect(x + 3, y + 3, w - 6, tb_h, TITLE_BG);

    gop.fillRect(x + 4, y + 4, 18, 18, FACE);
    gop.bevel(x + 4, y + 4, 18, 18, true, LIGHT, SHADOW);
    gop.hline(x + 8, y + 12, 10, DARK);

    gop.fillRect(x + w - 46, y + 4, 18, 18, FACE);
    gop.bevel(x + w - 46, y + 4, 18, 18, true, LIGHT, SHADOW);
    gop.fillRect(x + w - 24, y + 4, 18, 18, FACE);
    gop.bevel(x + w - 24, y + 4, 18, 18, true, LIGHT, SHADOW);

    const avail = w - 6 - 22 - 48;
    const tx = x + 4 + 22 + @divTrunc(avail - gop.textWidth(title), 2);
    gop.drawText(tx, y + 4, title, TITLE_FG);

    const cy = y + 3 + tb_h;
    const ch = h - 6 - tb_h;
    gop.fillRect(x + 3, cy, w - 6, ch, CLIENT);
    gop.bevel(x + 3, cy, w - 6, ch, false, LIGHT, SHADOW);
}

fn drawIconBox(x: i32, y: i32, face: u32) void {
    gop.fillRect(x, y, 32, 32, face);
    gop.bevel(x, y, 32, 32, true, LIGHT, SHADOW);
    gop.hline(x + 3, y + 8, 26, SHADOW);
    gop.hline(x + 3, y + 9, 26, LIGHT);
}

// ---------- mouse cursor ----------

// EFI_SIMPLE_POINTER_STATE as this firmware actually lays it out: three
// 32-bit deltas followed by the two button bytes. An `extern struct` is
// required - Zig's own `State` is a plain struct, so field order is not
// guaranteed and the button bits end up mixed into the Y delta.
const PointerState = extern struct {
    relative_movement_x: i32,
    relative_movement_y: i32,
    relative_movement_z: i32,
    left_button: u8,
    right_button: u8,
};

const CUR_W = 16;
const CUR_H = 16;

const cursor_rows = [_]u16{
    0x8000, 0xC000, 0xE000, 0xF000, 0xF800, 0xFC00, 0xFE00, 0xFF00,
    0xFF80, 0xFFC0, 0xF800, 0xDC00, 0x8E00, 0x0600, 0x0300, 0x0000,
};

var cur_x: i32 = 0;
var cur_y: i32 = 0;
var bg: [CUR_H][CUR_W]u32 = undefined;
var bg_valid = false;

fn saveBg() void {
    for (0..CUR_H) |yy| {
        for (0..CUR_W) |xx| {
            bg[yy][xx] = gop.getPixel(cur_x + @as(i32, @intCast(xx)), cur_y + @as(i32, @intCast(yy)));
        }
    }
    bg_valid = true;
}

fn restoreBg() void {
    if (!bg_valid) return;
    for (0..CUR_H) |yy| {
        for (0..CUR_W) |xx| {
            gop.putPixel(cur_x + @as(i32, @intCast(xx)), cur_y + @as(i32, @intCast(yy)), bg[yy][xx]);
        }
    }
}

fn plotCursor() void {
    for (cursor_rows, 0..) |row, ry| {
        var bit: u5 = 0;
        while (bit < 16) : (bit += 1) {
            if (row & (@as(u16, 0x8000) >> @as(u4, @intCast(bit))) != 0) {
                gop.putPixel(cur_x + @as(i32, @intCast(bit)), cur_y + @as(i32, @intCast(ry)), DARK);
            }
        }
    }
}

fn placeCursor(x: i32, y: i32) void {
    restoreBg();
    cur_x = x;
    cur_y = y;
    saveBg();
    plotCursor();
}

// ---------- terminal window ----------

pub var client_x: i32 = 0;
pub var client_y: i32 = 0;
pub var client_w: i32 = 0;
pub var client_h: i32 = 0;

/// Clear the screen to the desktop colour and draw one maximised window,
/// reporting its client rectangle so the caller can render a terminal there.
pub fn shellScene(title: []const u8) bool {
    if (!gop.init()) return false;

    // The firmware console keeps its own character buffer and cursor. Unless
    // it is reset it will repaint stale text over our framebuffer later, which
    // is exactly what showed up as stray "C://>" lines on the right.
    if (uefi.system_table.con_out) |co| _ = co.reset(false);

    const w: i32 = @intCast(gop.width);
    const h: i32 = @intCast(gop.height);

    gop.fillRect(0, 0, w, h, DESKTOP);

    var win_w: i32 = w - 80;
    if (win_w > 800) win_w = 800;
    var win_h: i32 = h - 80;
    if (win_h > 520) win_h = 520;
    const wx = @divTrunc(w - win_w, 2);
    const wy = @divTrunc(h - win_h, 2);

    drawWindow(wx, wy, win_w, win_h, title);
    client_x = wx + 4;
    client_y = wy + 24;
    client_w = win_w - 8;
    client_h = win_h - 28;
    return true;
}

// ---------- raw mouse diagnostic ----------

fn hexByte(buf: []u8, v: u8) usize {
    const h = "0123456789ABCDEF";
    buf[0] = h[v >> 4];
    buf[1] = h[v & 0x0F];
    return 2;
}

fn appendI64c(buf: []u8, v: i64) usize {
    var n = v;
    if (n > 2147483647) n = 2147483647;
    if (n < -2147483648) n = -2147483648;
    return appendI64(buf, @intCast(n));
}

/// Dump the raw EFI_SIMPLE_POINTER_STATE bytes plus both plausible layouts.
pub fn mouseTest() bool {
    if (!gop.init()) return false;
    const bs = uefi.system_table.boot_services orelse return false;
    const con_in = uefi.system_table.con_in orelse return false;

    var iface: ?*anyopaque = null;
    if (bs.locateProtocol(@alignCast(&uefi.protocol.SimplePointer.guid), null, &iface) != .Success or iface == null) return false;
    const p: *uefi.protocol.SimplePointer = @ptrCast(@alignCast(iface.?));

    const w: i32 = @intCast(gop.width);
    const h: i32 = @intCast(gop.height);

    while (true) {
        gop.fillRect(0, 0, w, h, 0x000000);
        gop.drawText(24, 20, "Mouse raw state - move it, ESC to exit", 0x00FF00);

        var raw: [32]u8 align(8) = undefined;
        const st = p.getState(@ptrCast(&raw));

        gop.drawText(24, 56, "GetState:", 0x00FFFF);
        const stxt: []const u8 = if (st == .Success) "SUCCESS" else "NOT_READY";
        gop.drawText(130, 56, stxt, 0x00FFFF);

        gop.drawText(24, 84, "bytes:", 0x00FFFF);
        var hb: [96]u8 = undefined;
        var hn: usize = 0;
        for (0..16) |i| {
            hn += hexByte(hb[hn..], raw[i]);
            hb[hn] = ' ';
            hn += 1;
        }
        gop.drawText(110, 84, hb[0..hn], 0xFFFFFF);

        const x32: i32 = @bitCast(std.mem.readInt(u32, raw[0..4], .little));
        const y32: i32 = @bitCast(std.mem.readInt(u32, raw[4..8], .little));
        const z32: i32 = @bitCast(std.mem.readInt(u32, raw[8..12], .little));
        const x64: i64 = @bitCast(std.mem.readInt(u64, raw[0..8], .little));
        const y64: i64 = @bitCast(std.mem.readInt(u64, raw[8..16], .little));

        var line: [128]u8 = undefined;
        var m: usize = 0;
        m += appendStr(line[m..], "as i32:  x=");
        m += appendI64(line[m..], x32);
        m += appendStr(line[m..], "  y=");
        m += appendI64(line[m..], y32);
        m += appendStr(line[m..], "  z=");
        m += appendI64(line[m..], z32);
        gop.drawText(24, 124, line[0..m], 0xFFFF00);

        m = 0;
        m += appendStr(line[m..], "as i64:  x=");
        m += appendI64c(line[m..], x64);
        m += appendStr(line[m..], "  y=");
        m += appendI64c(line[m..], y64);
        gop.drawText(24, 152, line[0..m], 0xFF8040);

        gop.drawText(24, 200, "Push the mouse UP: the correct y must go negative", 0x808080);
        gop.drawText(24, 220, "Push RIGHT: the correct x must go positive", 0x808080);
        gop.drawText(24, 240, "If no field changes at all, this firmware reports nothing.", 0x808080);

        var key: uefi.protocol.SimpleTextInput.Key.Input = undefined;
        if (con_in.readKeyStroke(&key) == .Success) {
            if (key.unicode_char == 27 or key.scan_code == 0x17) break;
        }
        _ = bs.stall(80_000);
    }
    return true;
}

pub const GuiResult = enum { unavailable, exit, terminal };

var want_terminal = false;

// ---------- child dialog ----------

var child_open = false;
var child_kind: i32 = -1;
var child_ok_x: i32 = 0;
var child_ok_y: i32 = 0;
var scene_title: []const u8 = "Program Manager";

fn drawChildWindow() void {
    const sw: i32 = @intCast(gop.width);
    const sh: i32 = @intCast(gop.height);
    const cw: i32 = 430;
    const chh: i32 = 252;
    const cx = @divTrunc(sw - cw, 2) - 40;
    const cy = @divTrunc(sh - chh, 2) - 30;

    const title: []const u8 = if (child_kind == 0) "Documents - C:" else "About MiniOS";
    drawWindow(cx, cy, cw, chh, title);

    var ty = cy + 32;
    if (child_kind == 0) {
        gop.drawText(cx + 18, ty, "Files on drive C:", DARK);
        ty += 26;
        gop.drawText(cx + 18, ty, "MINIOS.SYS    volume marker", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "README.TXT    notes", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "DOCS          subdirectory", DARK);
        ty += 26;
        gop.drawText(cx + 18, ty, "Read them from the DOS prompt:", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "C:> TYPE README.TXT", 0x000080);
    } else {
        gop.drawText(cx + 18, ty, "MiniOS 2.2 - GUI shell", DARK);
        ty += 26;
        gop.drawText(cx + 18, ty, "Kernel    our own PE image on UEFI", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "Graphics  GOP framebuffer, hand drawn", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "Font      8x16 bitmap, MS Sans Serif", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "Storage   A: floppy   C: 64 MB FAT16", DARK);
        ty += 18;
        gop.drawText(cx + 18, ty, "Built with Zig 0.12, no EDK2", DARK);
    }

    child_ok_x = cx + @divTrunc(cw, 2) - 44;
    child_ok_y = cy + chh - 50;
    gop.panel(child_ok_x, child_ok_y, 88, 28, FACE, LIGHT, SHADOW);
    gop.drawText(child_ok_x + 32, child_ok_y + 6, "OK", DARK);
}

fn redrawCursorFresh() void {
    bg_valid = false;
    saveBg();
    plotCursor();
}

fn closeChild() void {
    child_open = false;
    child_kind = -1;
    drawScene(scene_title);
    setStatus("Dialog closed");
    redrawCursorFresh();
}

fn openChild(kind: i32) void {
    child_kind = kind;
    child_open = true;
    drawChildWindow();
    if (kind == 0) {
        setStatus("Opened Documents");
    } else {
        setStatus("Opened About MiniOS");
    }
    redrawCursorFresh();
}

fn handleRightClick(x: i32, y: i32) void {
    _ = x;
    _ = y;
    if (child_open) {
        setStatus("Right click inside dialog");
    } else {
        setStatus("Right click: no context menu yet");
    }
}

// ---------- ui state / hit testing ----------

var icon0_x: i32 = 0;
var icon0_y: i32 = 0;
var icon1_x: i32 = 0;
var icon1_y: i32 = 0;
var icon2_x: i32 = 0;
var icon2_y: i32 = 0;
var btn_sys_x: i32 = 0;
var btn_sys_y: i32 = 0;
var btn_min_x: i32 = 0;
var btn_min_y: i32 = 0;
var btn_max_x: i32 = 0;
var btn_max_y: i32 = 0;
var status_x: i32 = 0;
var status_y: i32 = 0;
var sel_icon: i32 = -1;

fn hit(ox: i32, oy: i32, w: i32, h: i32, x: i32, y: i32) bool {
    return x >= ox and x < ox + w and y >= oy and y < oy + h;
}

fn drawIconLabel(x: i32, y: i32, label: []const u8, selected: bool) void {
    const lw = gop.textWidth(label);
    const lx = x + 16 - @divTrunc(lw, 2);
    const ly = y + 38;
    gop.fillRect(lx - 3, ly - 1, lw + 6, 18, if (selected) TITLE_BG else CLIENT);
    gop.drawText(lx, ly, label, if (selected) TITLE_FG else DARK);
}

fn setStatus(msg: []const u8) void {
    gop.fillRect(status_x, status_y, 420, 16, CLIENT);
    gop.drawText(status_x, status_y, msg, 0x006000);
}

fn handleClick(x: i32, y: i32) void {
    if (child_open) {
        if (hit(child_ok_x, child_ok_y, 88, 28, x, y)) closeChild();
        return;
    }
    if (hit(icon0_x, icon0_y, 32, 68, x, y)) {
        sel_icon = 0;
        drawIconLabel(icon0_x, icon0_y, "Documents", true);
        drawIconLabel(icon1_x, icon1_y, "MiniOS", false);
        drawIconLabel(icon2_x, icon2_y, "Terminal", false);
        openChild(0);
    } else if (hit(icon1_x, icon1_y, 32, 68, x, y)) {
        sel_icon = 1;
        drawIconLabel(icon0_x, icon0_y, "Documents", false);
        drawIconLabel(icon1_x, icon1_y, "MiniOS", true);
        drawIconLabel(icon2_x, icon2_y, "Terminal", false);
        openChild(1);
    } else if (hit(icon2_x, icon2_y, 32, 68, x, y)) {
        sel_icon = 2;
        drawIconLabel(icon0_x, icon0_y, "Documents", false);
        drawIconLabel(icon1_x, icon1_y, "MiniOS", false);
        drawIconLabel(icon2_x, icon2_y, "Terminal", true);
        want_terminal = true;
    } else if (hit(btn_sys_x, btn_sys_y, 18, 18, x, y)) {
        setStatus("System menu clicked");
    } else if (hit(btn_min_x, btn_min_y, 18, 18, x, y)) {
        setStatus("Minimize clicked");
    } else if (hit(btn_max_x, btn_max_y, 18, 18, x, y)) {
        setStatus("Maximize clicked");
    } else {
        setStatus("Desktop clicked");
    }
}

// ---------- debug readout ----------

// Sub-pixel accumulator: raw mouse units are finer than screen pixels, so we
// keep the remainder instead of truncating it away every frame.
var acc_x: i32 = 0;
var acc_y: i32 = 0;
// Raw mouse units are far finer than pixels on this firmware, so divide them
// down and, more importantly, cap how far the cursor may travel per frame.
// Without the cap a fast flick teleports across the screen.
const MOUSE_DIV: i32 = 8;
const MAX_STEP: i32 = 24;

var dbg_ox: i32 = 0;
var dbg_oy: i32 = 0;
var last_dx: i32 = -9999;
var last_dy: i32 = -9999;
var last_lb: i32 = -1;
var last_rb: i32 = -1;

fn appendStr(buf: []u8, s: []const u8) usize {
    var i: usize = 0;
    while (i < s.len and i < buf.len) : (i += 1) buf[i] = s[i];
    return i;
}

fn appendI64(buf: []u8, v: i32) usize {
    var i: usize = 0;
    var n = v;
    if (n < 0) {
        if (i < buf.len) buf[i] = '-';
        i += 1;
        n = -n;
    }
    var tmp: [20]u8 = undefined;
    var t: usize = 20;
    if (n == 0) {
        t -= 1;
        tmp[t] = '0';
    }
    while (n > 0) {
        t -= 1;
        tmp[t] = @intCast('0' + @as(u8, @intCast(@mod(n, 10))));
        n = @divTrunc(n, 10);
    }
    while (t < 20 and i < buf.len) {
        buf[i] = tmp[t];
        i += 1;
        t += 1;
    }
    return i;
}

fn drawDebug(dx: i32, dy: i32, lb: bool, rb: bool) void {
    const l: i32 = if (lb) 1 else 0;
    const r: i32 = if (rb) 1 else 0;
    if (dx == last_dx and dy == last_dy and l == last_lb and r == last_rb) return;
    last_dx = dx;
    last_dy = dy;
    last_lb = l;
    last_rb = r;
    gop.fillRect(dbg_ox, dbg_oy, 340, 16, CLIENT);
    var buf: [72]u8 = undefined;
    var n: usize = 0;
    n += appendStr(buf[n..], "move dx=");
    n += appendI64(buf[n..], dx);
    n += appendStr(buf[n..], " dy=");
    n += appendI64(buf[n..], dy);
    n += appendStr(buf[n..], "  buttons L=");
    n += appendI64(buf[n..], l);
    n += appendStr(buf[n..], " R=");
    n += appendI64(buf[n..], r);
    gop.drawText(dbg_ox, dbg_oy, buf[0..n], 0x0000A0);
}

// ---------- scene ----------

fn drawScene(title: []const u8) void {
    const w: i32 = @intCast(gop.width);
    const h: i32 = @intCast(gop.height);

    gop.fillRect(0, 0, w, h, DESKTOP);

    var win_w: i32 = w - 120;
    if (win_w > 720) win_w = 720;
    var win_h: i32 = h - 120;
    if (win_h > 440) win_h = 440;
    const wx = @divTrunc(w - win_w, 2);
    const wy = @divTrunc(h - win_h, 2);

    drawWindow(wx, wy, win_w, win_h, title);

    const cx = wx + 4;
    const cy = wy + 24;

    icon0_x = cx + 24;
    icon0_y = cy + 20;
    icon1_x = cx + 96;
    icon1_y = cy + 20;
    drawIconBox(icon0_x, icon0_y, 0xFFFF80);
    drawIconBox(icon1_x, icon1_y, 0xB5D4F4);
    icon2_x = cx + 168;
    icon2_y = cy + 20;
    drawIconBox(icon2_x, icon2_y, 0xA8E6A0);
    drawIconLabel(icon0_x, icon0_y, "Documents", sel_icon == 0);
    drawIconLabel(icon1_x, icon1_y, "MiniOS", sel_icon == 1);
    drawIconLabel(icon2_x, icon2_y, "Terminal", sel_icon == 2);

    btn_sys_x = wx + 4;
    btn_sys_y = wy + 4;
    btn_min_x = wx + win_w - 46;
    btn_min_y = wy + 4;
    btn_max_x = wx + win_w - 24;
    btn_max_y = wy + 4;

    var ty = cy + 120;
    gop.drawText(cx + 16, ty, "MiniOS 2.2", DARK);
    ty += 24;
    gop.drawText(cx + 16, ty, "Composited by hand into the UEFI framebuffer.", DARK);
    ty += 20;
    gop.drawText(cx + 16, ty, "Arrows move the pointer, Enter clicks, ESC exits.", DARK);
    ty += 28;

    var nb: [12]u8 = undefined;
    const ws = fmtU32(&nb, gop.width);
    gop.drawText(cx + 16, ty, "Mode:", DARK);
    gop.drawText(cx + 80, ty, ws, DARK);
    const xpos = cx + 80 + gop.textWidth(ws) + 8;
    gop.drawText(xpos, ty, "x", DARK);
    var nb2: [12]u8 = undefined;
    const hs = fmtU32(&nb2, gop.height);
    const hx = xpos + 24;
    gop.drawText(hx, ty, hs, DARK);
    gop.drawText(hx + gop.textWidth(hs) + 8, ty, "x 32bpp", DARK);

    ty += 40;
    gop.drawText(cx + 16, ty, "ESC returns to the shell", WARN);
    ty += 20;

    status_x = cx + 16;
    status_y = cy + win_h - 62;
    dbg_ox = cx + 16;
    dbg_oy = cy + win_h - 40;
}

pub fn run() GuiResult {
    if (!gop.init()) return .unavailable;

    const bs = uefi.system_table.boot_services orelse return .unavailable;
    const con_in = uefi.system_table.con_in orelse return .unavailable;

    // Prefer absolute coordinates: no delta accumulation, no axis surprises.
    var abs_p: ?*uefi.protocol.AbsolutePointer = null;
    var simp_p: ?*uefi.protocol.SimplePointer = null;
    var iface: ?*anyopaque = null;

    if (bs.locateProtocol(@alignCast(&uefi.protocol.SimplePointer.guid), null, &iface) == .Success and iface != null) {
        simp_p = @ptrCast(@alignCast(iface.?));
    } else {
        iface = null;
        if (bs.locateProtocol(@alignCast(&uefi.protocol.AbsolutePointer.guid), null, &iface) == .Success and iface != null) {
            abs_p = @ptrCast(@alignCast(iface.?));
        }
    }

    if (simp_p != null) {
        scene_title = "Program Manager [REL]";
    } else if (abs_p != null) {
        scene_title = "Program Manager [ABS]";
    }

    drawScene(scene_title);

    cur_x = @divTrunc(@as(i32, @intCast(gop.width)), 2) + 40;
    cur_y = @divTrunc(@as(i32, @intCast(gop.height)), 2) + 60;
    saveBg();
    plotCursor();

    const max_x: i32 = @as(i32, @intCast(gop.width)) - CUR_W;
    const max_y: i32 = @as(i32, @intCast(gop.height)) - CUR_H;
    var prev_lb = false;
    var prev_rb = false;

    while (true) {
        if (want_terminal) {
            want_terminal = false;
            return .terminal;
        }

        if (abs_p) |p| {
            var st: uefi.protocol.AbsolutePointer.State = undefined;
            if (p.getState(&st) == .Success) {
                const mnx = p.mode.absolute_min_x;
                const mxx = p.mode.absolute_max_x;
                const mny = p.mode.absolute_min_y;
                const mxy = p.mode.absolute_max_y;
                if (mxx > mnx and mxy > mny) {
                    const nx: i32 = @intCast(@divTrunc((st.current_x - mnx) * @as(u64, @intCast(max_x)), mxx - mnx));
                    const ny: i32 = @intCast(@divTrunc((st.current_y - mny) * @as(u64, @intCast(max_y)), mxy - mny));
                    if (nx != cur_x or ny != cur_y) placeCursor(nx, ny);
                }
            }
        } else if (simp_p) |p| {
            var st: PointerState = undefined;
            if (p.getState(@ptrCast(&st)) == .Success) {
                acc_x += std.math.clamp(st.relative_movement_x, -128, 128);
                acc_y += std.math.clamp(st.relative_movement_y, -128, 128);
                var dx = @divTrunc(acc_x, MOUSE_DIV);
                var dy = @divTrunc(acc_y, MOUSE_DIV);
                if (dx > MAX_STEP) dx = MAX_STEP;
                if (dx < -MAX_STEP) dx = -MAX_STEP;
                if (dy > MAX_STEP) dy = MAX_STEP;
                if (dy < -MAX_STEP) dy = -MAX_STEP;
                acc_x -= dx * MOUSE_DIV;
                acc_y -= dy * MOUSE_DIV;
                // Never let leftover momentum pile up after a big flick.
                if (acc_x > 256 or acc_x < -256) acc_x = 0;
                if (acc_y > 256 or acc_y < -256) acc_y = 0;
                const lb = st.left_button != 0;
                drawDebug(dx, dy, lb, st.right_button != 0);
                // Rising edge only: holding the button must not spam clicks.
                if (lb and !prev_lb) {
                    restoreBg();                 // wipe the cursor at its old spot
                    handleClick(cur_x, cur_y);   // repaint whatever is underneath
                    saveBg();                    // snapshot the new background
                    plotCursor();                // draw the cursor again
                }
                prev_lb = lb;

                const rb = st.right_button != 0;
                if (rb and !prev_rb) {
                    restoreBg();
                    handleRightClick(cur_x, cur_y);
                    saveBg();
                    plotCursor();
                }
                prev_rb = rb;

                if (dx != 0 or dy != 0) {
                    const nx = std.math.clamp(cur_x + dx, 0, max_x);
                    const ny = std.math.clamp(cur_y + dy, 0, max_y);
                    placeCursor(nx, ny);
                }
            }
        }

        var key: uefi.protocol.SimpleTextInput.Key.Input = undefined;
        if (con_in.readKeyStroke(&key) == .Success) {
            // ESC: close the dialog if one is open, otherwise leave the GUI.
            if (key.unicode_char == 27 or key.scan_code == 0x17) {
                if (child_open) {
                    closeChild();
                } else {
                    break;
                }
            } else if (key.scan_code == 0x01 or key.scan_code == 0x02 or
                key.scan_code == 0x03 or key.scan_code == 0x04)
            {
                // Arrow keys drive the pointer. Far more dependable than this
                // firmware's SimplePointer, which reports out-of-spec deltas.
                var nx = cur_x;
                var ny = cur_y;
                const step: i32 = 8;
                switch (key.scan_code) {
                    0x01 => ny -= step, // up
                    0x02 => ny += step, // down
                    0x03 => nx += step, // right
                    0x04 => nx -= step, // left
                    else => {},
                }
                nx = std.math.clamp(nx, 0, max_x);
                ny = std.math.clamp(ny, 0, max_y);
                placeCursor(nx, ny);
            } else if (key.unicode_char == 13 or key.unicode_char == 32) {
                // Enter or Space acts as a left click.
                restoreBg();
                handleClick(cur_x, cur_y);
                saveBg();
                plotCursor();
            }
        }

        // Keep the firmware watchdog happy even if disarming it was ignored.
        _ = bs.setWatchdogTimer(300, 0, 0, null);
        _ = bs.stall(8_000);
    }

    return .exit;
}

fn fmtU32(buf: []u8, v: u32) []const u8 {
    var i: usize = buf.len;
    var n = v;
    if (n == 0) {
        buf[i - 1] = '0';
        return buf[i - 1 ..];
    }
    while (n > 0) {
        i -= 1;
        buf[i] = @intCast('0' + (n % 10));
        n /= 10;
    }
    return buf[i..];
}
