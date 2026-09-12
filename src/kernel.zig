const std = @import("std");
const io = @import("arch/x86_64/io.zig");
const interrupts = @import("arch/x86_64/interrupts.zig");
const serial = @import("drivers/serial.zig");
const input = @import("drivers/input.zig");
const video = @import("drivers/video.zig");
const console = @import("console.zig");
const system = @import("system.zig");
const fs = @import("fs.zig");
const shell = @import("shell.zig");
const editor = @import("editor.zig");
const desktop = @import("desktop.zig");
const font = @import("font.zig");
const storage = @import("storage.zig");
var graphical = false;
var dirty = true;

pub const panic = std.debug.FullPanic(panicHandler);
fn panicHandler(message: []const u8, _: ?usize) noreturn {
    io.cli();
    serial.write("\nKERNEL PANIC: ");
    serial.write(message);
    serial.write("\n");
    while (true) io.halt();
}
fn mode(gui: bool) u8 {
    if (gui) {
        if (!video.init()) {
            console.write("startx: QEMU standard VGA device unavailable (use -vga std).\n");
            return 1;
        }
        console.graphics = true;
        if (!graphical) desktop.init();
        graphical = true;
        console.write("Desktop ready. F1: TTY  F2: desktop.\n");
    } else {
        graphical = false;
        console.write("TTY ready. Type startx or press F2 for the desktop.\n");
    }
    dirty = true;
    return 0;
}
fn action(a: shell.Action) u8 {
    switch (a) {
        .none => {},
        .startx => return mode(true),
        .tty => return mode(false),
        .shutdown => {
            console.write("Shutting down ZigguratOS.\n");
            system.shutdown();
        },
        .reboot => {
            console.write("Rebooting ZigguratOS.\n");
            system.reboot();
        },
        .save => {
            storage.save() catch |err| {
                console.print("sync: {s} (use the dedicated QEMU data disk)\n", .{@errorName(err)});
                return 1;
            };
            console.write("Filesystem synced to disk.\n");
        },
    }
    return 0;
}
fn event(e: input.Event) void {
    switch (e) {
        .none => return,
        .mouse => |m| {
            if (graphical and desktop.mouse(m.x, m.y, m.left) == .tty) {
                console.write("\n");
                _ = mode(false);
                editor.resumePrompt();
            }
            dirty = true;
            return;
        },
        .key => |k| {
            if (k == .f1 or k == .f2) {
                console.write("\n");
                _ = mode(k == .f2);
                editor.resumePrompt();
                return;
            }
            if (graphical) desktop.key(0);
        },
        .character => |ch| if (graphical) desktop.key(ch),
    }
    if (editor.handle(e)) |a| {
        _ = action(a);
        editor.prompt();
    }
    dirty = true;
}
fn renderTty() void {
    video.rect(0, 0, video.width, video.height, 0x101722);
    const ox = 32;
    const oy = 32;
    for (&console.cells, 0..) |*row, y| for (row, 0..) |cell, x| {
        for (font.glyph(cell.ch), 0..) |bits, gy| {
            for (0..8) |gx| {
                if (bits & (@as(u8, 0x80) >> @as(u3, @intCast(gx))) != 0)
                    video.rect(ox + @as(i32, @intCast(x * 12 + gx * 2)), oy + @as(i32, @intCast(y * 28 + gy * 3)), 2, 3, cell.fg);
            }
        }
    };
    if (interrupts.now() / 50 % 2 == 0) video.rect(ox + @as(i32, @intCast(console.cursor_x * 12)), oy + @as(i32, @intCast(console.cursor_y * 28)) + 23, 8, 2, 0x63dbc1);
    video.present();
}
export fn kernel_main(magic: u32, info_address: u32) callconv(.c) noreturn {
    serial.init();
    console.clear();
    console.foreground = 0x63dbc1;
    console.write("\n  Z I G G U R A T   O S\n");
    console.foreground = 0xe3eaf5;
    console.write("  x86-64 / Zig 0.15.2 / bare metal\n\n");
    if (magic != 0x2badb002) @panic("invalid Multiboot magic");
    const info: [*]const u32 = @ptrFromInt(@as(usize, info_address));
    if (info[0] & 1 != 0) system.total_memory_kib = info[2] + 1024;
    console.print("[ok] Long mode, 4 GiB identity map, {d} MiB RAM\n", .{system.total_memory_kib / 1024});
    interrupts.init();
    console.write("[ok] Exception handlers, PIC and 100 Hz timer\n");
    input.init();
    console.write("[ok] PS/2 keyboard and mouse, COM1 serial console\n");
    fs.init();
    const restored = storage.restore() catch |err| blk: {
        console.print("[warn] Snapshot restore: {s}; using fresh filesystem\n", .{@errorName(err)});
        break :blk false;
    };
    console.write(if (restored) "[ok] Filesystem restored from data disk\n" else "[ok] Filesystem ready (type sync to save to a data disk)\n");
    shell.init();
    shell.action_handler = &action;
    console.write("\nWelcome, guest. Type help for commands or startx for the desktop.\n");
    console.write("Tab completes names. Arrow keys edit/history. Ctrl+C cancels.\n\n");
    editor.prompt();
    io.sti();
    var last_frame: u32 = 0;
    var last_blink: u32 = 0;
    while (true) {
        var drained: usize = 0;
        while (drained < 128) : (drained += 1) {
            const e = input.poll() orelse break;
            event(e);
        }
        drained = 0;
        while (drained < 128) : (drained += 1) {
            const ch = serial.read() orelse break;
            event(editor.fromSerial(ch));
        }
        const now = interrupts.now();
        if (now / 50 != last_blink) {
            last_blink = now / 50;
            dirty = true;
        }
        if (video.active and dirty and now -% last_frame >= 3) {
            if (graphical) desktop.render(input.mouse_x, input.mouse_y, now) else renderTty();
            dirty = false;
            last_frame = now;
        }
        io.halt();
    }
}
