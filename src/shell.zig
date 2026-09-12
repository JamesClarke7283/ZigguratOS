//! A bounded command interpreter. Commands run in-kernel with explicit stream buffers.
const std = @import("std");
const builtin = @import("builtin");
const fs = @import("fs.zig");
const console = if (builtin.is_test) TestConsole else @import("console.zig");
const system = if (builtin.is_test) TestSystem else @import("system.zig");

pub const Action = enum { none, startx, tty, shutdown, reboot, save };
/// The kernel may install a handler to execute each action before the next command.
/// Its return value becomes $?, including storage or power-control failures.
pub var action_handler: ?*const fn (Action) u8 = null;
pub const stream_capacity = 16384;
const max_args = 32;
const TokenKind = enum { word, pipe, input, output, append };
const Token = struct { kind: TokenKind, text: []const u8 = "" };
const ParseError = error{ Syntax, TooManyArguments, CommandTooLong, InvalidVariable };
const Env = struct { name: [32]u8 = undefined, value: [256]u8 = undefined, name_len: usize = 0, value_len: usize = 0 };
var current_dir: fs.NodeId = fs.root;
var cwd_buffer: [fs.max_path]u8 = undefined;
var status: u8 = 0;
var status_buffer: [4]u8 = undefined;
var environment: [16]Env = [_]Env{.{}} ** 16;
var stream_a: [stream_capacity]u8 = undefined;
var stream_b: [stream_capacity]u8 = undefined;
var history_lines: [32][512]u8 = undefined;
var history_lengths: [32]usize = [_]usize{0} ** 32;
var history_total: usize = 0;

pub fn init() void {
    current_dir = fs.resolve(fs.root, "/home/guest") catch fs.root;
    status = 0;
    history_total = 0;
    for (&environment) |*entry| entry.name_len = 0;
    setEnv("HOME", "/home/guest") catch unreachable;
    setEnv("USER", "guest") catch unreachable;
    setEnv("SHELL", "/bin/zigsh") catch unreachable;
    setEnv("TERM", "ziggurat") catch unreachable;
    setEnv("PATH", "/bin") catch unreachable;
}

pub fn cwdId() fs.NodeId {
    return current_dir;
}
pub fn cwd() []const u8 {
    return fs.path(current_dir, &cwd_buffer) catch "/";
}
pub fn lastStatus() u8 {
    return status;
}

fn setEnv(name: []const u8, value: []const u8) ParseError!void {
    if (name.len == 0 or name.len > 32 or value.len > 256) return ParseError.InvalidVariable;
    for (name, 0..) |c, i| if (!(std.ascii.isAlphabetic(c) or c == '_' or (i != 0 and std.ascii.isDigit(c)))) return ParseError.InvalidVariable;
    if (std.mem.eql(u8, name, "PWD")) return ParseError.InvalidVariable;
    var empty: ?*Env = null;
    for (&environment) |*entry| {
        if (entry.name_len == 0) {
            if (empty == null) empty = entry;
            continue;
        }
        if (std.mem.eql(u8, entry.name[0..entry.name_len], name)) {
            @memcpy(entry.value[0..value.len], value);
            entry.value_len = value.len;
            return;
        }
    }
    const entry = empty orelse return ParseError.InvalidVariable;
    @memcpy(entry.name[0..name.len], name);
    @memcpy(entry.value[0..value.len], value);
    entry.name_len = name.len;
    entry.value_len = value.len;
}

fn getEnv(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "PWD")) return cwd();
    if (std.mem.eql(u8, name, "?")) return std.fmt.bufPrint(&status_buffer, "{d}", .{status}) catch "1";
    for (&environment) |*entry| if (entry.name_len != 0 and std.mem.eql(u8, name, entry.name[0..entry.name_len])) return entry.value[0..entry.value_len];
    return "";
}

fn addBytes(arena: []u8, used: *usize, bytes: []const u8) ParseError!void {
    if (bytes.len > arena.len - used.*) return ParseError.CommandTooLong;
    @memcpy(arena[used.* .. used.* + bytes.len], bytes);
    used.* += bytes.len;
}

