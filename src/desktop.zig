//! The Ziggurat desktop: an entirely software-rendered Zig compositor.
const video = @import("drivers/video.zig");
const console = @import("console.zig");
const font = @import("font.zig");
const fs = @import("fs.zig");
const system = @import("system.zig");

pub const Action = enum { none, tty };
const App = enum { terminal, files, about };
const Window = struct { x: i32, y: i32, w: i32, h: i32 };
const palette = struct {
    const background: u32 = 0x0b1420;
    const panel: u32 = 0x152331;
    const raised: u32 = 0x1b2d3c;
    const border: u32 = 0x304858;
    const text: u32 = 0xe3eaf5;
    const muted: u32 = 0x91a7b7;
    const dim: u32 = 0x567080;
    const teal: u32 = 0x65ddc2;
    const coral: u32 = 0xf39b85;
};

var terminal = Window{ .x = 42, .y = 114, .w = 688, .h = 488 };
const files_window = Window{ .x = 262, .y = 142, .w = 688, .h = 482 };
const about_window = Window{ .x = 282, .y = 200, .w = 460, .h = 322 };
var terminal_visible = true;
var files_visible = false;
var about_visible = false;
var active: App = .terminal;
var previous_left = false;
var dragging = false;
var drag_x: i32 = 0;
var drag_y: i32 = 0;
var folder: fs.NodeId = fs.root;
var selected_file: ?fs.NodeId = null;
var folder_page: usize = 0;
var preview_page: usize = 0;
var mouse_x: i32 = 0;
var mouse_y: i32 = 0;

pub fn init() void {
    terminal_visible = true;
    files_visible = false;
    about_visible = false;
    active = .terminal;
    previous_left = false;
    dragging = false;
    folder = fs.resolve(fs.root, "/home/guest") catch fs.root;
    selected_file = null;
    folder_page = 0;
    preview_page = 0;
}

fn character(x: i32, y: i32, ch: u8, color: u32, sx: i32, sy: i32) void {
    const glyph = font.glyph(ch);
    for (glyph, 0..) |row, gy| {
        var gx: u4 = 0;
        while (gx < 8) : (gx += 1) {
            if (row & (@as(u8, 0x80) >> @as(u3, @intCast(gx))) != 0)
                video.rect(x + @as(i32, gx) * sx, y + @as(i32, @intCast(gy)) * sy, sx, sy, color);
        }
    }
}

fn text(x: i32, y: i32, value: []const u8, color: u32) void {
    for (value, 0..) |ch, i| character(x + @as(i32, @intCast(i)) * 8, y, ch, color, 1, 1);
}

fn largeText(x: i32, y: i32, value: []const u8, color: u32) void {
    for (value, 0..) |ch, i| character(x + @as(i32, @intCast(i)) * 16, y, ch, color, 2, 2);
}

fn number(x: i32, y: i32, value: u64, color: u32) i32 {
    var buffer: [20]u8 = undefined;
    var n = value;
    var start: usize = buffer.len;
    while (true) {
        start -= 1;
        buffer[start] = @intCast('0' + n % 10);
        n /= 10;
        if (n == 0) break;
    }
    text(x, y, buffer[start..], color);
    return @intCast((buffer.len - start) * 8);
}

fn inside(x: i32, y: i32, bx: i32, by: i32, bw: i32, bh: i32) bool {
    return x >= bx and y >= by and x < bx + bw and y < by + bh;
}

fn rounded(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    video.rect(x + 4, y, w - 8, h, color);
    video.rect(x, y + 4, w, h - 8, color);
    video.rect(x + 2, y + 1, w - 4, h - 2, color);
    video.rect(x + 1, y + 2, w - 2, h - 4, color);
}

fn line(x0: i32, y0: i32, x1: i32, y1: i32, color: u32) void {
    var x = x0;
    var y = y0;
    const dx: i32 = @intCast(@abs(x1 - x0));
    const dy: i32 = -@as(i32, @intCast(@abs(y1 - y0)));
    const sx: i32 = if (x0 < x1) 1 else -1;
    const sy: i32 = if (y0 < y1) 1 else -1;
    var err = dx + dy;
    while (true) {
        video.pixel(x, y, color);
        if (x == x1 and y == y1) break;
        const twice = 2 * err;
        if (twice >= dy) {
            err += dy;
            x += sx;
        }
        if (twice <= dx) {
            err += dx;
            y += sy;
        }
    }
}

