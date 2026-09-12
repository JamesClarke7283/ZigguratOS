const io = @import("../arch/x86_64/io.zig");
pub fn init() void {
    io.outb(0x3f9, 0);
    io.outb(0x3fb, 0x80);
    io.outb(0x3f8, 1);
    io.outb(0x3f9, 0);
    io.outb(0x3fb, 3);
    io.outb(0x3fa, 0xc7);
    io.outb(0x3fc, 0x0b);
}
pub fn put(ch: u8) void {
    var timeout: usize = 100000;
    while (io.inb(0x3fd) & 0x20 == 0 and timeout > 0) : (timeout -= 1) {}
    if (timeout > 0) io.outb(0x3f8, ch);
}
pub fn write(s: []const u8) void {
    for (s) |ch| {
        if (ch == '\n') put('\r');
        put(ch);
    }
}
pub fn read() ?u8 {
    return if (io.inb(0x3fd) & 1 != 0) io.inb(0x3f8) else null;
}