fn expandVariable(line: []const u8, index: *usize, arena: []u8, used: *usize) ParseError!void {
    index.* += 1;
    if (index.* == line.len) {
        try addBytes(arena, used, "$");
        return;
    }
    if (line[index.*] == '?') {
        try addBytes(arena, used, getEnv("?"));
        index.* += 1;
        return;
    }
    const braced = line[index.*] == '{';
    if (braced) index.* += 1;
    const start = index.*;
    while (index.* < line.len and (std.ascii.isAlphanumeric(line[index.*]) or line[index.*] == '_')) index.* += 1;
    if (braced) {
        if (index.* >= line.len or line[index.*] != '}') return ParseError.Syntax;
        try addBytes(arena, used, getEnv(line[start..index.*]));
        index.* += 1;
    } else if (start == index.*) {
        try addBytes(arena, used, "$");
    } else try addBytes(arena, used, getEnv(line[start..index.*]));
}

fn lex(line: []const u8, tokens: []Token, arena: []u8) ParseError![]Token {
    var i: usize = 0;
    var count: usize = 0;
    var used: usize = 0;
    while (i < line.len) {
        if (line[i] == ' ' or line[i] == '\t' or line[i] == '\r') {
            i += 1;
            continue;
        }
        if (line[i] == '#') break;
        if (count == tokens.len) return ParseError.TooManyArguments;
        switch (line[i]) {
            '|' => {
                tokens[count] = .{ .kind = .pipe };
                i += 1;
            },
            '<' => {
                tokens[count] = .{ .kind = .input };
                i += 1;
            },
            '>' => {
                i += 1;
                const append = i < line.len and line[i] == '>';
                if (append) i += 1;
                tokens[count] = .{ .kind = if (append) .append else .output };
            },
            else => {
                const start = used;
                var quote: u8 = 0;
                if (line[i] == '~' and (i + 1 == line.len or line[i + 1] == '/' or line[i + 1] == ' ')) {
                    try addBytes(arena, &used, getEnv("HOME"));
                    i += 1;
                }
                while (i < line.len) {
                    const c = line[i];
                    if (quote == 0 and (c == ' ' or c == '\t' or c == '\r' or c == '|' or c == '<' or c == '>')) break;
                    if (c == '\\' and quote != '\'') {
                        i += 1;
                        if (i == line.len) return ParseError.Syntax;
                        try addBytes(arena, &used, line[i .. i + 1]);
                        i += 1;
                    } else if ((c == '\'' or c == '"') and (quote == 0 or quote == c)) {
                        quote = if (quote == 0) c else 0;
                        i += 1;
                    } else if (c == '$' and quote != '\'') {
                        try expandVariable(line, &i, arena, &used);
                    } else {
                        try addBytes(arena, &used, line[i .. i + 1]);
                        i += 1;
                    }
                }
                if (quote != 0) return ParseError.Syntax;
                tokens[count] = .{ .kind = .word, .text = arena[start..used] };
            },
        }
        count += 1;
    }
    return tokens[0..count];
}

const Output = struct {
    buffer: []u8,
    len: usize = 0,
    overflow: bool = false,
    fn write(self: *Output, bytes: []const u8) void {
        if (self.overflow) return;
        if (bytes.len > self.buffer.len - self.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len .. self.len + bytes.len], bytes);
        self.len += bytes.len;
    }
    fn print(self: *Output, comptime fmt: []const u8, args: anytype) void {
        if (self.overflow) return;
        const result = std.fmt.bufPrint(self.buffer[self.len..], fmt, args) catch {
            self.overflow = true;
            return;
        };
        self.len += result.len;
    }
};

fn diagnostic(command_name: []const u8, message: []const u8) void {
    console.write(command_name);
    console.write(": ");
    console.write(message);
    console.write("\n");
}

pub fn execute(line: []const u8) Action {
    if (line.len == 0) return .none;
    if (line.len > 4096) {
        diagnostic("shell", "command exceeds 4096 bytes");
        status = 2;
        return .none;
    }
    const history_index = history_total % history_lines.len;
    const history_len = @min(line.len, history_lines[0].len);
    @memcpy(history_lines[history_index][0..history_len], line[0..history_len]);
    history_lengths[history_index] = history_len;
    history_total += 1;
    var start: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    var action: Action = .none;
    while (i <= line.len) : (i += 1) {
        if (i == line.len or (line[i] == ';' and quote == 0)) {
            const result = executePipeline(line[start..i]);
            dispatchAction(result, &action);
            start = i + 1;
            continue;
        }
        const c = line[i];
        if (c == '\\' and quote != '\'') {
            if (i + 1 == line.len) {
                diagnostic("shell", "Syntax");
                status = 2;
                return action;
            }
            i += 1;
            continue;
        }
        if ((c == '\'' or c == '"') and (quote == 0 or quote == c)) quote = if (quote == 0) c else 0;
        if (c == '#' and quote == 0 and (i == start or line[i - 1] == ' ' or line[i - 1] == '\t')) {
            const result = executePipeline(line[start..i]);
            dispatchAction(result, &action);
            return action;
        }
    }
    return action;
}

