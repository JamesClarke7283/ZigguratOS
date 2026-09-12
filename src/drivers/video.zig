const io = @import("../arch/x86_64/io.zig");
pub const width: i32 = 1024;
pub const height: i32 = 768;
var backbuffer: [1024 * 768]u32 align(4096) = undefined;
var framebuffer: ?[*]volatile u32 = null;
pub var active = false;
fn pciRead(slot: u5, offset: u8) u32 {
    io.outl(0xcf8, 0x80000000 | (@as(u32, slot) << 11) | offset);
    return io.inl(0xcfc);
}
fn reg(index: u16, value: u16) void {
    io.outw(0x1ce, index);
    io.outw(0x1cf, value);
}
pub fn init() bool {
    if (active) return true;
    var address: u32 = 0;
    for (0..32) |i| {
        const slot: u5 = @intCast(i);
        if (pciRead(slot, 0) == 0x11111234) {
            address = pciRead(slot, 0x10) & 0xfffffff0;
            const command = pciRead(slot, 4);
            io.outl(0xcf8, 0x80000000 | (@as(u32, slot) << 11) | 4);
            io.outl(0xcfc, command | 3);
            break;
        }
    }
    if (address == 0 or address == 0xfffffff0) return false;
    io.outw(0x1ce, 0);
    const id = io.inw(0x1cf);
    if (id < 0xb0c0 or id > 0xb0c5) return false;
    reg(4, 0);
    reg(1, width);
    reg(2, height);
    reg(3, 32);
    reg(6, width);
    reg(8, 0);
    reg(9, 0);
    reg(4, 0x41);
    framebuffer = @ptrFromInt(address);
    active = true;
    @memset(&backbuffer, 0);
    return true;
}
pub fn pixel(x: i32, y: i32, color: u32) void {
    if (x >= 0 and y >= 0 and x < width and y < height) backbuffer[@intCast(y * width + x)] = color;
}
pub fn rect(x: i32, y: i32, w: i32, h: i32, color: u32) void {
    const x0 = @max(0, x);
    const y0 = @max(0, y);
    const x1 = @min(width, x + w);
    const y1 = @min(height, y + h);
    if (x1 <= x0 or y1 <= y0) return;
    var yy = y0;
    while (yy < y1) : (yy += 1) {
        const start: usize = @intCast(yy * width + x0);
        @memset(backbuffer[start..][0..@intCast(x1 - x0)], color);
    }
}
pub fn present() void {
    if (framebuffer) |fb| for (&backbuffer, 0..) |*color, i| {
        fb[i] = color.*;
    };
}