fn logo(x: i32, y: i32, scale: i32, color: u32) void {
    video.rect(x + 7 * scale, y, 6 * scale, 3 * scale, color);
    video.rect(x + 4 * scale, y + 4 * scale, 12 * scale, 3 * scale, color);
    video.rect(x + scale, y + 8 * scale, 18 * scale, 3 * scale, color);
}

fn folderIcon(x: i32, y: i32, color: u32) void {
    video.rect(x, y, 8, 3, color);
    video.rect(x, y + 3, 19, 12, color);
    video.rect(x + 1, y + 4, 17, 2, 0xb3edce);
}

fn fileIcon(x: i32, y: i32, color: u32) void {
    video.rect(x, y, 13, 16, color);
    video.rect(x + 3, y + 5, 7, 1, palette.panel);
    video.rect(x + 3, y + 8, 7, 1, palette.panel);
    video.rect(x + 3, y + 11, 5, 1, palette.panel);
}

fn frame(window: Window, title: []const u8, subtitle: []const u8, focused: bool) void {
    rounded(window.x + 5, window.y + 8, window.w, window.h, 0x080e17);
    rounded(window.x, window.y, window.w, window.h, if (focused) palette.border else 0x253a48);
    rounded(window.x + 1, window.y + 1, window.w - 2, window.h - 2, palette.panel);
    video.rect(window.x + 1, window.y + 35, window.w - 2, 1, palette.border);
    video.rect(window.x + 15, window.y + 13, 4, 10, if (focused) palette.teal else palette.dim);
    text(window.x + 28, window.y + 14, title, palette.text);
    text(window.x + 28 + @as(i32, @intCast(title.len)) * 8 + 18, window.y + 14, subtitle, palette.muted);
    const hover = inside(mouse_x, mouse_y, window.x + window.w - 34, window.y + 7, 24, 23);
    if (hover) rounded(window.x + window.w - 34, window.y + 7, 24, 23, 0x583e40);
    line(window.x + window.w - 26, window.y + 14, window.x + window.w - 19, window.y + 21, palette.coral);
    line(window.x + window.w - 19, window.y + 14, window.x + window.w - 26, window.y + 21, palette.coral);
}

fn background() void {
    video.rect(0, 0, video.width, video.height, palette.background);
    // Quiet architectural grid, with a stepped ziggurat on the right.
    var x: i32 = 16;
    while (x < video.width) : (x += 32) {
        var y: i32 = 80;
        while (y < 694) : (y += 32) video.pixel(x, y, 0x1d2c38);
    }
    const base_x: i32 = 632;
    var level: i32 = 0;
    while (level < 7) : (level += 1) {
        const left = base_x + level * 25;
        const right = 1040 - level * 25;
        const top = 657 - level * 33;
        line(left, top, right, top, 0x203d43);
        line(left, top, left, top + 24, 0x203d43);
        line(right, top, right, top + 24, 0x203d43);
        line(left, top + 24, right, top + 24, 0x162b34);
    }
    video.rect(0, 0, video.width, 58, 0x111d2a);
    video.rect(0, 57, video.width, 1, 0x293e4b);
    logo(28, 20, 2, palette.teal);
    largeText(85, 20, "ZIGGURAT", palette.text);
    text(231, 26, "/ OS", palette.muted);
    text(349, 26, "WORKSPACE 01", palette.teal);
    video.rect(734, 25, 6, 6, palette.teal);
    text(749, 25, "x86_64", palette.muted);
    const used = number(829, 25, @intCast(system.total_memory_kib / 1024), palette.text);
    text(829 + used + 5, 25, "MiB", palette.muted);
    text(926, 25, "UP", palette.muted);
    _ = number(951, 25, @intCast(system.uptimeSeconds()), palette.text);

    text(44, 82, "YOUR MACHINE. YOUR WORKSPACE.", palette.dim);
    text(777, 117, "BUILT FROM THE METAL", palette.teal);
    largeText(777, 145, "Hello,", palette.text);
    largeText(777, 168, "guest.", palette.text);
    text(777, 205, "A small OS with", palette.muted);
    text(777, 221, "room to grow.", palette.muted);
    video.rect(777, 251, 190, 1, palette.border);
    text(777, 274, "01  TERMINAL", palette.text);
    text(777, 296, "Type help to explore", palette.muted);
    text(777, 312, "your new system.", palette.muted);
    text(777, 354, "02  FILES", palette.text);
    text(777, 376, "Browse your workspace", palette.muted);
    text(777, 392, "from the dock below.", palette.muted);
    text(777, 434, "03  MAKE IT YOURS", palette.text);
    text(777, 456, "Zig + a little ASM.", palette.muted);
    text(777, 472, "No host GUI required.", palette.muted);
    text(44, 648, "ZIG KERNEL  /  SOFTWARE GRAPHICS  /  PS/2 INPUT", palette.dim);
    text(44, 666, "Use the dock to open apps. Drag the terminal by its title bar.", palette.muted);
}