fn dispatchAction(result: Action, pending: *Action) void {
    if (result == .none) return;
    if (action_handler) |handler| {
        status = handler(result);
    } else {
        pending.* = result;
    }
}

fn executePipeline(line: []const u8) Action {
    var token_buffer: [128]Token = undefined;
    var arena: [8192]u8 = undefined;
    const tokens = lex(line, &token_buffer, &arena) catch |err| {
        diagnostic("shell", @errorName(err));
        status = 2;
        return .none;
    };
    if (tokens.len == 0) return .none;
    // Validate the complete pipeline before running any command.
    var expects_command = true;
    var t: usize = 0;
    while (t < tokens.len) : (t += 1) {
        switch (tokens[t].kind) {
            .word => expects_command = false,
            .pipe => {
                if (expects_command or t + 1 == tokens.len) {
                    diagnostic("shell", "Syntax");
                    status = 2;
                    return .none;
                }
                expects_command = true;
            },
            .input, .output, .append => {
                if (t + 1 >= tokens.len or tokens[t + 1].kind != .word) {
                    diagnostic("shell", "Syntax");
                    status = 2;
                    return .none;
                }
                t += 1;
            },
        }
    }
    if (expects_command) {
        diagnostic("shell", "Syntax");
        status = 2;
        return .none;
    }
    // Mode, storage and power commands act on the kernel itself. Refuse them in
    // pipelines before any command or redirection can alter filesystem state.
    var pipeline = false;
    for (tokens) |token| if (token.kind == .pipe) {
        pipeline = true;
        break;
    };
    if (pipeline) {
        var first_word = true;
        t = 0;
        while (t < tokens.len) : (t += 1) {
            switch (tokens[t].kind) {
                .word => {
                    if (first_word and isActionCommand(tokens[t].text)) {
                        console.write("shell: ");
                        console.write(tokens[t].text);
                        console.write(" cannot be used in a pipeline\n");
                        status = 2;
                        return .none;
                    }
                    first_word = false;
                },
                .pipe => first_word = true,
                .input, .output, .append => t += 1,
            }
        }
    }
    var input: []const u8 = "";
    var use_a = true;
    var begin: usize = 0;
    var action: Action = .none;
    while (begin < tokens.len) {
        var end = begin;
        while (end < tokens.len and tokens[end].kind != .pipe) end += 1;
        var argv: [max_args][]const u8 = undefined;
        var argc: usize = 0;
        var in_path: ?[]const u8 = null;
        var out_path: ?[]const u8 = null;
        var append = false;
        t = begin;
        while (t < end) : (t += 1) {
            switch (tokens[t].kind) {
                .word => {
                    if (argc == argv.len) {
                        diagnostic("shell", "TooManyArguments");
                        status = 2;
                        return .none;
                    }
                    argv[argc] = tokens[t].text;
                    argc += 1;
                },
                .input => {
                    t += 1;
                    in_path = tokens[t].text;
                },
                .output, .append => {
                    append = tokens[t].kind == .append;
                    t += 1;
                    out_path = tokens[t].text;
                },
                .pipe => unreachable,
            }
        }
        if (argc == 0) {
            diagnostic("shell", "Syntax");
            status = 2;
            return .none;
        }
        if (in_path) |p| {
            const id = fs.resolve(current_dir, p) catch |err| {
                diagnostic(p, @errorName(err));
                status = 1;
                return .none;
            };
            input = fs.read(id) catch |err| {
                diagnostic(p, @errorName(err));
                status = 1;
                return .none;
            };
        }
        var output = Output{ .buffer = if (use_a) &stream_a else &stream_b };
        status = 0;
        const command_action = command(argv[0..argc], input, &output) catch |err| result: {
            diagnostic(argv[0], @errorName(err));
            status = 1;
            break :result Action.none;
        };
        if (output.overflow) {
            diagnostic(argv[0], "output exceeds 16384-byte stream capacity");
            status = 1;
            return .none;
        }
        if (out_path) |p| {
            const id = fs.resolve(current_dir, p) catch |err| target: {
                if (err != error.NotFound) {
                    diagnostic(p, @errorName(err));
                    status = 1;
                    return .none;
                }
                break :target fs.createFile(current_dir, p) catch |create_err| {
                    diagnostic(p, @errorName(create_err));
                    status = 1;
                    return .none;
                };
            };
            fs.write(id, output.buffer[0..output.len], append) catch |err| {
                diagnostic(p, @errorName(err));
                status = 1;
                return .none;
            };
            input = "";
        } else {
            input = output.buffer[0..output.len];
            if (end == tokens.len) console.write(input);
        }
        if (command_action != .none) action = command_action;
        use_a = !use_a;
        begin = end + 1;
    }
    return action;
}

