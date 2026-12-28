//! Machine-local language paths. The application owns one snapshot. Each
//! server session gets a deep copy of just its settings before it starts.
const std = @import("std");
const path = std.fs.path;
const Server = @import("../languages/registry.zig").Server;
const Allocator = std.mem.Allocator;
const Settings = @This();
const tools = @import("../toolchain.zig");
pub const Field = tools.Field;
pub const Paths = tools.Paths;
pub const Values = tools.Values;
pub const get = tools.get;
pub const first = tools.first;

fn set(values: *Values, field: Field, paths: Paths) void {
    inline for (comptime std.meta.tags(Field)) |key| if (key == field) {
        @field(values, @tagName(key)) = paths;
        return;
    };
    unreachable;
}
fn validPath(p: []const u8) bool {
    return p.len > 0 and p.len <= 32767 and path.isAbsolute(p) and std.mem.findAny(u8, p, "\x00\r\n\"") == null and std.unicode.utf8ValidateSlice(p);
}
pub fn copy(a: Allocator, src: *const Values, server: ?Server) !Values {
    var dest: Values = .{};
    for (std.meta.tags(Field)) |field| {
        // Inferred C commands for Zig projects share the selected Zig SDK.
        const zig_sdk = server == .clangd and (field == .zig_lib or field == .zig_executable);
        if (server != null and server.? != field.server() and !zig_sdk) continue;
        const list = get(src, field);
        if (list.len == 0) continue;
        if (list.len > 256 or (!field.multiple() and list.len > 1)) return error.InvalidLanguageSettings;
        const out = try a.alloc([]const u8, list.len);
        for (list, out) |input, *owned| {
            if (!validPath(input)) return error.InvalidLanguagePath;
            try tools.validateExtension(field, input);
            owned.* = try a.dupe(u8, input);
        }
        set(&dest, field, out);
    }
    return dest;
}

values: Values = .{},
arena: std.heap.ArenaAllocator.State = .{},

pub fn deinit(self: *Settings, a: Allocator) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}

const file = @import("../storage/config_file.zig"){
    .name = "languages.json",
    .invalid = error.InvalidLanguageSettings,
    .ignore_unknown_fields = true,
};

pub fn read(a: Allocator, io: std.Io, dir: []const u8) !?Settings {
    const parsed = try file.read(Values, a, io, dir, null) orelse return null;
    defer parsed.deinit();
    return try init(a, &parsed.value);
}

pub fn write(self: *const Settings, a: Allocator, io: std.Io, dir: []const u8) !void {
    try file.write(a, io, dir, self.values);
}

pub fn init(a: Allocator, values: *const Values) !Settings {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const owned = try copy(arena.allocator(), values, null);
    return .{ .values = owned, .arena = arena.state };
}

pub const Change = struct {
    field: Field,
    index: ?usize = null, // null appends, or replaces a singleton
    remove: bool = false,
};
/// Build the replacement independently so a canceled dialog or a failed
/// atomic write leaves both the running server and the original paths intact.
pub fn changed(self: *const Settings, a: Allocator, change: Change, path_value: ?[]const u8) !Settings {
    var next = self.values;
    const field = change.field;
    const existing = get(&next, field);
    const idx = change.index orelse if (field.multiple()) existing.len else 0;
    if (idx > existing.len or (idx == existing.len and change.remove)) return error.InvalidLanguageSettings;
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(a);
    try paths.appendSlice(a, existing);
    if (change.remove) {
        _ = paths.orderedRemove(idx);
    } else {
        const p = path_value orelse return error.InvalidLanguagePath;
        for (existing, 0..) |item, i| if (i != idx and std.ascii.eqlIgnoreCase(item, p)) return error.DuplicateLanguagePath;
        if (idx == existing.len) try paths.append(a, p) else paths.items[idx] = p;
    }
    set(&next, field, paths.items);
    return init(a, &next);
}

test "language paths round trip, reject duplicates and isolate session snapshots" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const start: Settings = .{};
    var one = try start.changed(t.allocator, .{ .field = .python_imports }, "E:/Library/模块 A");
    defer one.deinit(t.allocator);
    try t.expectError(error.DuplicateLanguagePath, one.changed(t.allocator, .{ .field = .python_imports }, "e:/Library/模块 A"));
    try t.expectError(error.InvalidLanguagePath, one.changed(t.allocator, .{ .field = .zig_lib }, "relative/path"));
    var two = try one.changed(t.allocator, .{ .field = .zig_lib }, "E:/tools/zig/lib");
    defer two.deinit(t.allocator);
    try two.write(t.allocator, t.io, dir);
    var read_back = (try read(t.allocator, t.io, dir)).?;
    defer read_back.deinit(t.allocator);
    var snapshot = std.heap.ArenaAllocator.init(t.allocator);
    defer snapshot.deinit();
    const python = try copy(snapshot.allocator(), &read_back.values, .pyright);
    const clang = try copy(snapshot.allocator(), &read_back.values, .clangd);
    try t.expectEqualStrings("E:/tools/zig/lib", clang.zig_lib[0]);
    try t.expectEqual(0, clang.python_imports.len);
    var removed = try read_back.changed(t.allocator, .{ .field = .python_imports, .index = 0, .remove = true }, null);
    defer removed.deinit(t.allocator);
    try t.expectEqual(0, removed.values.python_imports.len);
    try t.expectEqual(0, python.zig_lib.len);
    try t.expectEqualStrings("E:/Library/模块 A", python.python_imports[0]);
    try t.expectEqualStrings("E:/tools/zig/lib", removed.values.zig_lib[0]);
}
