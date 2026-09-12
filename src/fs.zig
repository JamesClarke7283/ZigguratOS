//! A bounded, hierarchical RAM filesystem with a validated portable snapshot format.
const std = @import("std");

pub const max_nodes = 128;
pub const max_file_size = 4096;
pub const max_name = 63;
pub const max_path = 512;
pub const max_snapshot_size = 16 + max_nodes * (8 + max_name + max_file_size);
pub const NodeId = u16;
pub const root: NodeId = 0;
pub const Kind = enum(u8) { directory, file };
pub const Error = error{ NotFound, NotDirectory, IsDirectory, Exists, NotEmpty, NoSpace, FileTooLarge, NameTooLong, InvalidPath, InvalidSnapshot, BufferTooSmall, Busy };
pub const Entry = struct { id: NodeId, parent: NodeId, name: []const u8, kind: Kind, size: usize };
const Node = struct {
    used: bool = false,
    kind: Kind = .file,
    parent: NodeId = 0,
    name_len: u8 = 0,
    size: u16 = 0,
    name: [max_name]u8 = [_]u8{0} ** max_name,
    data: [max_file_size]u8 = [_]u8{0} ** max_file_size,
};
var nodes: [max_nodes]Node = [_]Node{.{}} ** max_nodes;

pub fn init() void {
    for (&nodes) |*n| n.* = .{};
    nodes[0] = .{ .used = true, .kind = .directory };
    _ = mkdir(root, "/home") catch unreachable;
    _ = mkdir(root, "/home/guest") catch unreachable;
    _ = mkdir(root, "/etc") catch unreachable;
    _ = mkdir(root, "/tmp") catch unreachable;
    _ = mkdir(root, "/docs") catch unreachable;
    seed("/home/guest/welcome.txt", "Welcome to ZigguratOS.\nA small operating system written in Zig and Assembly.\nType help to explore, or startx to open the desktop.\n\nTry: echo 'Hello Zig' > notes.txt\n     cat notes.txt | grep Zig\n     mkdir projects; cd projects\n\nType sync to save files to the QEMU data disk.\n");
    seed("/etc/hostname", "ziggurat\n");
    seed("/etc/os-release", "NAME=ZigguratOS\nVERSION=0.1\nID=ziggurat\n");
    seed("/docs/guide.txt", "ZigguratOS command guide\n\nFiles: pwd ls cd cat mkdir touch rm rmdir cp mv stat tree\nText: echo grep wc head tail\nSystem: uname whoami date uptime free df env export clear\nDesktop: startx (return with tty command or desktop control)\nPower: shutdown reboot; storage: sync\n\nThe shell understands single/double quotes, $HOME, $USER,\n$PWD, $?, pipelines, >, >>, < and semicolon command lists.\nFiles are limited to 4096 bytes; the filesystem has 128 nodes.\nThis is a kernel shell, not a complete POSIX implementation.\n");
}

fn seed(p: []const u8, data: []const u8) void {
    const id = createFile(root, p) catch unreachable;
    write(id, data, false) catch unreachable;
}

pub fn stat(id: NodeId) ?Entry {
    if (id >= max_nodes or !nodes[id].used) return null;
    const n = &nodes[id];
    return .{ .id = id, .parent = n.parent, .name = n.name[0..n.name_len], .kind = n.kind, .size = n.size };
}

pub fn childAt(parent: NodeId, index: usize) ?Entry {
    var seen: usize = 0;
    for (&nodes, 0..) |*n, i| {
        if (i == 0 or !n.used or n.parent != parent) continue;
        if (seen == index) return stat(@intCast(i));
        seen += 1;
    }
    return null;
}

fn child(parent: NodeId, name: []const u8) ?NodeId {
    for (&nodes, 0..) |*n, i| {
        if (i > 0 and n.used and n.parent == parent and std.mem.eql(u8, n.name[0..n.name_len], name)) return @intCast(i);
    }
    return null;
}

pub fn resolve(base: NodeId, pathname: []const u8) Error!NodeId {
    if (pathname.len == 0) return Error.InvalidPath;
    var current: NodeId = if (pathname[0] == '/') root else base;
    if (stat(current) == null) return Error.NotFound;
    var parts = std.mem.tokenizeScalar(u8, pathname, '/');
    while (parts.next()) |part| {
        if (nodes[current].kind != .directory) return Error.NotDirectory;
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            current = nodes[current].parent;
        } else {
            current = child(current, part) orelse return Error.NotFound;
        }
    }
    if (pathname[pathname.len - 1] == '/' and nodes[current].kind != .directory) return Error.NotDirectory;
    return current;
}