fn is(text: []const u8, expected: []const u8) bool {
    return std.mem.eql(u8, text, expected);
}
fn isActionCommand(cmd: []const u8) bool {
    return is(cmd, "startx") or is(cmd, "tty") or is(cmd, "exit") or
        is(cmd, "shutdown") or is(cmd, "poweroff") or is(cmd, "reboot") or is(cmd, "sync");
}
fn require(args: []const []const u8, min: usize, max: usize) !void {
    if (args.len < min or args.len > max) return error.Usage;
}
fn fileData(pathname: []const u8) ![]const u8 {
    return fs.read(try fs.resolve(current_dir, pathname));
}

fn command(args: []const []const u8, input: []const u8, out: *Output) !Action {
    const cmd = args[0];
    if (is(cmd, "help")) {
        out.write("ZigguratOS / Zig shell\n\nFiles   pwd  ls [-la] [path]  cd [path]  cat [file...]\n        mkdir [-p] path...  touch path...  rm [-r] path...\n        rmdir path...  cp source dest  mv source dest\n        stat path  tree [path]\nText    echo [-n] text...  grep [-inv] pattern [file]\n        wc [-lwc] [file]  head [-n N] [file]  tail [-n N] [file]\nShell   env  export NAME=value  history  clear  true  false\nSystem  uname [-a]  whoami  date  uptime  free  df  sync\nDesktop startx  tty  exit\nPower   shutdown  reboot\n\nUse quotes, $HOME $USER $PWD $?, |, >, >>, < and ;.\nExample: echo 'hello Zig' > notes.txt; cat notes.txt | grep Zig\nMode, power and sync commands cannot be used in pipelines.\nFiles: 4096 bytes each; streams: 16384 bytes. Run sync to save.\n");
    } else if (is(cmd, "pwd")) {
        try require(args, 1, 1);
        out.print("{s}\n", .{cwd()});
    } else if (is(cmd, "cd")) {
        try require(args, 1, 2);
        const target = try fs.resolve(current_dir, if (args.len == 1) getEnv("HOME") else args[1]);
        if (fs.stat(target).?.kind != .directory) return error.NotDirectory;
        const old = cwd();
        try setEnv("OLDPWD", old);
        current_dir = target;
    } else if (is(cmd, "echo")) {
        const no_newline = args.len > 1 and is(args[1], "-n");
        const start: usize = if (no_newline) 2 else 1;
        for (args[start..], 0..) |arg, i| {
            if (i > 0) out.write(" ");
            out.write(arg);
        }
        if (!no_newline) out.write("\n");
    } else if (is(cmd, "ls")) {
        var long = false;
        var all = false;
        var first_path: usize = 1;
        while (first_path < args.len and args[first_path].len > 0 and args[first_path][0] == '-') : (first_path += 1) {
            for (args[first_path][1..]) |c| switch (c) {
                'l' => long = true,
                'a' => all = true,
                else => return error.Usage,
            };
        }
        if (first_path == args.len) try list(current_dir, long, all, out) else {
            for (args[first_path..]) |p| {
                if (args.len - first_path > 1) out.print("{s}:\n", .{p});
                try list(try fs.resolve(current_dir, p), long, all, out);
            }
        }
    } else if (is(cmd, "cat")) {
        if (args.len == 1) {
            out.write(input);
        } else {
            for (args[1..]) |p| out.write(if (is(p, "-")) input else try fileData(p));
        }
    } else if (is(cmd, "mkdir")) {
        try require(args, 2, max_args);
        const parents = is(args[1], "-p");
        if (parents and args.len == 2) return error.Usage;
        for (args[if (parents) @as(usize, 2) else 1..]) |p| {
            if (parents) try mkdirParents(p) else _ = try fs.mkdir(current_dir, p);
        }
    } else if (is(cmd, "touch")) {
        try require(args, 2, max_args);
        for (args[1..]) |p| {
            _ = fs.resolve(current_dir, p) catch |err| create: {
                if (err != error.NotFound) return err;
                break :create try fs.createFile(current_dir, p);
            };
        }
    } else if (is(cmd, "rm") or is(cmd, "rmdir")) {
        try require(args, 2, max_args);
        const directories = is(cmd, "rmdir");
        const recursive = !directories and (is(args[1], "-r") or is(args[1], "-rf"));
        if (recursive and args.len == 2) return error.Usage;
        for (args[if (recursive) @as(usize, 2) else 1..]) |p| {
            const target = try fs.resolve(current_dir, p);
            if (isAncestor(target, current_dir)) return error.Busy;
            if (recursive) try removeTree(target) else try fs.remove(current_dir, p, directories);
        }
    } else if (is(cmd, "cp") or is(cmd, "mv")) {
        try require(args, 3, 3);
        if (is(cmd, "cp")) try fs.copy(current_dir, args[1], args[2]) else try fs.move(current_dir, args[1], args[2]);
    } else if (is(cmd, "grep")) {
        try grep(args, input, out);
    } else if (is(cmd, "wc")) {
        try wc(args, input, out);
    } else if (is(cmd, "head") or is(cmd, "tail")) {
        try headTail(args, input, out, is(cmd, "tail"));
    } else if (is(cmd, "stat")) {
        try require(args, 2, 2);
        const entry = fs.stat(try fs.resolve(current_dir, args[1])).?;
        out.print("  File: {s}\n  Type: {s}\n  Size: {d} bytes\n Inode: {d}\n", .{ args[1], @tagName(entry.kind), entry.size, entry.id });
    } else if (is(cmd, "tree")) {
        try require(args, 1, 2);
        const id = if (args.len == 2) try fs.resolve(current_dir, args[1]) else current_dir;
        out.print("{s}\n", .{if (args.len == 2) args[1] else cwd()});
        try printTree(id, 0, out);
    } else if (is(cmd, "env") or (is(cmd, "export") and args.len == 1)) {
        for (&environment) |*entry| if (entry.name_len != 0) out.print("{s}={s}\n", .{ entry.name[0..entry.name_len], entry.value[0..entry.value_len] });
        out.print("PWD={s}\n", .{cwd()});
    } else if (is(cmd, "export")) {
        for (args[1..]) |arg| {
            const eq = std.mem.indexOfScalar(u8, arg, '=') orelse return error.Usage;
            try setEnv(arg[0..eq], arg[eq + 1 ..]);
        }
    } else if (is(cmd, "history")) {
        const count = @min(history_total, history_lines.len);
        for (history_total - count..history_total) |i| {
            const slot = i % history_lines.len;
            out.print("{d: >4}  {s}\n", .{ i + 1, history_lines[slot][0..history_lengths[slot]] });
        }
    } else if (is(cmd, "clear")) {
        console.clear();
    } else if (is(cmd, "uname")) {
        if (args.len == 1) out.write("ZigguratOS\n") else {
            try require(args, 2, 2);
            if (!is(args[1], "-a")) return error.Usage;
            out.write("ZigguratOS ziggurat 0.1.0 x86_64 Zig/Assembly\n");
        }
    } else if (is(cmd, "whoami")) {
        out.print("{s}\n", .{getEnv("USER")});
    } else if (is(cmd, "date")) {
        out.print("{s}\n", .{system.dateString()});
    } else if (is(cmd, "uptime")) {
        const seconds = system.uptimeSeconds();
        out.print("up {d}h {d}m {d}s\n", .{ seconds / 3600, (seconds / 60) % 60, seconds % 60 });
    } else if (is(cmd, "free")) {
        out.print("Physical memory: {d} KiB\nFilesystem data: {d} bytes\nStatic kernel allocation; no userspace heap.\n", .{ system.total_memory_kib, fs.usedBytes() });
    } else if (is(cmd, "df")) {
        out.print("Filesystem  Nodes  Max-nodes  Data-bytes  Max-file\nramfs       {d: >5}  {d: >9}  {d: >10}  {d: >8}\n", .{ fs.usedNodes(), fs.max_nodes, fs.usedBytes(), fs.max_file_size });
    } else if (is(cmd, "true")) {
        status = 0;
    } else if (is(cmd, "false")) {
        status = 1;
    } else if (is(cmd, "startx")) {
        try require(args, 1, 1);
        return .startx;
    } else if (is(cmd, "tty") or is(cmd, "exit")) {
        try require(args, 1, 1);
        return .tty;
    } else if (is(cmd, "shutdown") or is(cmd, "poweroff")) {
        try require(args, 1, 1);
        return .shutdown;
    } else if (is(cmd, "reboot")) {
        try require(args, 1, 1);
        return .reboot;
    } else if (is(cmd, "sync")) {
        try require(args, 1, 1);
        return .save;
    } else {
        diagnostic(cmd, "command not found (try help)");
        status = 127;
    }
    return .none;
}

