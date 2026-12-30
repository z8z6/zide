//! Follow a bounded set of literal includes for Zig's translated C modules.
//! The scanner reads regular local headers only. It neither evaluates build
//! scripts nor runs a compiler or a preprocessor.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const background = @import("../background.zig");
const sources = @import("../index/sources.zig");
const Settings = @import("settings.zig");
const paths = @import("../remote/path.zig");
const syntax = @import("../editor/syntax.zig");
const Stream = @import("../editor/source_tokens.zig");
const Symbol = @import("../editor/native_symbol.zig");
const Location = @import("protocol.zig").Location;
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const Search = @This();
const Item = struct { file: sources.File, depth: usize };
const max_files = 192;
const max_depth = 5;

queue: std.ArrayList(Item) = .empty,
seen: std.HashMapUnmanaged([]const u8, void, Paths.Context, std.hash_map.default_max_load_percentage) = .empty,
files: []const sources.File,
roots: []const []const u8,
ctx: background.Context,

fn addDir(a: Allocator, dirs: *std.ArrayList([]const u8), base: []const u8, suffix: []const u8) !void {
    if (dirs.items.len >= 64 or base.len == 0) return;
    const raw = try path.join(a, &.{ base, suffix });
    std.mem.replaceScalar(u8, raw, '\\', '/');
    const dir = std.mem.trimEnd(u8, raw, "/");
    paths.validateRoot(dir, true) catch return;
    for (dirs.items) |value| if (std.ascii.eqlIgnoreCase(value, dir)) return;
    try dirs.append(a, dir);
}

pub fn directories(a: Allocator, settings: *const Settings.Values, env: *const std.process.Environ.Map) !Settings.Paths {
    var dirs: std.ArrayList([]const u8) = .empty;
    for ([_]Settings.Paths{ settings.c_includes, settings.c_system, settings.cpp_includes, settings.cpp_system }) |list| {
        for (list) |item| try addDir(a, &dirs, item, "");
    }
    try addSdkDirs(a, &dirs, settings, env);
    return dirs.items;
}

/// Supply the same SDK search order to inferred clangd commands in Zig projects.
pub fn sdkDirectories(a: Allocator, settings: *const Settings.Values, env: *const std.process.Environ.Map) !Settings.Paths {
    var dirs: std.ArrayList([]const u8) = .empty;
    try addSdkDirs(a, &dirs, settings, env);
    return dirs.items;
}

fn addSdkDirs(a: Allocator, dirs: *std.ArrayList([]const u8), settings: *const Settings.Values, env: *const std.process.Environ.Map) !void {
    if (env.get("VULKAN_SDK")) |sdk| try addDir(a, dirs, sdk, "Include");
    const windows = "libc/include/any-windows-any";
    const lib = Settings.first(settings.zig_lib) orelse env.get("ZIG_LIB_DIR");
    if (lib) |dir| {
        try addDir(a, dirs, dir, windows);
        try addDir(a, dirs, dir, "include");
    } else if (Settings.first(settings.zig_executable)) |zig| {
        if (path.dirname(zig)) |dir| {
            try addDir(a, dirs, dir, "lib/" ++ windows);
            try addDir(a, dirs, dir, "lib/include");
        }
    } else {
        var it = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
        while (it.next()) |dir| {
            if (std.ascii.findIgnoreCase(path.basename(dir), "zig") == null) continue;
            try addDir(a, dirs, dir, "lib/" ++ windows);
            try addDir(a, dirs, dir, "lib/include");
        }
    }
}

fn offer(self: *Search, file: sources.File, depth: usize) !void {
    if (self.queue.items.len >= max_files) return;
    const a = self.ctx.a;
    // File paths remain alive for the whole search, just like the queue.
    if ((try self.seen.getOrPutContext(a, file.path, .{})).found_existing) return;
    try self.queue.append(a, .{ .file = file, .depth = depth });
}

fn candidate(self: *Search, root: []const u8, name: []const u8, depth: usize, scratch: Allocator) !bool {
    const full = try path.join(scratch, &.{ root, name });
    for (self.files) |file| {
        if (file.draft == null or !Paths.equal(file.path, full)) continue;
        try self.offer(file, depth);
        return true;
    }
    const stat = std.Io.Dir.cwd().statFile(self.ctx.io, full, .{}) catch return false;
    if (stat.kind != .file or stat.size > @import("../editor/document.zig").max_bytes) return false;
    try self.offer(.{ .path = try self.ctx.a.dupe(u8, full) }, depth);
    return true;
}