pub fn path(id: NodeId, out: []u8) Error![]const u8 {
    if (stat(id) == null) return Error.NotFound;
    var chain: [max_nodes]NodeId = undefined;
    var count: usize = 0;
    var current = id;
    while (current != root) {
        if (count == chain.len) return Error.InvalidPath;
        chain[count] = current;
        count += 1;
        current = nodes[current].parent;
    }
    var used: usize = 0;
    if (count == 0) {
        if (out.len == 0) return Error.BufferTooSmall;
        out[0] = '/';
        return out[0..1];
    }
    while (count > 0) {
        count -= 1;
        const n = &nodes[chain[count]];
        if (used + 1 + n.name_len > out.len) return Error.BufferTooSmall;
        out[used] = '/';
        used += 1;
        @memcpy(out[used .. used + n.name_len], n.name[0..n.name_len]);
        used += n.name_len;
    }
    return out[0..used];
}

const ParentName = struct { parent: NodeId, name: []const u8 };
fn parentName(base: NodeId, pathname: []const u8) Error!ParentName {
    if (pathname.len == 0 or pathname.len >= max_path) return Error.InvalidPath;
    var end = pathname.len;
    while (end > 1 and pathname[end - 1] == '/') end -= 1;
    const p = pathname[0..end];
    const slash = std.mem.lastIndexOfScalar(u8, p, '/');
    const name = if (slash) |i| p[i + 1 ..] else p;
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return Error.InvalidPath;
    if (name.len > max_name) return Error.NameTooLong;
    for (name) |c| if (c < 32 or c == 127) return Error.InvalidPath;
    const parent = if (slash) |i| try resolve(base, if (i == 0) "/" else p[0..i]) else base;
    const entry = stat(parent) orelse return Error.NotFound;
    if (entry.kind != .directory) return Error.NotDirectory;
    return .{ .parent = parent, .name = name };
}

fn create(base: NodeId, pathname: []const u8, kind: Kind) Error!NodeId {
    const pn = try parentName(base, pathname);
    if (child(pn.parent, pn.name) != null) return Error.Exists;
    var parent_path: [max_path]u8 = undefined;
    const p = try path(pn.parent, &parent_path);
    if (p.len + pn.name.len + 1 >= max_path) return Error.NameTooLong;
    for (&nodes, 0..) |*n, i| {
        if (n.used) continue;
        n.* = .{ .used = true, .kind = kind, .parent = pn.parent, .name_len = @intCast(pn.name.len) };
        @memcpy(n.name[0..pn.name.len], pn.name);
        return @intCast(i);
    }
    return Error.NoSpace;
}

pub fn createFile(base: NodeId, pathname: []const u8) Error!NodeId {
    if (pathname.len > 0 and pathname[pathname.len - 1] == '/') return Error.IsDirectory;
    return create(base, pathname, .file);
}
pub fn mkdir(base: NodeId, pathname: []const u8) Error!NodeId {
    return create(base, pathname, .directory);
}
pub fn read(id: NodeId) Error![]const u8 {
    const entry = stat(id) orelse return Error.NotFound;
    if (entry.kind == .directory) return Error.IsDirectory;
    return nodes[id].data[0..nodes[id].size];
}
pub fn write(id: NodeId, data: []const u8, append: bool) Error!void {
    const entry = stat(id) orelse return Error.NotFound;
    if (entry.kind == .directory) return Error.IsDirectory;
    const offset = if (append) entry.size else 0;
    if (data.len > max_file_size - offset) return Error.FileTooLarge;
    // Copy forwards to support writing a slice of this same file.
    std.mem.copyForwards(u8, nodes[id].data[offset .. offset + data.len], data);
    nodes[id].size = @intCast(offset + data.len);
}
pub fn remove(base: NodeId, pathname: []const u8, directory: bool) Error!void {
    const id = try resolve(base, pathname);
    if (id == root) return Error.Busy;
    if (nodes[id].kind == .directory) {
        if (!directory) return Error.IsDirectory;
        if (childAt(id, 0) != null) return Error.NotEmpty;
    } else if (directory) return Error.NotDirectory;
    nodes[id].used = false;
}

fn destination(base: NodeId, source: NodeId, pathname: []const u8) Error!ParentName {
    if (resolve(base, pathname)) |target| {
        if (nodes[target].kind == .directory) return .{ .parent = target, .name = nodes[source].name[0..nodes[source].name_len] };
    } else |err| {
        if (err != Error.NotFound) return err;
        if (pathname.len > 0 and pathname[pathname.len - 1] == '/') return Error.NotDirectory;
    }
    return parentName(base, pathname);
}

pub fn copy(base: NodeId, source_path: []const u8, destination_path: []const u8) Error!void {
    const source = try resolve(base, source_path);
    const data = try read(source);
    const target = try destination(base, source, destination_path);
    const dest = child(target.parent, target.name) orelse try createFile(target.parent, target.name);
    if (dest == source) return Error.InvalidPath;
    try write(dest, data, false);
}