fn listEntry(entry: fs.Entry, long: bool, out: *Output) void {
    if (long) out.print("{s} guest guest {d: >5} ", .{ if (entry.kind == .directory) "drwxr-xr-x" else "-rw-r--r--", entry.size });
    out.write(entry.name);
    if (entry.kind == .directory) out.write("/");
    out.write(if (long) "\n" else "  ");
}
fn list(id: fs.NodeId, long: bool, all: bool, out: *Output) !void {
    const entry = fs.stat(id) orelse return error.NotFound;
    if (entry.kind == .file) {
        listEntry(entry, long, out);
        if (!long) out.write("\n");
        return;
    }
    var index: usize = 0;
    while (fs.childAt(id, index)) |child| : (index += 1) {
        if (!all and child.name.len > 0 and child.name[0] == '.') continue;
        listEntry(child, long, out);
    }
    if (!long) out.write("\n");
}
fn mkdirParents(pathname: []const u8) !void {
    if (pathname.len == 0) return error.InvalidPath;
    var current = if (pathname[0] == '/') fs.root else current_dir;
    var parts = std.mem.tokenizeScalar(u8, pathname, '/');
    while (parts.next()) |part| {
        current = fs.resolve(current, part) catch |err| create: {
            if (err != error.NotFound) return err;
            break :create try fs.mkdir(current, part);
        };
        if (fs.stat(current).?.kind != .directory) return error.NotDirectory;
    }
}
fn isAncestor(ancestor: fs.NodeId, descendant: fs.NodeId) bool {
    var current = descendant;
    while (true) {
        if (current == ancestor) return true;
        if (current == fs.root) return false;
        current = fs.stat(current).?.parent;
    }
}
fn removeTree(id: fs.NodeId) anyerror!void {
    const entry = fs.stat(id).?;
    while (fs.childAt(id, 0)) |child| try removeTree(child.id);
    try fs.remove(entry.parent, entry.name, entry.kind == .directory);
}
fn printTree(id: fs.NodeId, depth: usize, out: *Output) anyerror!void {
    if (depth >= fs.max_nodes) return error.InvalidPath;
    var index: usize = 0;
    while (fs.childAt(id, index)) |entry| : (index += 1) {
        for (0..depth) |_| out.write("  ");
        out.print("|- {s}{s}\n", .{ entry.name, if (entry.kind == .directory) "/" else "" });
        if (entry.kind == .directory) try printTree(entry.id, depth + 1, out);
    }
}

