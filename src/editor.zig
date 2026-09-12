const std = @import("std");
const console = @import("console.zig");
const serial = @import("drivers/serial.zig");
const input = @import("drivers/input.zig");
const shell = @import("shell.zig");
const fs = @import("fs.zig");
var line: [512]u8 = undefined;
var length: usize = 0;
var caret: usize = 0;
var history: [16][512]u8 = undefined;
var history_lengths: [16]usize = [_]usize{0} ** 16;
var history_count: usize = 0;
var history_index: usize = 0;
var draft: [512]u8 = undefined;
var draft_length: usize = 0;
var escape_state: u8 = 0;
var escape_number: u8 = 0;
var last_cr = false;
var serial_caret: usize = 0;
var serial_input_column: usize = 0;
pub fn prompt() void {
    console.foreground = 0x63dbc1;
    console.print("guest@ziggurat:{s}$ ", .{shell.cwd()});
    console.foreground = 0xe3eaf5;
    console.beginInput();
    history_index = history_count;
    serial_caret = 0;
    serial_input_column = console.cursor_x;
}
pub fn resumePrompt() void {
    prompt();
    redrawSerial();
    redraw();
}
fn serialControl(comptime fmt: []const u8, args: anytype) void {
    var buffer: [40]u8 = undefined;
    serial.write(std.fmt.bufPrint(&buffer, fmt, args) catch return);
}
fn moveSerial(to: usize) void {
    if (to == serial_caret) return;
    // The serial console uses an 80-column VT100-compatible terminal.
    const old_row = (serial_input_column + serial_caret) / console.cols;
    const new_row = (serial_input_column + to) / console.cols;
    if (old_row > new_row) serialControl("\x1b[{d}A", .{old_row - new_row});
    if (new_row > old_row) serialControl("\x1b[{d}B", .{new_row - old_row});
    serialControl("\x1b[{d}G", .{(serial_input_column + to) % console.cols + 1});
    serial_caret = to;
}
fn redrawSerial() void {
    moveSerial(0);
    serial.write("\x1b[J");
    serial.write(line[0..length]);
    serial_caret = length;
    moveSerial(caret);
}
fn redraw() void {
    console.redrawInput(line[0..length], caret);
}
fn replace(text: []const u8) void {
    @memcpy(line[0..text.len], text);
    length = text.len;
    caret = length;
    redrawSerial();
    redraw();
}
fn remember() void {
    if (length == 0) return;
    if (history_count > 0 and std.mem.eql(u8, line[0..length], history[history_count - 1][0..history_lengths[history_count - 1]])) return;
    if (history_count == history.len) {
        for (0..history.len - 1) |i| {
            history[i] = history[i + 1];
            history_lengths[i] = history_lengths[i + 1];
        }
        history_count -= 1;
    }
    @memcpy(history[history_count][0..length], line[0..length]);
    history_lengths[history_count] = length;
    history_count += 1;
}
fn complete() void {
    if (caret != length) return;
    var start = length;
    while (start > 0 and line[start - 1] != ' ') : (start -= 1) {}
    const token = line[start..length];
    var match: [512]u8 = undefined;
    var match_len: usize = 0;
    var matches: usize = 0;
    if (start == 0) {
        const commands = [_][]const u8{ "help", "pwd", "ls", "cd", "cat", "echo", "mkdir", "touch", "rm", "rmdir", "cp", "mv", "grep", "wc", "head", "tail", "clear", "uname", "whoami", "date", "uptime", "free", "df", "stat", "tree", "env", "export", "history", "startx", "tty", "shutdown", "reboot", "sync" };
        for (commands) |cmd| if (std.mem.startsWith(u8, cmd, token)) {
            matches += 1;
            @memcpy(match[0..cmd.len], cmd);
            match_len = cmd.len;
        };
    } else {
        var dir_path = shell.cwd();
        var prefix: []const u8 = token;
        var path_prefix: []const u8 = "";
        const base = fs.resolve(fs.root, shell.cwd()) catch return;
        if (std.mem.lastIndexOfScalar(u8, token, '/')) |slash| {
            dir_path = if (slash == 0) "/" else token[0..slash];
            prefix = token[slash + 1 ..];
            path_prefix = token[0 .. slash + 1];
        }
        const dir = fs.resolve(base, dir_path) catch return;
        var idx: usize = 0;
        while (fs.childAt(dir, idx)) |entry| : (idx += 1) {
            if (std.mem.startsWith(u8, entry.name, prefix)) {
                matches += 1;
                match_len = path_prefix.len + entry.name.len;
                if (match_len + 1 >= match.len) return;
                @memcpy(match[0..path_prefix.len], path_prefix);
                @memcpy(match[path_prefix.len..match_len], entry.name);
                if (entry.kind == .directory) {
                    match[match_len] = '/';
                    match_len += 1;
                }
            }
        }
    }
    if (matches == 1 and start + match_len < line.len) {
        @memcpy(line[start..][0..match_len], match[0..match_len]);
        length = start + match_len;
        caret = length;
        redrawSerial();
        redraw();
    }
}
pub fn handle(event: input.Event) ?shell.Action {
    switch (event) {
        .character => |ch| {
            if (length >= line.len - 1) {
                serial.put(7);
                return null;
            }
            const append = caret == length;
            std.mem.copyBackwards(u8, line[caret + 1 .. length + 1], line[caret..length]);
            line[caret] = ch;
            length += 1;
            caret += 1;
            if (append) {
                serial.put(ch);
                serial_caret = caret;
            } else redrawSerial();
            redraw();
        },
        .key => |key| switch (key) {
            .enter => {
                moveSerial(length);
                console.endInput(length);
                remember();
                const action = shell.execute(line[0..length]);
                length = 0;
                caret = 0;
                return action;
            },
            .backspace => if (caret > 0) {
                std.mem.copyForwards(u8, line[caret - 1 .. length - 1], line[caret..length]);
                caret -= 1;
                length -= 1;
                redrawSerial();
                redraw();
            },
            .delete, .ctrl_d => if (caret < length) {
                std.mem.copyForwards(u8, line[caret .. length - 1], line[caret + 1 .. length]);
                length -= 1;
                redrawSerial();
                redraw();
            },
            .left => {
                if (caret > 0) caret -= 1;
                moveSerial(caret);
                redraw();
            },
            .right => {
                if (caret < length) caret += 1;
                moveSerial(caret);
                redraw();
            },
            .home, .ctrl_a => {
                caret = 0;
                moveSerial(caret);
                redraw();
            },
            .end, .ctrl_e => {
                caret = length;
                moveSerial(caret);
                redraw();
            },
            .up => if (history_index > 0) {
                if (history_index == history_count) {
                    @memcpy(draft[0..length], line[0..length]);
                    draft_length = length;
                }
                history_index -= 1;
                replace(history[history_index][0..history_lengths[history_index]]);
            },
            .down => if (history_index < history_count) {
                history_index += 1;
                replace(if (history_index == history_count) draft[0..draft_length] else history[history_index][0..history_lengths[history_index]]);
            },
            .ctrl_c => {
                moveSerial(length);
                console.write("^C\n");
                length = 0;
                caret = 0;
                prompt();
            },
            .ctrl_u => {
                length = 0;
                caret = 0;
                redrawSerial();
                redraw();
            },
            .ctrl_l => {
                console.clear();
                prompt();
                redrawSerial();
                redraw();
            },
            .tab => complete(),
            else => {},
        },
        else => {},
    }
    return null;
}
pub fn fromSerial(ch: u8) input.Event {
    if (escape_state == 1) {
        escape_state = if (ch == '[' or ch == 'O') 2 else 0;
        return .none;
    }
    if (escape_state == 2) {
        if (ch >= '0' and ch <= '9') {
            escape_number = ch - '0';
            return .none;
        }
        escape_state = 0;
        return switch (ch) {
            'A' => .{ .key = .up },
            'B' => .{ .key = .down },
            'C' => .{ .key = .right },
            'D' => .{ .key = .left },
            'H' => .{ .key = .home },
            'F' => .{ .key = .end },
            '~' => if (escape_number == 3) .{ .key = .delete } else .none,
            else => .none,
        };
    }
    if (ch == 27) {
        escape_state = 1;
        escape_number = 0;
        return .none;
    }
    if (ch == '\n' and last_cr) {
        last_cr = false;
        return .none;
    }
    last_cr = ch == '\r';
    return switch (ch) {
        '\r', '\n' => .{ .key = .enter },
        8, 127 => .{ .key = .backspace },
        9 => .{ .key = .tab },
        3 => .{ .key = .ctrl_c },
        12 => .{ .key = .ctrl_l },
        21 => .{ .key = .ctrl_u },
        4 => .{ .key = .ctrl_d },
        1 => .{ .key = .ctrl_a },
        5 => .{ .key = .ctrl_e },
        32...126 => .{ .character = ch },
        else => .none,
    };
}