pub fn move(base: NodeId, source_path: []const u8, destination_path: []const u8) Error!void {
    const source = try resolve(base, source_path);
    if (source == root) return Error.Busy;
    const target = try destination(base, source, destination_path);
    var ancestor = target.parent;
    while (true) {
        if (ancestor == source) return Error.InvalidPath;
        if (ancestor == root) break;
        ancestor = nodes[ancestor].parent;
    }
    // A directory move must preserve the path bound for every descendant.
    var target_path: [max_path]u8 = undefined;
    const parent_path = try path(target.parent, &target_path);
    const new_length = (if (target.parent == root) @as(usize, 0) else parent_path.len) + 1 + target.name.len;
    if (new_length >= max_path) return Error.NameTooLong;
    for (&nodes, 0..) |*node, i| {
        if (!node.used or i == source) continue;
        var current: NodeId = @intCast(i);
        var suffix_len: usize = 0;
        while (current != root and current != source) {
            suffix_len += @as(usize, nodes[current].name_len) + 1;
            current = nodes[current].parent;
        }
        if (current == source and new_length + suffix_len >= max_path) return Error.NameTooLong;
    }
    if (child(target.parent, target.name)) |existing| {
        if (existing == source) return;
        if (nodes[existing].kind == .directory) return Error.Exists;
        if (nodes[source].kind == .directory) return Error.NotDirectory;
        nodes[existing].used = false;
    }
    var name_copy: [max_name]u8 = undefined;
    @memcpy(name_copy[0..target.name.len], target.name);
    nodes[source].parent = target.parent;
    nodes[source].name_len = @intCast(target.name.len);
    @memcpy(nodes[source].name[0..target.name.len], name_copy[0..target.name.len]);
}

pub fn usedNodes() usize {
    var count: usize = 0;
    for (&nodes) |*n| if (n.used) {
        count += 1;
    };
    return count;
}
pub fn usedBytes() usize {
    var count: usize = 0;
    for (&nodes) |*n| if (n.used and n.kind == .file) {
        count += n.size;
    };
    return count;
}

const snapshot_magic = "ZIGFS001";
fn put16(out: []u8, value: u16) void {
    out[0] = @truncate(value);
    out[1] = @truncate(value >> 8);
}
fn get16(data: []const u8) u16 {
    return @as(u16, data[0]) | (@as(u16, data[1]) << 8);
}

pub fn exportSnapshot(out: []u8) Error!usize {
    var required: usize = 10;
    for (&nodes) |*n| if (n.used) {
        required += 8 + @as(usize, n.name_len) + n.size;
    };
    if (out.len < required) return Error.BufferTooSmall;
    @memcpy(out[0..8], snapshot_magic);
    put16(out[8..10], @intCast(usedNodes()));
    var pos: usize = 10;
    for (&nodes, 0..) |*n, i| {
        if (!n.used) continue;
        put16(out[pos..], @intCast(i));
        put16(out[pos + 2 ..], n.parent);
        out[pos + 4] = @intFromEnum(n.kind);
        out[pos + 5] = n.name_len;
        put16(out[pos + 6 ..], n.size);
        pos += 8;
        @memcpy(out[pos .. pos + n.name_len], n.name[0..n.name_len]);
        pos += n.name_len;
        @memcpy(out[pos .. pos + n.size], n.data[0..n.size]);
        pos += n.size;
    }
    return pos;
}