fn contains(haystack: []const u8, needle: []const u8, insensitive: bool) bool {
    if (!insensitive) return std.mem.indexOf(u8, haystack, needle) != null;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |start| {
        if (std.ascii.eqlIgnoreCase(haystack[start .. start + needle.len], needle)) return true;
    }
    return false;
}

fn grep(args: []const []const u8, input: []const u8, out: *Output) !void {
    var insensitive = false;
    var numbered = false;
    var invert = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 0 and args[i][0] == '-') : (i += 1) {
        for (args[i][1..]) |flag| switch (flag) {
            'i' => insensitive = true,
            'n' => numbered = true,
            'v' => invert = true,
            else => return error.Usage,
        };
    }
    if (i >= args.len or args.len - i > 2) return error.Usage;
    const pattern = args[i];
    const data = if (i + 1 < args.len) try fileData(args[i + 1]) else input;
    var start: usize = 0;
    var number: usize = 1;
    var matched = false;
    while (start < data.len) {
        const end = if (std.mem.indexOfScalarPos(u8, data, start, '\n')) |pos| pos else data.len;
        if (contains(data[start..end], pattern, insensitive) != invert) {
            if (numbered) out.print("{d}:", .{number});
            out.write(data[start..end]);
            out.write("\n");
            matched = true;
        }
        start = end + 1;
        number += 1;
    }
    if (!matched) status = 1;
}

