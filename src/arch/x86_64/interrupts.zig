const io = @import("io.zig");
const serial = @import("../../drivers/serial.zig");
const std = @import("std");
extern const isr_table: [33]usize;
const Gate = packed struct {
    low: u16,
    selector: u16 = 8,
    ist: u8 = 0,
    flags: u8 = 0x8e,
    middle: u16,
    high: u32,
    reserved: u32 = 0,
};
var idt: [256]Gate align(16) = undefined;
const Descriptor = packed struct { limit: u16, base: u64 };
pub var ticks: u32 = 0;
pub fn now() u32 {
    return @as(*volatile u32, &ticks).*;
}
pub fn init() void {
    for (&idt) |*gate| {
        gate.* = .{ .low = 0, .middle = 0, .high = 0, .flags = 0 };
    }
    for (isr_table, 0..) |addr, n| idt[n] = .{
        .low = @truncate(addr),
        .middle = @truncate(addr >> 16),
        .high = @truncate(addr >> 32),
    };
    const descriptor = Descriptor{ .limit = @sizeOf(@TypeOf(idt)) - 1, .base = @intFromPtr(&idt) };
    asm volatile ("lidt (%[ptr])"
        :
        : [ptr] "r" (&descriptor),
        : .{ .memory = true });
    io.outb(0x20, 0x11);
    io.wait();
    io.outb(0xa0, 0x11);
    io.wait();
    io.outb(0x21, 32);
    io.wait();
    io.outb(0xa1, 40);
    io.wait();
    io.outb(0x21, 4);
    io.wait();
    io.outb(0xa1, 2);
    io.wait();
    io.outb(0x21, 1);
    io.wait();
    io.outb(0xa1, 1);
    io.wait();
    io.outb(0x21, 0xfe);
    io.outb(0xa1, 0xff);
    const divisor: u16 = 11932; // PIT ~100 Hz
    io.outb(0x43, 0x36);
    io.outb(0x40, @truncate(divisor));
    io.outb(0x40, @truncate(divisor >> 8));
}
export fn interrupt_handler(frame: [*]const u64) callconv(.c) void {
    const vector = frame[15];
    if (vector == 32) {
        @as(*volatile u32, &ticks).* +%= 1;
        io.outb(0x20, 0x20);
        return;
    }
    var buf: [200]u8 = undefined;
    serial.write(std.fmt.bufPrint(&buf, "\nKERNEL EXCEPTION vector={d} error=0x{x} rip=0x{x}\n", .{ vector, frame[16], frame[17] }) catch "exception\n");
    io.cli();
    while (true) io.halt();
}
