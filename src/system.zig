const std = @import("std");
const io = @import("arch/x86_64/io.zig");
const interrupts = @import("arch/x86_64/interrupts.zig");
pub var total_memory_kib: u32 = 0;
pub fn uptimeSeconds() u32 {
    return interrupts.now() / 100;
}
var date_buffer: [32]u8 = undefined;
fn cmos(reg: u8) u8 {
    io.outb(0x70, reg);
    return io.inb(0x71);
}
fn decode(value: u8, binary: bool) u8 {
    return if (binary) value else (value >> 4) * 10 + (value & 15);
}
pub fn dateString() []const u8 {
    var tries: usize = 100000;
    while (cmos(0x0a) & 0x80 != 0 and tries > 0) : (tries -= 1) {}
    const status = cmos(0x0b);
    const binary = status & 4 != 0;
    const raw_hour = cmos(4);
    var hour = decode(raw_hour & 0x7f, binary);
    if (status & 2 == 0) hour = (hour % 12) + @as(u8, if (raw_hour & 0x80 != 0) 12 else 0);
    return std.fmt.bufPrint(&date_buffer, "20{d:0>2}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{
        decode(cmos(9), binary), decode(cmos(8), binary), decode(cmos(7), binary), hour, decode(cmos(2), binary), decode(cmos(0), binary),
    }) catch "RTC unavailable";
}
pub fn shutdown() noreturn {
    io.outw(0x604, 0x2000);
    io.outw(0xb004, 0x2000);
    io.outl(0xf4, 0x10);
    io.cli();
    while (true) io.halt();
}
pub fn reboot() noreturn {
    io.cli();
    var tries: usize = 100000;
    while (io.inb(0x64) & 2 != 0 and tries > 0) : (tries -= 1) {}
    io.outb(0x64, 0xfe);
    while (true) io.halt();
}