fn wc(args: []const []const u8, input: []const u8, out: *Output) !void {
    var lines = false;
    var words = false;
    var bytes = false;
    var i: usize = 1;
    while (i < args.len and args[i].len > 0 and args[i][0] == '-') : (i += 1) {
        for (args[i][1..]) |flag| switch (flag) {
            'l' => lines = true,
            'w' => words = true,
            'c' => bytes = true,
            else => return error.Usage,
        };
    }
    if (args.len - i > 1) return error.Usage;
    if (!lines and !words and !bytes) {
        lines = true;
        words = true;
        bytes = true;
    }
    const data = if (i < args.len) try fileData(args[i]) else input;
    var line_count: usize = 0;
    var word_count: usize = 0;
    var in_word = false;
    for (data) |c| {
        if (c == '\n') line_count += 1;
        const whitespace = std.ascii.isWhitespace(c);
        if (!whitespace and !in_word) word_count += 1;
        in_word = !whitespace;
    }
    if (lines) out.print("{d}", .{line_count});
    if (words) out.print("{s}{d}", .{ if (lines) " " else "", word_count });
    if (bytes) out.print("{s}{d}", .{ if (lines or words) " " else "", data.len });
    if (i < args.len) out.print(" {s}", .{args[i]});
    out.write("\n");
}

fn headTail(args: []const []const u8, input: []const u8, out: *Output, tail: bool) !void {
    var count: usize = 10;
    var i: usize = 1;
    if (i < args.len and is(args[i], "-n")) {
        if (i + 1 >= args.len) return error.Usage;
        count = std.fmt.parseInt(usize, args[i + 1], 10) catch return error.Usage;
        i += 2;
    }
    if (args.len - i > 1) return error.Usage;
    const data = if (i < args.len) try fileData(args[i]) else input;
    if (count == 0 or data.len == 0) return;
    if (!tail) {
        var seen: usize = 0;
        for (data, 0..) |c, j| if (c == '\n') {
            seen += 1;
            if (seen == count) {
                out.write(data[0 .. j + 1]);
                return;
            }
        };
        out.write(data);
    } else {
        var seen: usize = 0;
        var pos = data.len;
        if (data[pos - 1] == '\n') pos -= 1;
        while (pos > 0) {
            pos -= 1;
            if (data[pos] == '\n') {
                seen += 1;
                if (seen == count) {
                    out.write(data[pos + 1 ..]);
                    return;
                }
            }
        }
        out.write(data);
    }
}

const TestConsole = struct {
    var data: [32768]u8 = undefined;
    var len: usize = 0;
    fn write(bytes: []const u8) void {
        const size = @min(bytes.len, data.len - len);
        @memcpy(data[len .. len + size], bytes[0..size]);
        len += size;
    }
    fn clear() void {
        len = 0;
    }
};
const TestSystem = struct {
    var total_memory_kib: u32 = 131072;
    fn uptimeSeconds() u32 {
        return 42;
    }
    fn dateString() []const u8 {
        return "2026-09-12 12:00:00 UTC";
    }
};

test "quoted commands, pipelines, redirection, variables and exit status" {
    fs.init();
    init();
    TestConsole.clear();
    _ = execute("echo 'hello Zig' > 'my notes'; echo second >> 'my notes'; cat 'my notes' | grep Zig");
    try std.testing.expectEqualStrings("hello Zig\n", TestConsole.data[0..TestConsole.len]);
    try std.testing.expectEqualStrings("hello Zig\nsecond\n", try fileData("my notes"));
    TestConsole.clear();
    _ = execute("false; echo $?; true; echo $?; echo \"$HOME\" '$USER'");
    try std.testing.expectEqualStrings("1\n0\n/home/guest $USER\n", TestConsole.data[0..TestConsole.len]);
    TestConsole.clear();
    _ = execute("mkdir -p a/b; cd a/b; pwd; echo hey > t; cp t ../q; mv ../q ../r; cat < ../r | wc -l");
    try std.testing.expectEqualStrings("/home/guest/a/b\n1\n", TestConsole.data[0..TestConsole.len]);
    TestConsole.clear();
    _ = execute("echo broken | | cat");
    try std.testing.expectEqual(@as(u8, 2), lastStatus());
    try std.testing.expectEqualStrings("shell: Syntax\n", TestConsole.data[0..TestConsole.len]);
}