fn drawTerminal(ticks: u32) void {
    frame(terminal, "Terminal", "guest@ziggurat", active == .terminal);
    video.rect(terminal.x + 16, terminal.y + 49, 656, 408, 0x101722);
    for (&console.cells, 0..) |*row, row_index| {
        for (row, 0..) |cell, column| {
            const x = terminal.x + 24 + @as(i32, @intCast(column)) * 8;
            const y = terminal.y + 53 + @as(i32, @intCast(row_index)) * 16;
            if (cell.bg != 0x101722) video.rect(x, y, 8, 16, cell.bg);
            if (cell.ch != ' ' and cell.ch != 0) character(x, y, cell.ch, cell.fg, 1, 2);
        }
    }
    if ((ticks / 50) % 2 == 0 and active == .terminal and console.cursor_x < console.cols and console.cursor_y < console.rows) {
        const x = terminal.x + 24 + @as(i32, @intCast(console.cursor_x)) * 8;
        const y = terminal.y + 53 + @as(i32, @intCast(console.cursor_y)) * 16;
        video.rect(x, y + 14, 7, 2, palette.teal);
    }
    text(terminal.x + 20, terminal.y + 471, "SHELL", palette.teal);
    text(terminal.x + 78, terminal.y + 471, "80 x 25", palette.muted);
    text(terminal.x + 402, terminal.y + 471, "help for commands  |  tty to exit", palette.muted);
}

const shortcuts = [_]struct { label: []const u8, path: []const u8 }{
    .{ .label = "Home", .path = "/home/guest" },
    .{ .label = "Documents", .path = "/docs" },
    .{ .label = "System", .path = "/etc" },
    .{ .label = "Temporary", .path = "/tmp" },
    .{ .label = "Filesystem", .path = "/" },
};

fn previewStart(data: []const u8, page: usize) usize {
    var column: usize = 0;
    var row: usize = 0;
    for (data, 0..) |ch, i| {
        if (row >= page * 19) return i;
        if (ch == '\n') {
            row += 1;
            column = 0;
        } else if (ch == '\r') {
            column = 0;
        } else {
            column += 1;
            if (column == 62) {
                row += 1;
                column = 0;
            }
        }
    }
    return data.len;
}

fn pager(w: Window, page: usize, has_next: bool) void {
    const y = w.y + 450;
    rounded(w.x + 578, y, 29, 24, palette.raised);
    text(w.x + 589, y + 9, "<", if (page > 0) palette.teal else palette.dim);
    _ = number(w.x + 615, y + 9, @intCast(page + 1), palette.muted);
    rounded(w.x + 644, y, 29, 24, palette.raised);
    text(w.x + 655, y + 9, ">", if (has_next) palette.teal else palette.dim);
}