fn include(self: *Search, from: ?[]const u8, name: []const u8, depth: usize, scratch: Allocator) !void {
    if (self.queue.items.len >= max_files or self.ctx.canceled()) return;
    paths.validateRelative(name, true) catch return;
    if (!syntax.Language.isHeader(name)) return;
    if (from) |base| if (try self.candidate(base, name, depth, scratch)) return;
    for (self.roots) |root| if (try self.candidate(root, name, depth, scratch)) return;
}

fn children(self: *Search, item: Item, source: []const u8, scratch: Allocator) !void {
    if (item.depth >= max_depth or std.mem.find(u8, source, "include") == null) return;
    var stream = Stream.init(.cpp, source);
    var row: ?usize = null;
    while (stream.next()) |t| {
        if (self.queue.items.len >= max_files or self.ctx.canceled()) break;
        if (row == t.row) continue;
        row = t.row;
        if (t.text[0] != '#') continue;
        const line = stream.lexer.line;
        const h = syntax.cInclude(line, .{ .kind = t.kind, .start = t.column, .end = t.column + t.text.len }) orelse continue;
        const folder = if (h.quoted) path.dirname(item.file.path) else null;
        try self.include(folder, line[h.start..h.end], item.depth + 1, scratch);
    }
}

pub fn find(ctx: background.Context, files: []const sources.File, roots: Settings.Paths, headers: Settings.Paths, name: []const u8) !?Location {
    if (headers.len == 0) return null;
    var search = Search{ .ctx = ctx, .files = files, .roots = roots };
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    const temp = scratch.allocator();
    for (headers) |h| {
        paths.validateRelative(h, true) catch continue;
        for (files) |file| {
            if (Paths.hasSuffix(file.path, h)) try search.offer(file, 0);
        }
        try search.include(null, h, 0, temp);
    }
    return search.lookup(name, &scratch);
}

/// Start at an exact translated header, rather than guessing by basename.
pub fn fromFile(ctx: background.Context, files: []const sources.File, roots: Settings.Paths, header: []const u8, name: []const u8) !?Location {
    var search = Search{ .ctx = ctx, .files = files, .roots = roots };
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    const dir = path.dirname(header) orelse return null;
    if (!try search.candidate(dir, path.basename(header), 0, scratch.allocator())) return null;
    return search.lookup(name, &scratch);
}

fn lookup(search: *Search, name: []const u8, scratch: *std.heap.ArenaAllocator) !?Location {
    const ctx = search.ctx;
    const temp = scratch.allocator();
    var i: usize = 0;
    var read: usize = 0;
    while (i < search.queue.items.len and read < 24 * 1024 * 1024) : (i += 1) {
        if (ctx.canceled()) return null;
        _ = scratch.reset(.retain_capacity);
        const item = search.queue.items[i];
        const text = item.file.read(temp, ctx.io) catch |err| {
            if (err == error.OutOfMemory) return err;
            continue;
        };
        read += text.len;
        if (name.len == 0) return .{ .path = item.file.path, .position = .{ .line = 0, .character = 0 } };
        if (Symbol.find(text, name, true)) |match| {
            return .{ .path = item.file.path, .position = try @import("protocol.zig").position(text, match.offset) };
        }
        try search.children(item, text, temp);
    }
    return null;
}

test "translated headers follow safe literal includes, cycles and open drafts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var stop = std.atomic.Value(bool).init(false);
    const ctx = background.Context{ .a = arena.allocator(), .io = t.io, .stop = &stop };
    const files = [_]sources.File{
        .{ .path = "E:\\src\\bridge.h", .draft = "/*\n#include <skip.h>\n*/\n#include <api/main.h>\n" },
        .{ .path = "E:\\sdk\\api\\main.h", .draft = "#include \"main.h\"\n# include \"../skip.h\"\n#include \"core.h\"" },
        .{ .path = "E:\\sdk\\api\\core.h", .draft = "/* header */\nint draw(int);" },
        .{ .path = "E:\\sdk\\skip.h", .draft = "int skip(void);" },
    };
    const loc = (try find(ctx, &files, &.{"E:\\sdk"}, &.{"bridge.h"}, "draw")).?;
    try t.expectEqualStrings(files[2].path, loc.path);
    try t.expectEqual(1, loc.position.line);
    try t.expect(try find(ctx, &files, &.{"E:\\sdk"}, &.{"bridge.h"}, "skip") == null);
}