test "text filters, malformed input, readonly cwd and action requests" {
    fs.init();
    init();
    TestConsole.clear();
    _ = execute("echo 'one\ntwo\nthree' > sample; head -n 1 sample; tail -n 1 sample; grep -n TWO sample; echo $?; grep -in TWO sample");
    try std.testing.expectEqualStrings("one\nthree\n1\n2:two\n", TestConsole.data[0..TestConsole.len]);
    TestConsole.clear();
    _ = execute("echo 'unterminated");
    try std.testing.expectEqual(@as(u8, 2), lastStatus());
    _ = execute("echo dangling\\");
    try std.testing.expectEqual(@as(u8, 2), lastStatus());
    _ = execute("export PWD=bad");
    try std.testing.expectEqual(@as(u8, 1), lastStatus());
    try std.testing.expectEqualStrings("/home/guest", cwd());
    try std.testing.expectEqual(Action.startx, execute("startx"));
    try std.testing.expectEqual(Action.save, execute("sync"));
}

test "oversized streams and writes surface errors without corrupting files" {
    fs.init();
    init();
    const full = try fs.createFile(current_dir, "full");
    try fs.write(full, &([_]u8{'x'} ** fs.max_file_size), false);
    TestConsole.clear();
    _ = execute("cat full full full full full | wc -c");
    try std.testing.expectEqual(@as(u8, 1), lastStatus());
    try std.testing.expectEqualStrings("cat: output exceeds 16384-byte stream capacity\n", TestConsole.data[0..TestConsole.len]);
    TestConsole.clear();
    _ = execute("echo too-much >> full");
    try std.testing.expectEqual(@as(u8, 1), lastStatus());
    try std.testing.expectEqualStrings("full: FileTooLarge\n", TestConsole.data[0..TestConsole.len]);
    try std.testing.expectEqual(@as(usize, fs.max_file_size), (try fs.read(full)).len);
    TestConsole.clear();
    _ = execute("rm -r /home");
    try std.testing.expectEqualStrings("rm: Busy\n", TestConsole.data[0..TestConsole.len]);
    try std.testing.expectEqualStrings("/home/guest", cwd());
}

test "action callbacks preserve command order and expose failures through exit status" {
    const Handler = struct {
        var actions: [8]Action = undefined;
        var count: usize = 0;
        var saved_after_write = false;
        fn handle(action: Action) u8 {
            actions[count] = action;
            count += 1;
            if (action == .save) {
                const data = fileData("f") catch return 8;
                saved_after_write = is(data, "notes\n");
                return 7;
            }
            return 0;
        }
    };
    fs.init();
    init();
    TestConsole.clear();
    Handler.count = 0;
    Handler.saved_after_write = false;
    action_handler = &Handler.handle;
    defer action_handler = null;
    try std.testing.expectEqual(Action.none, execute("echo notes > f; sync; echo $?; tty; echo $?"));
    try std.testing.expectEqualSlices(Action, &.{ .save, .tty }, Handler.actions[0..Handler.count]);
    try std.testing.expect(Handler.saved_after_write);
    try std.testing.expectEqualStrings("7\n0\n", TestConsole.data[0..TestConsole.len]);
    try std.testing.expectEqual(@as(u8, 0), lastStatus());
    try std.testing.expectEqual(Action.none, execute("sync # trailing comment"));
    try std.testing.expectEqual(@as(u8, 7), lastStatus());
    _ = execute("startx extra-argument");
    try std.testing.expectEqual(@as(u8, 1), lastStatus());
    try std.testing.expectEqual(@as(usize, 3), Handler.count);
    TestConsole.clear();
    try std.testing.expectEqual(Action.none, execute("sync | wc"));
    try std.testing.expectEqual(@as(u8, 2), lastStatus());
    try std.testing.expectEqualStrings("shell: sync cannot be used in a pipeline\n", TestConsole.data[0..TestConsole.len]);
    try std.testing.expectEqual(@as(usize, 3), Handler.count);
    _ = execute("touch should-not-exist | > /tmp/no-redirection sync");
    try std.testing.expectEqual(@as(u8, 2), lastStatus());
    try std.testing.expectError(error.NotFound, fs.resolve(current_dir, "should-not-exist"));
    try std.testing.expectError(error.NotFound, fs.resolve(current_dir, "/tmp/no-redirection"));
    _ = execute("sync > /missing/path");
    try std.testing.expectEqual(@as(u8, 1), lastStatus());
    try std.testing.expectEqual(@as(usize, 3), Handler.count);
}
