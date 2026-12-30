//! Versioned file-tree snapshot. Store only individual path components.
//! Reconstruct parents and absolute paths under the current root, never
//! trust absolute names, navigation offsets or counts read from disk.
const std = @import("std");
const Atomic = @import("../storage/atomic.zig");
const Index = @import("../editor/file_index.zig");
const Folders = @import("../editor/folders.zig");
const Allocator = std.mem.Allocator;
const Memory = @import("zide_ui").Memory;
const Dir = std.Io.Dir;
const magic = "ZIDEIDX4";
const header_size = magic.len + 4 + 8;
const max_size = 128 * 1024 * 1024;
const max_count = 2000000;

pub fn fingerprint(index: *const Index) u64 {
    var hash = std.hash.Wyhash.init(0);
    for (index.entries()) |*e| {
        hash.update(&.{ @intFromBool(e.folder), @intCast(e.depth) });
        hash.update(e.name());
    }
    return hash.final();
}

pub fn save(a: Allocator, io: std.Io, file: []const u8, index: *const Index) !void {
    if (index.entries().len > max_count or index.truncated or index.more) return;
    var size: usize = header_size;
    for (index.entries()) |*e| size += 4 + e.name().len;
    if (size > max_size) return;
    const scratch = Memory.select(a, .scratch);
    const bytes = try scratch.alloc(u8, size);
    defer scratch.free(bytes);
    @memcpy(bytes[0..magic.len], magic);
    std.mem.writeInt(u32, bytes[8..12], @intCast(index.entries().len), .little);
    var pos: usize = header_size;
    for (index.entries()) |*e| {
        const name = e.name();
        if (name.len > std.math.maxInt(u16)) return error.NameTooLong;
        bytes[pos] = @intCast(e.depth);
        bytes[pos + 1] = @intFromBool(e.folder);
        std.mem.writeInt(u16, bytes[pos + 2 ..][0..2], @intCast(name.len), .little);
        @memcpy(bytes[pos + 4 ..][0..name.len], name);
        pos += 4 + name.len;
    }
    std.mem.writeInt(u64, bytes[12..20], std.hash.Wyhash.hash(0, bytes[header_size..]), .little);
    try Atomic.replace(io, file, bytes, .{ .create_parent = true, .sync = false });
}

pub fn load(a: Allocator, io: std.Io, file: []const u8, folders: *const Folders) !Index {
    const scratch = Memory.select(a, .scratch);
    const bytes = try Dir.cwd().readFileAlloc(io, file, scratch, .limited(max_size));
    defer scratch.free(bytes);
    return decode(a, bytes, folders);
}

fn decode(a: Allocator, bytes: []const u8, folders: *const Folders) !Index {
    if (folders.paths.len != 1 or bytes.len < header_size or !std.mem.eql(u8, bytes[0..8], magic)) return error.BadIndex;
    const count = std.mem.readInt(u32, bytes[8..12], .little);
    const checksum = std.mem.readInt(u64, bytes[12..20], .little);
    if (count > max_count or count > (bytes.len - header_size) / 5 or std.hash.Wyhash.hash(0, bytes[header_size..]) != checksum) return error.BadIndex;
    var result = Index{ .pool = .{} };
    errdefer result.deinit(a);
    try result.list.ensureTotalCapacityPrecise(a, count);
    try result.by_path.ensureTotalCapacityContext(a, count, result.context);
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    var stack: [97]usize = undefined;
    var level: usize = 0;
    var pos: usize = header_size;
    for (0..count) |id| {
        if (pos + 4 > bytes.len) return error.BadIndex;
        const depth = bytes[pos];
        const kind = bytes[pos + 1];
        const len = std.mem.readInt(u16, bytes[pos + 2 ..][0..2], .little);
        pos += 4;
        if (kind > 1 or pos + len > bytes.len or depth > level or depth >= stack.len) return error.BadIndex;
        const name = bytes[pos..][0..len];
        pos += len;
        if (!@import("../remote/path.zig").component(name, true) or name[0] == '.') return error.BadIndex;
        while (level > depth) {
            level -= 1;
            result.list.items[stack[level]].subtree_end = id;
        }
        const parent = if (depth == 0) null else stack[depth - 1];
        const base = if (parent) |i| result.list.items[i].path else folders.paths[0];
        if (base.len + len > 32766) return error.BadIndex;
        const full = try std.fs.path.join(pool.allocator(), &.{ base, name });
        const slot = try result.by_path.getOrPutContext(a, full, result.context);
        if (slot.found_existing) return error.BadIndex;
        slot.value_ptr.* = id;
        result.list.appendAssumeCapacity(.{ .path = full, .parent = parent, .root_id = 0, .depth = depth, .folder = kind == 1, .expanded = depth == 0 and kind == 1 and std.mem.eql(u8, name, "src"), .subtree_end = id + 1 });
        if (kind == 1) {
            stack[level] = id;
            level += 1;
        }
    }
    if (pos != bytes.len) return error.BadIndex;
    while (level > 0) {
        level -= 1;
        result.list.items[stack[level]].subtree_end = count;
    }
    result.pool = pool.state;
    pool = .init(a);
    try result.finishLarge(a, folders);
    return result;
}

test "file snapshot validates checksum, parents and component boundaries" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "src/工具");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/工具/你好.cpp", .data = "int x;" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    var folders = try Folders.open(t.allocator, t.io, &.{root});
    defer folders.deinit(t.allocator);
    var tree = Index{};
    defer tree.deinit(t.allocator);
    try tree.rebuild(t.allocator, t.io, &folders);
    const file = try std.fs.path.join(t.allocator, &.{ root, ".zide", "files.bin" });
    defer t.allocator.free(file);
    try save(t.allocator, t.io, file, &tree);
    var restored = try load(t.allocator, t.io, file, &folders);
    defer restored.deinit(t.allocator);
    try t.expectEqual(fingerprint(&tree), fingerprint(&restored));
    try t.expectEqual(3, restored.entries()[0].subtree_end);
    try t.expectEqual(1, restored.entries()[2].parent.?);
    const raw = try Dir.cwd().readFileAlloc(t.io, file, t.allocator, .limited(1024));
    defer t.allocator.free(raw);
    raw[header_size] = 3;
    try t.expectError(error.BadIndex, decode(t.allocator, raw, &folders));
    std.mem.writeInt(u64, raw[12..20], std.hash.Wyhash.hash(0, raw[header_size..]), .little);
    try t.expectError(error.BadIndex, decode(t.allocator, raw, &folders));
}
