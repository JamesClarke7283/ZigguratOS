const std = @import("std");
const io = @import("arch/x86_64/io.zig");
const serial = @import("drivers/serial.zig");
pub const cols = 80;
pub const rows = 25;
pub const Cell = struct { ch: u8 = ' ', fg: u32 = 0xe3eaf5, bg: u32 = 0x101722 };
pub var cells: [rows][cols]Cell = [_][cols]Cell{[_]Cell{.{}} ** cols} ** rows;
pub var cursor_x: usize = 0;
pub var cursor_y: usize = 0;
pub var revision: usize = 0;
pub var graphics = false;
pub var foreground: u32 = 0xe3eaf5;
var input_x: usize = 0;
var input_y: usize = 0;
var input_size: usize = 0;
const vga: [*]volatile u16 = @ptrFromInt(0xb8000);

pub fn flush() void {
    revision +%= 1;
    if (graphics) return;
    for (&cells, 0..) |*row, y| for (row, 0..) |cell, x| {
        const attr: u16 = if (cell.fg == 0x63dbc1) 0x0b else if (cell.fg == 0xffb088) 0x0e else 0x07;
        vga[y * cols + x] = (attr << 8) | cell.ch;
    };
    const pos: u16 = @intCast(cursor_y * cols + cursor_x);
    io.outb(0x3d4, 14);
    io.outb(0x3d5, @truncate(pos >> 8));
    io.outb(0x3d4, 15);
    io.outb(0x3d5, @truncate(pos));
}
pub fn clear() void {
    serial.write("\x1b[2J\x1b[H");
    for (&cells) |*row| for (row) |*cell| {
        cell.* = .{};
    };
    cursor_x = 0;
    cursor_y = 0;
    flush();
}
fn scroll() void {
    for (0..rows - 1) |y| cells[y] = cells[y + 1];
    cells[rows - 1] = [_]Cell{.{}} ** cols;
    cursor_y = rows - 1;
    if (input_y > 0) input_y -= 1;
}
fn putVisual(ch: u8) void {
    switch (ch) {
        '\n' => {
            cursor_x = 0;
            cursor_y += 1;
        },
        '\r' => cursor_x = 0,
        '\x08' => {
            if (cursor_x > 0) {
                cursor_x -= 1;
                cells[cursor_y][cursor_x] = .{};
            }
        },
        '\t' => {
            var n: usize = 4 - (cursor_x % 4);
            while (n > 0) : (n -= 1) putVisual(' ');
        },
        else => if (ch >= 32) {
            cells[cursor_y][cursor_x] = .{ .ch = ch, .fg = foreground };
            cursor_x += 1;
            if (cursor_x >= cols) {
                cursor_x = 0;
                cursor_y += 1;
            }
        },
    }
    if (cursor_y >= rows) scroll();
}
pub fn write(s: []const u8) void {
    serial.write(s);
    for (s) |ch| putVisual(ch);
    flush();
}
pub fn print(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    write(std.fmt.bufPrint(&buf, fmt, args) catch "[format overflow]");
}
pub fn beginInput() void {
    input_x = cursor_x;
    input_y = cursor_y;
    input_size = 0;
}
pub fn redrawInput(line: []const u8, caret: usize) void {
    cursor_x = input_x;
    cursor_y = input_y;
    for (line) |ch| putVisual(ch);
    const end_x = cursor_x;
    const end_y = cursor_y;
    if (input_size > line.len) for (0..input_size - line.len) |_| putVisual(' ');
    _ = end_x;
    _ = end_y;
    const pos = input_x + caret;
    cursor_x = pos % cols;
    cursor_y = @min(input_y + pos / cols, rows - 1);
    input_size = line.len;
    flush();
}
pub fn endInput(line_len: usize) void {
    const pos = input_x + line_len;
    cursor_x = pos % cols;
    cursor_y = @min(input_y + pos / cols, rows - 1);
    write("\n");
}