pub fn importSnapshot(data: []const u8) Error!void {
    // Validate all records and topology before touching the live filesystem.
    if (data.len < 10 or !std.mem.eql(u8, data[0..8], snapshot_magic)) return Error.InvalidSnapshot;
    const count = get16(data[8..10]);
    if (count == 0 or count > max_nodes) return Error.InvalidSnapshot;
    var offsets: [max_nodes]?usize = [_]?usize{null} ** max_nodes;
    var parents: [max_nodes]NodeId = [_]NodeId{0} ** max_nodes;
    var kinds: [max_nodes]u8 = [_]u8{0} ** max_nodes;
    var pos: usize = 10;
    for (0..count) |_| {
        if (pos + 8 > data.len) return Error.InvalidSnapshot;
        const id = get16(data[pos..]);
        const parent = get16(data[pos + 2 ..]);
        const kind = data[pos + 4];
        const name_len = data[pos + 5];
        const size = get16(data[pos + 6 ..]);
        if (id >= max_nodes or parent >= max_nodes or kind > 1 or name_len > max_name or size > max_file_size or offsets[id] != null) return Error.InvalidSnapshot;
        if (pos + 8 + name_len + size > data.len or (kind == 0 and size != 0)) return Error.InvalidSnapshot;
        const name = data[pos + 8 .. pos + 8 + name_len];
        if (id == 0) {
            if (parent != 0 or kind != 0 or name_len != 0) return Error.InvalidSnapshot;
        } else {
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return Error.InvalidSnapshot;
            for (name) |c| if (c < 32 or c == 127 or c == '/') return Error.InvalidSnapshot;
        }
        offsets[id] = pos;
        parents[id] = parent;
        kinds[id] = kind;
        pos += 8 + @as(usize, name_len) + size;
    }
    if (pos != data.len or offsets[0] == null) return Error.InvalidSnapshot;
    for (&offsets, 0..) |offset, i| {
        const off = offset orelse continue;
        if (offsets[parents[i]] == null or kinds[parents[i]] != 0) return Error.InvalidSnapshot;
        var ancestor: usize = i;
        var depth: usize = 0;
        var path_len: usize = 0;
        while (ancestor != 0) {
            depth += 1;
            if (depth >= max_nodes) return Error.InvalidSnapshot;
            const ancestor_off = offsets[ancestor] orelse return Error.InvalidSnapshot;
            path_len += @as(usize, data[ancestor_off + 5]) + 1;
            if (path_len >= max_path) return Error.InvalidSnapshot;
            ancestor = parents[ancestor];
        }
        for (offsets[0..i], 0..) |other_offset, j| {
            const other = other_offset orelse continue;
            if (parents[i] == parents[j] and std.mem.eql(u8, data[off + 8 .. off + 8 + data[off + 5]], data[other + 8 .. other + 8 + data[other + 5]])) return Error.InvalidSnapshot;
        }
    }
    for (&nodes) |*n| n.used = false;
    for (&offsets, 0..) |offset, i| {
        const off = offset orelse continue;
        const n = &nodes[i];
        n.used = true;
        n.parent = parents[i];
        n.kind = @enumFromInt(kinds[i]);
        n.name_len = data[off + 5];
        n.size = get16(data[off + 6 ..]);
        @memcpy(n.name[0..n.name_len], data[off + 8 .. off + 8 + n.name_len]);
        @memcpy(n.data[0..n.size], data[off + 8 + n.name_len .. off + 8 + n.name_len + n.size]);
    }
}

test "paths, directories, bounded writes, rename and snapshot round trip" {
    init();
    const guest = try resolve(root, "/home/guest");
    try std.testing.expectEqual(guest, try resolve(root, "/home/./guest/../guest/"));
    const id = try createFile(guest, "notes");
    try write(id, "hello", false);
    try write(id, " world\n", true);
    try std.testing.expectEqualStrings("hello world\n", try read(id));
    try std.testing.expectError(Error.NotDirectory, resolve(guest, "notes/"));
    try std.testing.expectError(Error.FileTooLarge, write(id, &([_]u8{'x'} ** max_file_size), true));
    try copy(guest, "notes", "/tmp");
    try move(guest, "notes", "renamed");
    try std.testing.expectError(Error.NotFound, resolve(guest, "notes"));
    try std.testing.expectError(Error.NotEmpty, remove(root, "/home", true));
    try std.testing.expectError(Error.InvalidPath, move(root, "/home", "/home/guest/new"));
    var snapshot: [max_snapshot_size]u8 = undefined;
    const len = try exportSnapshot(&snapshot);
    init();
    try importSnapshot(snapshot[0..len]);
    try std.testing.expectEqualStrings("hello world\n", try read(try resolve(guest, "renamed")));
    snapshot[10] = 255;
    try std.testing.expectError(Error.InvalidSnapshot, importSnapshot(snapshot[0..len]));
    try std.testing.expectEqualStrings("hello world\n", try read(try resolve(guest, "renamed")));
}

test "capacity exhaustion and corrupt topology preserve the live filesystem" {
    init();
    var name_buffer: [32]u8 = undefined;
    while (usedNodes() < max_nodes) {
        const name = try std.fmt.bufPrint(&name_buffer, "file-{d}", .{usedNodes()});
        _ = try createFile(root, name);
    }
    try std.testing.expectError(Error.NoSpace, createFile(root, "overflow"));
    try std.testing.expectEqual(@as(usize, max_nodes), usedNodes());
    var snapshot: [max_snapshot_size]u8 = undefined;
    const length = try exportSnapshot(&snapshot);
    // The second record is /home; giving it itself as parent creates a cycle.
    const second_record: usize = 18;
    put16(snapshot[second_record + 2 ..], get16(snapshot[second_record..]));
    try std.testing.expectError(Error.InvalidSnapshot, importSnapshot(snapshot[0..length]));
    try std.testing.expectEqual(@as(usize, max_nodes), usedNodes());
    _ = try resolve(root, "/home/guest/welcome.txt");
}
