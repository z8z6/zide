//! Named JSON preferences. The caller validates the decoded model and owns
//! the parsed result. Only an absent primary file permits a legacy fallback.
const std = @import("std");
const atomic = @import("atomic.zig");
const Config = @This();
const Allocator = std.mem.Allocator;
const Str = []const u8;

name: Str,
invalid: anyerror,
max_bytes: usize = 1024 * 1024,
ignore_unknown_fields: bool = false,
emit_nulls: bool = true,

pub fn readBytes(a: Allocator, io: std.Io, file: Str, legacy: ?Str, limit: usize) ![]u8 {
    const dir = std.Io.Dir.cwd();
    return dir.readFileAlloc(io, file, a, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => dir.readFileAlloc(io, legacy orelse return err, a, .limited(limit)),
        else => return err,
    };
}

pub fn read(comptime self: Config, comptime T: type, a: Allocator, io: std.Io, dir: Str, legacy: ?Str) !?std.json.Parsed(T) {
    const file = try std.fs.path.join(a, &.{ dir, self.name });
    defer a.free(file);
    const data = readBytes(a, io, file, legacy, self.max_bytes) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.StreamTooLong => return self.invalid,
        else => return err,
    };
    defer a.free(data);
    // The parsed value must never borrow from the file buffer.
    return std.json.parseFromSlice(T, a, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = self.ignore_unknown_fields,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return self.invalid,
    };
}

pub fn write(comptime self: Config, a: Allocator, io: std.Io, dir: Str, value: anytype) !void {
    const file = try std.fs.path.join(a, &.{ dir, self.name });
    defer a.free(file);
    const bytes = try std.json.Stringify.valueAlloc(a, value, .{
        .whitespace = .indent_2,
        .emit_null_optional_fields = self.emit_nulls,
    });
    defer a.free(bytes);
    if (bytes.len > self.max_bytes) return self.invalid;
    try atomic.replace(io, file, bytes, .{ .create_parent = true });
}

test "invalid or oversized primary settings never fall back or replace a valid file" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(root);
    const old = try std.fs.path.join(a, &.{ root, "old.json" });
    defer a.free(old);
    const config = Config{ .name = "new.json", .invalid = error.BadConfig, .max_bytes = 32 };
    const Model = struct { name: Str };
    try t.expect((try config.read(Model, a, t.io, root, null)) == null);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old.json", .data = "{\"name\":\"old\"}" });
    const fallback = (try config.read(Model, a, t.io, root, old)).?;
    defer fallback.deinit();
    try t.expectEqualStrings("old", fallback.value.name);
    const oversized: [33]u8 = @splat('x');
    for ([_]Str{ "", "{\"name\":\"a\",\"extra\":1}", &oversized }) |bad| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = config.name, .data = bad });
        try t.expectError(error.BadConfig, config.read(Model, a, t.io, root, old));
    }
    try config.write(a, t.io, root, Model{ .name = "new" });
    try t.expectError(error.BadConfig, config.write(a, t.io, root, Model{ .name = &oversized }));
    const parsed = (try config.read(Model, a, t.io, root, old)).?;
    defer parsed.deinit();
    try t.expectEqualStrings("new", parsed.value.name);
}
