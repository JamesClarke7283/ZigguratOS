//! Alternating snapshot slots: write data, flush, commit header, flush.
const std = @import("std");
const disk = @import("drivers/disk.zig");
const fs = @import("fs.zig");
var buffer: [fs.max_snapshot_size + 512]u8 align(512) = undefined;
var generation: u32 = 0;
var active_slot: usize = 1;
const slots = [_]u32{ 16, 2064 };
const magic = "ZIGSNAP1";
pub const Error = disk.Error || fs.Error || error{CorruptSnapshot};
fn crc(data: []const u8) u32 {
    var value: u32 = 0xffffffff;
    for (data) |byte| {
        value ^= byte;
        for (0..8) |_| value = (value >> 1) ^ (if (value & 1 != 0) @as(u32, 0xedb88320) else 0);
    }
    return ~value;
}
fn get(buf: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, buf[offset..][0..4], .little);
}
fn put(buf: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, buf[offset..][0..4], value, .little);
}
fn loadSlot(slot: usize, header: *const [512]u8) Error!void {
    const length = get(header, 12);
    if (length == 0 or length > fs.max_snapshot_size) return error.CorruptSnapshot;
    const sectors = (length + 511) / 512;
    for (0..sectors) |i| try disk.readSector(slots[slot] + 1 + @as(u32, @intCast(i)), buffer[i * 512 ..][0..512]);
    if (crc(buffer[0..length]) != get(header, 16)) return error.CorruptSnapshot;
    try fs.importSnapshot(buffer[0..length]);
    generation = get(header, 8);
    active_slot = slot;
}
pub fn restore() Error!bool {
    disk.init();
    if (!disk.available) return false;
    var headers: [2][512]u8 = undefined;
    var valid: [2]bool = undefined;
    for (0..2) |i| {
        try disk.readSector(slots[i], &headers[i]);
        valid[i] = std.mem.eql(u8, headers[i][0..8], magic) and get(&headers[i], 20) == crc(headers[i][0..20]);
    }
    if (!valid[0] and !valid[1]) return false;
    const first: usize = if (valid[1] and (!valid[0] or get(&headers[1], 8) > get(&headers[0], 8))) 1 else 0;
    loadSlot(first, &headers[first]) catch {
        const second = 1 - first;
        if (!valid[second]) return error.CorruptSnapshot;
        try loadSlot(second, &headers[second]);
    };
    return true;
}
pub fn save() Error!void {
    if (!disk.available) return error.NoDisk;
    const length = try fs.exportSnapshot(&buffer);
    const sectors = (length + 511) / 512;
    @memset(buffer[length .. sectors * 512], 0);
    const slot = 1 - active_slot;
    for (0..sectors) |i| try disk.writeSector(slots[slot] + 1 + @as(u32, @intCast(i)), buffer[i * 512 ..][0..512]);
    try disk.flush();
    var header: [512]u8 = [_]u8{0} ** 512;
    @memcpy(header[0..8], magic);
    put(&header, 8, generation +% 1);
    put(&header, 12, @intCast(length));
    put(&header, 16, crc(buffer[0..length]));
    put(&header, 20, crc(header[0..20]));
    try disk.writeSector(slots[slot], &header);
    try disk.flush();
    generation +%= 1;
    active_slot = slot;
}