fn drawFiles() void {
    const w = files_window;
    frame(w, "Files", "workspace browser", active == .files);
    video.rect(w.x + 1, w.y + 36, 142, w.h - 37, 0x111e2b);
    text(w.x + 17, w.y + 57, "PLACES", palette.dim);
    for (shortcuts, 0..) |shortcut, i| {
        const y = w.y + 89 + @as(i32, @intCast(i)) * 37;
        const id = fs.resolve(fs.root, shortcut.path) catch fs.root;
        if (folder == id) rounded(w.x + 9, y - 10, 123, 29, 0x244039);
        folderIcon(w.x + 18, y - 4, if (folder == id) palette.teal else palette.dim);
        text(w.x + 44, y, shortcut.label, if (folder == id) palette.teal else palette.muted);
    }
    text(w.x + 17, w.y + w.h - 47, "ZIG FILESYSTEM", palette.dim);
    text(w.x + 17, w.y + w.h - 29, "RAM + disk save", palette.muted);
    rounded(w.x + 157, w.y + 47, 31, 28, if (inside(mouse_x, mouse_y, w.x + 157, w.y + 47, 31, 28)) palette.border else palette.raised);
    text(w.x + 169, w.y + 57, "<", palette.teal);
    rounded(w.x + 197, w.y + 47, 475, 28, 0x0e1a27);
    var path_buffer: [256]u8 = undefined;
    const path = fs.path(selected_file orelse folder, &path_buffer) catch "/";
    text(w.x + 208, w.y + 57, path[0..@min(path.len, 56)], palette.text);
    if (selected_file) |file_id| {
        const data = fs.read(file_id) catch "Unable to read this file.";
        text(w.x + 160, w.y + 98, "FILE PREVIEW", palette.teal);
        text(w.x + 496, w.y + 98, "< to return", palette.muted);
        video.rect(w.x + 156, w.y + 117, 516, 327, 0x101722);
        var col: i32 = 0;
        var row: i32 = 0;
        for (data[previewStart(data, preview_page)..]) |ch| {
            if (row >= 19) break;
            if (ch == '\n') {
                col = 0;
                row += 1;
            } else if (ch == '\r') {
                col = 0;
            } else {
                character(w.x + 166 + col * 8, w.y + 128 + row * 16, if (ch >= 32 and ch < 127) ch else '.', palette.text, 1, 1);
                col += 1;
                if (col >= 62) {
                    col = 0;
                    row += 1;
                }
            }
        }
        const size_width = number(w.x + 163, w.y + 461, @intCast(data.len), palette.muted);
        text(w.x + 163 + size_width + 8, w.y + 461, "bytes  |  preview", palette.muted);
        pager(w, preview_page, previewStart(data, preview_page + 1) < data.len);
        return;
    }
    text(w.x + 164, w.y + 98, "NAME", palette.dim);
    text(w.x + 493, w.y + 98, "TYPE", palette.dim);
    text(w.x + 603, w.y + 98, "SIZE", palette.dim);
    video.rect(w.x + 158, w.y + 113, 512, 1, palette.border);
    var index: usize = 0;
    while (index < 10) : (index += 1) {
        const entry = fs.childAt(folder, folder_page * 10 + index) orelse break;
        const y = w.y + 127 + @as(i32, @intCast(index)) * 31;
        if (inside(mouse_x, mouse_y, w.x + 155, y - 6, 516, 29)) rounded(w.x + 155, y - 6, 516, 29, palette.raised);
        if (entry.kind == .directory) folderIcon(w.x + 164, y - 3, palette.teal) else fileIcon(w.x + 167, y - 4, palette.muted);
        text(w.x + 193, y + 1, entry.name[0..@min(entry.name.len, 35)], palette.text);
        text(w.x + 493, y + 1, if (entry.kind == .directory) "Folder" else "File", palette.muted);
        if (entry.kind == .file) _ = number(w.x + 603, y + 1, @intCast(entry.size), palette.muted);
    }
    if (index == 0) {
        text(w.x + 287, w.y + 224, "This folder is empty.", palette.muted);
        text(w.x + 229, w.y + 248, "Create files from your terminal.", palette.dim);
    }
    var count: usize = 0;
    while (fs.childAt(folder, count) != null) : (count += 1) {}
    const count_width = number(w.x + 163, w.y + 461, @intCast(count), palette.muted);
    text(w.x + 163 + count_width + 8, w.y + 461, "items  |  click to open", palette.muted);
    pager(w, folder_page, count > (folder_page + 1) * 10);
}

