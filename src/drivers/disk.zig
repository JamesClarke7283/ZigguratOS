//! Primary-master ATA PIO, bounded to the dedicated Ziggurat image signature.
const io = @import("../arch/x86_64/io.zig");
const std = @import("std");
pub const Error = error{ NoDisk, Timeout, DeviceError, InvalidDisk };
pub var available = false;
fn delay() void {
    for (0..4) |_| _ = io.inb(0x3f6);
}
fn ready(data_required: bool) Error!void {
    var n: usize = 1000000;
    while (n > 0) : (n -= 1) {
        const status = io.inb(0x1f7);
        if (status == 0 or status == 0xff) return Error.NoDisk;
        if (status & 0x80 == 0) {
            if (status & 0x21 != 0) return Error.DeviceError;
            if (!data_required or status & 8 != 0) return;
        }
    }
    return Error.Timeout;
}
fn select(lba: u32, cmd: u8) Error!void {
    if (lba >= 32768) return Error.InvalidDisk;
    try ready(false);
    io.outb(0x1f6, 0xe0 | @as(u8, @truncate(lba >> 24)));
    delay();
    io.outb(0x1f2, 1);
    io.outb(0x1f3, @truncate(lba));
    io.outb(0x1f4, @truncate(lba >> 8));
    io.outb(0x1f5, @truncate(lba >> 16));
    io.outb(0x1f7, cmd);
    delay();
    try ready(true);
}
pub fn readSector(lba: u32, buf: *[512]u8) Error!void {
    try select(lba, 0x20);
    for (0..256) |i| {
        const word = io.inw(0x1f0);
        buf[i * 2] = @truncate(word);
        buf[i * 2 + 1] = @truncate(word >> 8);
    }
    delay();
    try ready(false);
}
pub fn writeSector(lba: u32, buf: *const [512]u8) Error!void {
    if (!available or lba == 0) return Error.InvalidDisk;
    try select(lba, 0x30);
    for (0..256) |i| io.outw(0x1f0, @as(u16, buf[i * 2]) | (@as(u16, buf[i * 2 + 1]) << 8));
    delay();
    try ready(false);
}
pub fn flush() Error!void {
    io.outb(0x1f7, 0xe7);
    delay();
    try ready(false);
}
pub fn init() void {
    io.outb(0x3f6, 2); // Polling mode, no ATA IRQs.
    io.outb(0x1f6, 0xe0);
    delay();
    var sector: [512]u8 = undefined;
    readSector(0, &sector) catch return;
    const signature = "ZIGGURAT-DISK-v1\x00";
    available = std.mem.eql(u8, sector[0..signature.len], signature);
}
