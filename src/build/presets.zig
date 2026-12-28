//! Read CMake presets as data. The real configure/build/test commands use
//! --preset so CMake retains ownership of toolchains, environment and flags.
const std = @import("std");
const m = @import("model.zig");
const A = m.Allocator;
const Str = m.Str;
const Io = std.Io;
const path = std.fs.path;
const Value = std.json.Value;

const Preset = struct {
    name: Str,
    hidden: bool = false,
    inherits: Value = .null,
    binaryDir: ?Str = null,
    generator: ?Str = null,
    configurePreset: ?Str = null,
    configuration: ?Str = null,
    cacheVariables: Value = .null,
    condition: Value = .null,
};
const File = struct {
    include: m.Strings = &.{},
    configurePresets: []const Preset = &.{},
    buildPresets: []const Preset = &.{},
    testPresets: []const Preset = &.{},
};
const Series = enum { configure, build, tests };
const Book = struct {
    all: [3]std.ArrayList(Preset) = @splat(.empty),
    visited: std.StringHashMapUnmanaged(void) = .empty,
    root: Str,

    fn items(self: *const Book, k: Series) []const Preset {
        return self.all[@backingInt(k)].items;
    }
    fn append(self: *Book, a: A, io: Io, file: Str, depth: u32) !void {
        if (depth > 24 or self.visited.count() >= 256) return error.TooManyPresetFiles;
        if ((try self.visited.getOrPut(a, try m.normalized(a, file))).found_existing) return;
        const bytes = try Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4 << 20));
        const obj = try m.decode(File, a, bytes);
        try self.all[0].appendSlice(a, obj.configurePresets);
        try self.all[1].appendSlice(a, obj.buildPresets);
        try self.all[2].appendSlice(a, obj.testPresets);
        for (obj.include) |inc| {
            const p = try expand(a, self.root, path.dirname(file).?, "", "", inc);
            if (std.mem.findScalar(u8, p, '$') != null) continue;
            try self.append(a, io, try path.resolveAlloc(a, &.{ path.dirname(file).?, p }), depth + 1);
        }
    }
    fn find(self: *const Book, k: Series, name: Str) ?Preset {
        for (self.items(k)) |p| if (m.eq(name, p.name)) return p;
        return null;
    }
    fn lookup(self: *const Book, k: Series, p: Preset, comptime field: []const u8, depth: u8) ?Str {
        if (depth > 24) return null;
        if (comptime std.mem.startsWith(u8, field, "cache.")) {
            if (p.cacheVariables == .object) if (p.cacheVariables.object.get(field[6..])) |v| {
                if (v == .string) return v.string;
                if (v == .object) if (v.object.get("value")) |s| {
                    if (s == .string) return s.string;
                };
                return "";
            };
        } else if (@field(p, field)) |s| return s;
        switch (p.inherits) {
            .string => |s| if (self.find(k, s)) |parent| return self.lookup(k, parent, field, depth + 1),
            .array => |list| for (list.items) |v| {
                if (v == .string) if (self.find(k, v.string)) |parent| {
                    if (self.lookup(k, parent, field, depth + 1)) |s| return s;
                };
            },
            else => {},
        }
        return null;
    }
    fn possible(self: *const Book, k: Series, p: Preset, depth: u8) bool {
        if (p.hidden and depth == 0 or depth > 24) return false;
        const cond = p.condition;
        if (cond == .bool) return cond.bool;
        if (cond == .object) {
            const op = cond.object.get("type") orelse return true;
            const lhs = cond.object.get("lhs") orelse return true;
            const rhs = cond.object.get("rhs") orelse return true;
            if (op == .string and lhs == .string and rhs == .string and m.eq(lhs.string, "$" ++ "{hostSystemName}")) {
                if (m.eq(op.string, "equals")) return m.eq(rhs.string, "Windows");
                if (m.eq(op.string, "notEquals")) return !m.eq(rhs.string, "Windows");
            }
        } else if (p.inherits == .string) {
            if (self.find(k, p.inherits.string)) |parent| return self.possible(k, parent, depth + 1);
        }
        return true;
    }
};
fn expand(a: A, root: Str, dir: Str, name: Str, generator: Str, value: Str) !Str {
    var out = value;
    inline for (.{
        .{ "sourceDir", root },                    .{ "sourceParentDir", path.dirname(root) orelse root },
        .{ "sourceDirName", path.basename(root) }, .{ "presetName", name },
        .{ "generator", generator },               .{ "hostSystemName", "Windows" },
        .{ "fileDir", dir },
    }) |pair| out = try std.mem.replaceOwned(u8, a, out, "$" ++ "{" ++ pair[0] ++ "}", pair[1]);
    return out;
}