fn drawAbout() void {
    const w = about_window;
    frame(w, "About", "ZigguratOS", active == .about);
    logo(w.x + 39, w.y + 65, 3, palette.teal);
    largeText(w.x + 123, w.y + 67, "ZIGGURAT", palette.text);
    text(w.x + 125, w.y + 95, "A new foundation.", palette.muted);
    video.rect(w.x + 28, w.y + 127, w.w - 56, 1, palette.border);
    text(w.x + 29, w.y + 153, "ARCHITECTURE", palette.dim);
    text(w.x + 181, w.y + 153, "x86_64 / 64-bit long mode", palette.text);
    text(w.x + 29, w.y + 180, "BUILT WITH", palette.dim);
    text(w.x + 181, w.y + 180, "Zig + Assembly", palette.teal);
    text(w.x + 29, w.y + 207, "DISPLAY", palette.dim);
    text(w.x + 181, w.y + 207, "1024 x 768 / software", palette.text);
    text(w.x + 29, w.y + 234, "ENVIRONMENT", palette.dim);
    text(w.x + 181, w.y + 234, "Kernel shell + desktop", palette.text);
    text(w.x + 29, w.y + 279, "Type help in Terminal to get started.", palette.muted);
    text(w.x + 29, w.y + 297, "An experimental OS, made to be explored.", palette.dim);
}

fn dockButton(x: i32, width: i32, label: []const u8, highlighted: bool, icon: u8) void {
    const hover = inside(mouse_x, mouse_y, x, 704, width, 38);
    if (highlighted or hover) rounded(x, 704, width, 38, if (highlighted) 0x28453f else palette.raised);
    if (icon == 0) {
        video.rect(x + 12, 715, 18, 15, palette.muted);
        video.rect(x + 13, 716, 16, 13, palette.panel);
        text(x + 14, 719, ">_", palette.teal);
    } else if (icon == 1) {
        folderIcon(x + 12, 715, palette.teal);
    } else if (icon == 2) {
        rounded(x + 13, 713, 18, 18, palette.coral);
        text(x + 18, 719, "i", palette.background);
    } else {
        text(x + 12, 719, "#_", palette.muted);
    }
    text(x + 41, 720, label, if (highlighted) palette.teal else palette.text);
    if (highlighted) video.rect(x + 16, 739, width - 32, 2, palette.teal);
}

fn dock() void {
    rounded(234, 697, 560, 54, palette.border);
    rounded(235, 698, 558, 52, 0x122230);
    dockButton(248, 157, "Terminal", terminal_visible and active == .terminal, 0);
    dockButton(414, 119, "Files", files_visible and active == .files, 1);
    dockButton(542, 119, "About", about_visible and active == .about, 2);
    dockButton(670, 111, "TTY", false, 3);
}

fn pointer(x: i32, y: i32) void {
    var row: i32 = 0;
    while (row < 17) : (row += 1) {
        const extent = @divTrunc(row * 11, 16);
        video.rect(x, y + row, extent + 1, 1, 0x040b12);
        if (row > 1 and row < 15 and extent > 1) video.rect(x + 1, y + row, extent - 1, 1, palette.text);
    }
    line(x + 5, y + 13, x + 10, y + 22, 0x040b12);
    line(x + 6, y + 13, x + 11, y + 22, 0x040b12);
    line(x + 5, y + 13, x + 10, y + 20, palette.text);
}

pub fn render(x: i32, y: i32, ticks: u32) void {
    mouse_x = x;
    mouse_y = y;
    background();
    if (terminal_visible and active != .terminal) drawTerminal(ticks);
    if (files_visible and active != .files) drawFiles();
    if (about_visible and active != .about) drawAbout();
    switch (active) {
        .terminal => if (terminal_visible) drawTerminal(ticks),
        .files => if (files_visible) drawFiles(),
        .about => if (about_visible) drawAbout(),
    }
    dock();
    pointer(x, y);
    video.present();
}

