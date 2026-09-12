const io = @import("../arch/x86_64/io.zig");
pub const Key = enum { enter, backspace, delete, left, right, up, down, home, end, tab, escape, f1, f2, ctrl_c, ctrl_l, ctrl_u, ctrl_d, ctrl_a, ctrl_e };
pub const Mouse = struct { x: i32, y: i32, left: bool };
pub const Event = union(enum) { character: u8, key: Key, mouse: Mouse, none };
pub var mouse_x: i32 = 800;
pub var mouse_y: i32 = 640;
var left_shift = false;
var right_shift = false;
var ctrl = false;
var caps = false;
var extended = false;
var mouse_enabled = false;
var packet: [3]u8 = undefined;
var packet_index: usize = 0;
fn waitWrite() bool {
    var n: usize = 100000;
    while (n > 0) : (n -= 1) {
        if (io.inb(0x64) & 2 == 0) return true;
    }
    return false;
}
fn command(value: u8) void {
    if (waitWrite()) io.outb(0x64, value);
}
fn data(value: u8) void {
    if (waitWrite()) io.outb(0x60, value);
}
fn readWait() ?u8 {
    var n: usize = 100000;
    while (n > 0) : (n -= 1) {
        if (io.inb(0x64) & 1 != 0) return io.inb(0x60);
    }
    return null;
}
fn mouseCommand(value: u8) bool {
    command(0xd4);
    data(value);
    return (readWait() orelse 0) == 0xfa;
}
pub fn init() void {
    command(0xad);
    command(0xa7);
    while (io.inb(0x64) & 1 != 0) _ = io.inb(0x60);
    command(0x20);
    const config = readWait() orelse 0x40;
    command(0x60);
    data((config | 0x40) & ~@as(u8, 0x33));
    command(0xae);
    command(0xa8);
    _ = mouseCommand(0xf6);
    mouse_enabled = mouseCommand(0xf4);
}
const unshifted = [_]u8{
    0,   0,   '1', '2', '3', '4', '5', '6', '7',  '8', '9', '0',  '-', '=', 0,   0,
    'q', 'w', 'e', 'r', 't', 'y', 'u', 'i', 'o',  'p', '[', ']',  0,   0,   'a', 's',
    'd', 'f', 'g', 'h', 'j', 'k', 'l', ';', '\'', '`', 0,   '\\', 'z', 'x', 'c', 'v',
    'b', 'n', 'm', ',', '.', '/', 0,   '*', 0,    ' ',
};
const shifted = [_]u8{
    0,   0,   '!', '@', '#', '$', '%', '^', '&', '*', '(', ')', '_', '+', 0,   0,
    'Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P', '{', '}', 0,   0,   'A', 'S',
    'D', 'F', 'G', 'H', 'J', 'K', 'L', ':', '"', '~', 0,   '|', 'Z', 'X', 'C', 'V',
    'B', 'N', 'M', '<', '>', '?', 0,   '*', 0,   ' ',
};
fn keyboard(code: u8) Event {
    if (code == 0xe0) {
        extended = true;
        return .none;
    }
    const ext = extended;
    extended = false;
    const released = code & 0x80 != 0;
    const scan = code & 0x7f;
    if (scan == 0x2a and !ext) {
        left_shift = !released;
        return .none;
    }
    if (scan == 0x36 and !ext) {
        right_shift = !released;
        return .none;
    }
    if (scan == 0x1d) {
        ctrl = !released;
        return .none;
    }
    if (released) return .none;
    if (scan == 0x3a) {
        caps = !caps;
        return .none;
    }
    if (ext) return switch (scan) {
        0x4b => .{ .key = .left },
        0x4d => .{ .key = .right },
        0x48 => .{ .key = .up },
        0x50 => .{ .key = .down },
        0x47 => .{ .key = .home },
        0x4f => .{ .key = .end },
        0x53 => .{ .key = .delete },
        0x1c => .{ .key = .enter },
        else => .none,
    };
    switch (scan) {
        0x1c => return .{ .key = .enter },
        0x0e => return .{ .key = .backspace },
        0x0f => return .{ .key = .tab },
        0x01 => return .{ .key = .escape },
        0x3b => return .{ .key = .f1 },
        0x3c => return .{ .key = .f2 },
        else => {},
    }
    if (scan >= unshifted.len) return .none;
    var ch = unshifted[scan];
    if (ctrl) return switch (ch) {
        'c' => .{ .key = .ctrl_c },
        'l' => .{ .key = .ctrl_l },
        'u' => .{ .key = .ctrl_u },
        'd' => .{ .key = .ctrl_d },
        'a' => .{ .key = .ctrl_a },
        'e' => .{ .key = .ctrl_e },
        else => .none,
    };
    if (left_shift or right_shift) ch = shifted[scan];
    if (caps and ch >= 'a' and ch <= 'z') ch -= 32 else if (caps and ch >= 'A' and ch <= 'Z') ch += 32;
    return if (ch == 0) .none else .{ .character = ch };
}
pub fn poll() ?Event {
    const status = io.inb(0x64);
    if (status & 1 == 0) return null;
    const byte = io.inb(0x60);
    if (status & 0x20 == 0) return keyboard(byte);
    if (!mouse_enabled) return .none;
    if (packet_index == 0 and byte & 8 == 0) return .none;
    packet[packet_index] = byte;
    packet_index += 1;
    if (packet_index < 3) return .none;
    packet_index = 0;
    if (packet[0] & 0xc0 == 0) {
        const dx: i32 = @as(i32, packet[1]) - @as(i32, if (packet[0] & 0x10 != 0) 256 else 0);
        const dy: i32 = @as(i32, packet[2]) - @as(i32, if (packet[0] & 0x20 != 0) 256 else 0);
        mouse_x = @max(0, @min(1023, mouse_x + dx));
        mouse_y = @max(0, @min(767, mouse_y - dy));
    }
    return .{ .mouse = .{ .x = mouse_x, .y = mouse_y, .left = packet[0] & 1 != 0 } };
}