pub fn read(a: A, io: Io, root: Str, title: Str) ![]m.Context {
    var book: Book = .{ .root = root };
    for ([_]Str{ "CMakePresets.json", "CMakeUserPresets.json" }) |name| {
        const file = try path.join(a, &.{ root, name });
        if (m.isFile(io, file)) try book.append(a, io, file, 0);
    }
    var entries: std.ArrayList(m.Context) = .empty;
    for (book.items(.configure)) |p| {
        if (!book.possible(.configure, p, 0)) continue;
        const gen = book.lookup(.configure, p, "generator", 0) orelse "";
        const raw = book.lookup(.configure, p, "binaryDir", 0) orelse "";
        const dir = try expand(a, root, root, p.name, gen, raw);
        const unresolved = std.mem.findScalar(u8, dir, '$') != null;
        const ctx: m.Context = .{
            .kind = .cmake,
            .title = title,
            .root = root,
            .preset = p.name,
            .profile = p.name,
            .config = book.lookup(.configure, p, "cache.CMAKE_BUILD_TYPE", 0) orelse "",
            .projects = book.lookup(.configure, p, "cache.LLVM_ENABLE_PROJECTS", 0) orelse "",
            .generator = gen,
            .binary = if (unresolved or dir.len == 0) "" else try path.resolveAlloc(a, &.{ root, dir }),
            .problem = if (unresolved) "UnresolvedPresetDirectory" else "",
        };
        try entries.append(a, ctx);
        for ([_]Series{ .build, .tests }) |k| for (book.items(k)) |child| {
            if (!book.possible(k, child, 0) or !m.eq(book.lookup(k, child, "configurePreset", 0) orelse "", p.name)) continue;
            var entry = ctx;
            entry.profile = try std.fmt.allocPrint(a, "{s} / {s} · {s}", .{ p.name, child.name, if (k == .build) "Build" else "CTest" });
            if (k == .build) entry.build_preset = child.name else entry.test_preset = child.name;
            entry.config = book.lookup(k, child, "configuration", 0) orelse entry.config;
            try entries.append(a, entry);
        };
    }
    return entries.items;
}

test "CMake preset inheritance, includes, user build and test presets" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "base.json", .data =
        \\{"configurePresets":[{"name":"base","hidden":true,"generator":"Ninja","binaryDir":"${sourceDir}/build/${presetName}","cacheVariables":{"CMAKE_BUILD_TYPE":{"value":"Debug"}}}]}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "CMakePresets.json", .data =
        \\{"include":["base.json"],"configurePresets":[{"name":"dev","inherits":["base"]}],"testPresets":[{"name":"unit","configurePreset":"dev"}]}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "CMakeUserPresets.json", .data =
        \\{"buildPresets":[{"name":"local","configurePreset":"dev"}]}
    });
    const entries = try read(a, t.io, root, "test");
    try t.expectEqual(3, entries.len);
    try t.expectEqualStrings("local", entries[1].build_preset);
    try t.expectEqualStrings("unit", entries[2].test_preset);
    try t.expectEqualStrings("Debug", entries[0].config);
    try t.expect(m.samePath(try path.join(a, &.{ root, "build/dev" }), entries[0].binary));
}