fn focusRemaining() void {
    active = if (terminal_visible) .terminal else if (files_visible) .files else .about;
}

fn windowClick(app: App, x: i32, y: i32) bool {
    const w = switch (app) {
        .terminal => terminal,
        .files => files_window,
        .about => about_window,
    };
    const visible = switch (app) {
        .terminal => terminal_visible,
        .files => files_visible,
        .about => about_visible,
    };
    if (!visible or !inside(x, y, w.x, w.y, w.w, w.h)) return false;
    active = app;
    if (inside(x, y, w.x + w.w - 34, w.y + 7, 24, 23)) {
        switch (app) {
            .terminal => terminal_visible = false,
            .files => files_visible = false,
            .about => about_visible = false,
        }
        focusRemaining();
        return true;
    }
    if (app == .terminal and y < w.y + 35) {
        dragging = true;
        drag_x = x - terminal.x;
        drag_y = y - terminal.y;
    }
    if (app == .files) {
        for (shortcuts, 0..) |shortcut, i| {
            const by = w.y + 79 + @as(i32, @intCast(i)) * 37;
            if (inside(x, y, w.x + 9, by, 123, 29)) {
                folder = fs.resolve(fs.root, shortcut.path) catch fs.root;
                selected_file = null;
                folder_page = 0;
                preview_page = 0;
                return true;
            }
        }
        if (inside(x, y, w.x + 157, w.y + 47, 31, 28)) {
            if (selected_file != null) {
                selected_file = null;
            } else if (fs.stat(folder)) |entry| {
                folder = entry.parent;
                folder_page = 0;
            }
        } else if (inside(x, y, w.x + 578, w.y + 450, 29, 24)) {
            if (selected_file != null) {
                if (preview_page > 0) preview_page -= 1;
            } else if (folder_page > 0) folder_page -= 1;
        } else if (inside(x, y, w.x + 644, w.y + 450, 29, 24)) {
            if (selected_file) |file_id| {
                const data = fs.read(file_id) catch "";
                if (previewStart(data, preview_page + 1) < data.len) preview_page += 1;
            } else if (fs.childAt(folder, (folder_page + 1) * 10) != null) folder_page += 1;
        } else if (selected_file == null) {
            var index: usize = 0;
            while (index < 10) : (index += 1) {
                const entry = fs.childAt(folder, folder_page * 10 + index) orelse break;
                const by = w.y + 121 + @as(i32, @intCast(index)) * 31;
                if (inside(x, y, w.x + 155, by, 516, 29)) {
                    if (entry.kind == .directory) {
                        folder = entry.id;
                        folder_page = 0;
                    } else {
                        selected_file = entry.id;
                        preview_page = 0;
                    }
                    break;
                }
            }
        }
    }
    return true;
}

pub fn mouse(x: i32, y: i32, left: bool) Action {
    mouse_x = x;
    mouse_y = y;
    if (!left) dragging = false;
    if (dragging and left) {
        terminal.x = @max(0, @min(video.width - terminal.w, x - drag_x));
        terminal.y = @max(60, @min(690 - terminal.h, y - drag_y));
    }
    const clicked = left and !previous_left;
    previous_left = left;
    if (!clicked) return .none;
    if (inside(x, y, 248, 704, 157, 38)) {
        terminal_visible = true;
        active = .terminal;
        return .none;
    }
    if (inside(x, y, 414, 704, 119, 38)) {
        files_visible = true;
        active = .files;
        return .none;
    }
    if (inside(x, y, 542, 704, 119, 38)) {
        about_visible = true;
        active = .about;
        return .none;
    }
    if (inside(x, y, 670, 704, 111, 38)) return .tty;
    if (windowClick(active, x, y)) return .none;
    // This is the reverse of the inactive-window drawing order.
    if (active != .about and windowClick(.about, x, y)) return .none;
    if (active != .files and windowClick(.files, x, y)) return .none;
    if (active != .terminal and windowClick(.terminal, x, y)) return .none;
    return .none;
}

/// Typing brings the shell forward; the kernel retains ownership of line input.
pub fn key(_: u8) void {
    terminal_visible = true;
    active = .terminal;
}
