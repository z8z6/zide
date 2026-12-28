//! Resolve Zig modules and error-set members when zig-analyzer has no answer.
//! Runs on a cancellable worker. Only literal project paths are followed.
const std = @import("std");
const Cursor = @import("../zig_tokens.zig").Cursor;
const paths = @import("../workspace/path.zig");
const wire = @import("protocol.zig");
const File = @import("../index/sources.zig").File;
const fs = std.fs.path;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const Resolver = @This();
const Selection = union(enum) { member: Chain, error_name: Str };
pub const Target = union(enum) {
    source: wire.Location,
    translated: struct { header: Str, symbol: Str },
};

a: Allocator,
io: std.Io,
root: Str,
buffers: []const File,
budget: usize = 8 * 1024 * 1024,
script_limit: usize = 32,
stop: ?*std.atomic.Value(bool) = null,
scripts: std.HashMapUnmanaged(Str, ?[:0]const u8, paths.Context, std.hash_map.default_max_load_percentage) = .empty,

fn isCanceled(self: *const Resolver) bool {
    return if (self.stop) |stop| stop.load(.acquire) else false;
}

const Chain = struct {
    module: ?Str = null,
    fields: [12]Str = undefined,
    len: usize = 0,

    fn push(self: *Chain, name: Str) bool {
        if (self.len == self.fields.len) return false;
        self.fields[self.len] = name;
        self.len += 1;
        return true;
    }

    /// Stop at the clicked identifier even when the expression continues.
    /// With no caret accept only a simple, complete const alias.
    fn read(cursor: Cursor, caret: ?usize) ?Chain {
        var s = cursor;
        var chain = Chain{};
        var tok = s.next();
        if (tok.is("@import") and s.eat("(")) {
            tok = s.next();
            chain.module = tok.string() orelse return null;
            if (!s.eat(")")) return null;
        } else if (!chain.push(tok.id() orelse return null)) return null;
        while (true) {
            if (caret) |at| {
                if (at < tok.start) return null;
                if (at <= tok.start + tok.text.len) return chain;
            } else if (s.eat(";")) return chain;
            if (!s.eat(".")) return null;
            tok = s.next();
            if (!chain.push(tok.id() orelse return null)) return null;
        }
    }

    fn selected(text: [:0]const u8, at: usize) ?Selection {
        var s = Cursor.init(text);
        var after_dot = false;
        while (true) {
            const before = s;
            const tok = s.next();
            if (tok.tag == .eof or tok.start > at) return null;
            if (tok.tag == .keyword_error) {
                var scan = s;
                if (scan.eat(".")) {
                    const member = scan.next();
                    if (at >= member.start and at <= member.start + member.text.len)
                        return .{ .error_name = member.id() orelse return null };
                }
            }
            if (!after_dot and (tok.tag == .identifier or tok.is("@import")))
                if (read(before, at)) |chain| return .{ .member = chain };
            after_dot = tok.tag == .period;
        }
    }
};

const Decl = struct { offset: usize, alias: ?Chain = null };
fn declaration(text: [:0]const u8, name: Str) ?Decl {
    var s = Cursor.init(text);
    var depth: usize = 0;
    while (true) {
        const t = s.next();
        if (t.tag == .eof) return null;
        if (t.tag == .l_brace) depth += 1;
        if (t.tag == .r_brace) depth -|= 1;
        if (depth != 0 or (t.tag != .keyword_const and t.tag != .keyword_fn and t.tag != .keyword_var)) continue;
        const key = s.next();
        if (!std.mem.eql(u8, key.id() orelse continue, name)) continue;
        return .{ .offset = key.start, .alias = if (t.tag == .keyword_const and s.eat("=")) Chain.read(s, null) else null };
    }
}

fn modulePath(build: [:0]const u8, name: Str) ?Str {
    var s = Cursor.init(build);
    var found: ?Str = null;
    while (true) {
        const t = s.next();
        if (t.tag == .eof) return found;
        if (!t.is("addModule") or !s.eat("(")) continue;
        if (!std.mem.eql(u8, s.next().string() orelse continue, name) or !s.eat(",")) continue;
        if (!s.eat(".") or !s.eat("{")) continue;
        var depth: usize = 1;
        while (depth > 0) {
            const tok = s.next();
            if (tok.tag == .eof or tok.tag == .semicolon) return null;
            if (tok.tag == .l_brace) depth += 1;
            if (tok.tag == .r_brace) depth -= 1;
            if (depth != 1 or !tok.is("root_source_file") or !s.eat("=")) continue;
            if (s.next().id() == null or !s.eat(".") or !s.eat("path") or !s.eat("(")) return null;
            const value = s.next().string() orelse return null;
            if (!s.eat(")") or !std.mem.endsWith(u8, value, ".zig")) return null;
            if (found) |other| if (!paths.equal(other, value)) return null;
            found = value;
        }
    }
}

fn local(self: *Resolver, base: Str, part: Str) !?Str {
    if (part.len == 0 or fs.isAbsolute(part) or std.mem.findAny(u8, part, "\x00\r\n:\\") != null) return null;
    const file = try fs.resolve(self.a, &.{ base, part });
    return if (paths.contains(self.root, file)) file else null;
}

fn load(self: *Resolver, file: Str) !?[:0]const u8 {
    if (self.isCanceled() or !paths.contains(self.root, file)) return null;
    var input = File{ .path = file };
    for (self.buffers) |open| {
        if (paths.equal(open.path, file)) {
            input = open;
            break;
        }
    }
    if (input.draft == null) {
        const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, file, self.a) catch return null;
        if (!paths.contains(self.root, real)) return null;
        const info = std.Io.Dir.cwd().statFile(self.io, real, .{}) catch return null;
        if (info.kind != .file or info.size > self.budget) return null;
        input.path = real;
    }
    const bytes = input.read(self.a, self.io) catch return null;
    if (bytes.len > self.budget) return null;
    self.budget -= bytes.len;
    return try self.a.dupeSentinel(u8, bytes, 0);
}

/// Many imports share the same build files. Cache misses too, scoped to one
/// lookup, so a dependency graph never re-reads the same directory chain.
fn scriptText(self: *Resolver, file: Str) !?[:0]const u8 {
    if (self.isCanceled()) return null;
    // A full cache can still answer repeated imports. An unvisited script
    // might introduce another candidate, so stop that lookup on a cache miss.
    if (self.scripts.count() >= self.script_limit)
        return self.scripts.getContext(file, .{}) orelse error.ScriptLimitReached;
    const entry = try self.scripts.getOrPutContext(self.a, file, .{});
    if (!entry.found_existing) entry.value_ptr.* = try self.load(file);
    return entry.value_ptr.*;
}

fn named(self: *Resolver, origin: Str, name: Str) !?Str {
    if (std.mem.eql(u8, name, "std") or std.mem.eql(u8, name, "builtin") or std.mem.eql(u8, name, "root")) return null;
    var dir = fs.dirname(origin) orelse return null;
    while (paths.contains(self.root, dir)) {
        const script = try self.local(dir, "build.zig") orelse return null;
        if (try self.scriptText(script)) |build| {
            if (modulePath(build, name)) |file| return self.local(dir, file);
            if (@import("zig_native.zig").translatedHeader(build, name, origin)) |header| {
                if (@import("../languages/registry.zig").Language.isHeader(header)) return self.local(dir, header);
            }
            // Only local .dependencies entries. Never fetch URLs, run a build
            // script or search arbitrary directories for a similar filename.
            const manifest = try self.local(dir, "build.zig.zon") orelse return null;
            const zon = try self.scriptText(manifest) orelse return null;
            var s = Cursor.init(zon);
            var found: ?Str = null;
            while (!s.eat("dependencies")) if (s.next().tag == .eof) return null;
            if (!s.eat("=") or !s.eat(".") or !s.eat("{")) return null;
            var depth: usize = 1;
            while (!self.isCanceled()) {
                const tok = s.next();
                if (tok.tag == .eof) return null;
                if (tok.tag == .l_brace) depth += 1;
                if (tok.tag == .r_brace) depth -= 1;
                if (depth == 0) return found;
                if (depth != 2 or !tok.is("path") or !s.eat("=")) continue;
                const value = s.next().string() orelse continue;
                const dep = try self.local(dir, value) orelse continue;
                const other = try self.scriptText(try self.local(dep, "build.zig") orelse continue) orelse continue;
                const relative = modulePath(other, name) orelse continue;
                const candidate = try self.local(dep, relative) orelse continue;
                if (found) |previous| if (!paths.equal(previous, candidate)) return null;
                found = candidate;
            }
            return null;
        }
        dir = fs.dirname(dir) orelse return null;
    }
    return null;
}

fn imported(self: *Resolver, file: Str, name: Str) !?Str {
    if (std.mem.endsWith(u8, name, ".zig")) return self.local(fs.dirname(file) orelse return null, name);
    return self.named(file, name) catch |err| switch (err) {
        error.ScriptLimitReached => null,
        else => return err,
    };
}

/// Only an explicit error set declares a member. Return expressions, switch
/// arms and ordinary fields are uses, even when their spelling is identical.
fn errorMember(text: [:0]const u8, name: Str, before: ?usize) ?usize {
    if (std.mem.find(u8, text, name) == null) return null;
    var s = Cursor.init(text);
    var nearest: ?usize = null;
    while (true) {
        const tok = s.next();
        if (tok.tag == .eof) return nearest;
        if (tok.tag != .keyword_error or !s.eat("{")) continue;
        while (true) {
            const member = s.next();
            if (member.tag == .doc_comment or member.tag == .container_doc_comment) continue;
            const id = member.id() orelse break;
            const comma = s.eat(",");
            if (!comma and !s.eat("}")) break;
            if (std.mem.eql(u8, id, name)) {
                // In the calling file prefer the closest preceding signature.
                if (before == null or member.start > before.?) return nearest orelse member.start;
                nearest = member.start;
            }
            if (!comma) break;
        }
    }
}

/// Zig errors have no receiver to follow. Search one import distance at a
/// time, and don't guess between two modules at the same distance. Reuse the
/// normal resolver's project boundary, draft snapshots and byte budget.
fn resolveError(self: *Resolver, origin: Str, text: [:0]const u8, name: Str, at: usize) !?Target {
    const Source = struct { path: Str, text: ?[:0]const u8 = null };
    var queue: [128]Source = undefined;
    queue[0] = .{ .path = origin, .text = text };
    var count: usize = 1;
    var first: usize = 0;
    while (first < count) {
        const last = count;
        var match: ?wire.Location = null;
        for (queue[first..last]) |*item| {
            if (self.isCanceled()) return null;
            if (item.text == null) item.text = try self.load(item.path);
            const bytes = item.text orelse continue;
            const offset = errorMember(bytes, name, if (first == 0) at else null) orelse continue;
            if (match != null) return null;
            match = .{ .path = item.path, .position = try wire.position(bytes, offset) };
        }
        if (match) |loc| return .{ .source = loc };
        for (queue[first..last]) |item| {
            var s = Cursor.init(item.text orelse continue);
            while (true) {
                const tok = s.next();
                if (tok.tag == .eof) break;
                if (!tok.is("@import") or !s.eat("(")) continue;
                if (self.isCanceled()) return null;
                const module = s.next().string() orelse continue;
                if (!s.eat(")")) continue;
                const file = try self.imported(item.path, module) orelse continue;
                if (!std.mem.endsWith(u8, file, ".zig")) continue;
                for (queue[0..count]) |seen| {
                    if (paths.equal(seen.path, file)) break;
                } else {
                    if (count == queue.len) return null;
                    queue[count] = .{ .path = file };
                    count += 1;
                }
            }
        }
        first = last;
    }
    return null;
}

pub fn resolve(self: *Resolver, origin: Str, source: Str, at: usize) !?Target {
    if (!paths.contains(self.root, origin) or !std.mem.endsWith(u8, origin, ".zig") or at > source.len) return null;
    if (self.isCanceled()) return null;
    var file = origin;
    var text: [:0]const u8 = try self.a.dupeSentinel(u8, source, 0);
    var chain = switch (Chain.selected(text, at) orelse return null) {
        .member => |chain| chain,
        .error_name => |name| return self.resolveError(origin, text, name, at),
    };
    var crossed = false;
    for (0..16) |_| {
        if (chain.module) |name| {
            file = try self.imported(file, name) orelse return null;
            if (@import("../languages/registry.zig").Language.isHeader(file)) {
                if (chain.len > 1) return null;
                const real = std.Io.Dir.cwd().realPathFileAlloc(self.io, file, self.a) catch return null;
                if (!paths.contains(self.root, real)) return null;
                return .{ .translated = .{ .header = file, .symbol = if (chain.len == 0) "" else chain.fields[0] } };
            }
            text = try self.load(file) orelse return null;
            crossed = true;
            if (chain.len == 0) return .{ .source = .{ .path = file, .position = .{ .line = 0, .character = 0 } } };
        }
        if (chain.len == 0) return null;
        const decl = declaration(text, chain.fields[0]) orelse return null;
        if (chain.len == 1 and crossed and (decl.alias == null or decl.alias.?.module == null))
            return .{ .source = .{ .path = file, .position = try wire.position(text, decl.offset) } };
        var next = decl.alias orelse return null;
        for (chain.fields[1..chain.len]) |field| if (!next.push(field)) return null;
        chain = next;
    }
    return null;
}

test "named import, re-export, and method resolve through a local dependency and unsaved edits" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const main =
        \\const w = @import("win");
        \\const Window = w.Window;
        \\fn start() void { Window.create(); }
    ;
    const files = [_]File{
        .{ .path = "E:/demo/build.zig", .draft = "const ui = b.dependency(\"ui\", .{});" },
        .{ .path = "E:/demo/build.zig.zon", .draft = ".{ .dependencies = .{ .ui = .{ .path = \"ui\" } } }" },
        .{ .path = "E:/demo/ui/build.zig", .draft = "const mod = b.addModule(\"win\", .{ .root_source_file = b.path(\"src/root.zig\") });" },
        .{ .path = "E:/demo/ui/src/root.zig", .draft = "pub const Window = @import(\"window.zig\");" },
        .{ .path = "E:/demo/ui/src/window.zig", .draft = "// pub fn create() void {}\npub fn create() void {}" },
    };
    const origin = "E:/demo/src/main.zig";
    // Resolve both imports with room for exactly the four probed paths,
    // including the missing build.zig in src/.
    var r = Resolver{ .a = arena.allocator(), .io = t.io, .root = "E:/demo", .buffers = &files, .script_limit = 4 };
    const hit = (try r.resolve(origin, main, std.mem.find(u8, main, "create").? + 1)).?.source;
    try t.expect(paths.equal(files[4].path, hit.path));
    try t.expectEqual(1, hit.position.line);
    try t.expectEqual(7, hit.position.character);
    try t.expectEqual(4, r.scripts.count());
    try t.expect(try r.imported("E:/demo/unseen/main.zig", "win") == null);
    const root = (try r.resolve(origin, main, std.mem.find(u8, main, "win").? + 1)).?.source;
    try t.expect(paths.equal(files[3].path, root.path));
    try t.expectEqual(0, root.position.line);
}

test "module fallback stops on ambiguity, cycles, cancellation and paths outside the project" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const mod = "const mod = b.addModule(\"win\", .{ .root_source_file = b.path(\"root.zig\") });";
    const origin = "E:/demo/main.zig";
    const files = [_]File{
        .{ .path = "E:/demo/build.zig", .draft = "" },
        .{ .path = "E:/demo/build.zig.zon", .draft = ".{ .dependencies = .{ .a = .{.path=\"a\"}, .b = .{.path=\"b\"} } }" },
        .{ .path = "E:/demo/a/build.zig", .draft = mod },
        .{ .path = "E:/demo/b/build.zig", .draft = mod },
        .{ .path = "E:/demo/a/root.zig", .draft = "" },
        .{ .path = "E:/demo/b/root.zig", .draft = "" },
        .{ .path = "E:/escape.zig", .draft = "" },
    };
    var canceled = std.atomic.Value(bool).init(false);
    var r = Resolver{ .a = arena.allocator(), .io = t.io, .root = "E:/demo", .buffers = &files, .stop = &canceled };
    try t.expect(try r.resolve(origin, "@import(\"win\")", 10) == null);
    try t.expect(try r.resolve(origin, "@import(\"../escape.zig\")", 14) == null);
    try t.expect(try r.resolve(origin, "const A = B; const B = A;", 10) == null);
    try t.expect(try r.resolve(origin, "// @import(\"a/root.zig\")", 15) == null);
    canceled.store(true, .release);
    try t.expect(try r.resolve(origin, "@import(\"a/root.zig\")", 10) == null);
}

test "error literals follow named imports and local re-exports to an exact error-set member" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const origin = "E:/demo/src/main.zig";
    const main =
        \\const library = @import("graphics");
        \\const note = "error{OpenFailed}";
        \\// error{OpenFailed}
        \\fn start() !void { return error.OpenFailed; }
    ;
    const files = [_]File{
        .{ .path = "E:/demo/build.zig", .draft = "" },
        .{ .path = "E:/demo/build.zig.zon", .draft = ".{.dependencies=.{.gfx=.{.path=\"gfx\"}}}" },
        .{ .path = "E:/demo/gfx/build.zig", .draft = "b.addModule(\"graphics\", .{.root_source_file=b.path(\"root.zig\")});" },
        .{ .path = "E:/demo/gfx/root.zig", .draft = "pub const errors = @import(\"errors.zig\"); fn f() !void {return error.OpenFailed;}" },
        .{ .path = "E:/demo/gfx/errors.zig", .draft = "pub const Problem = error{\n /// 设备\n BadFormat, OpenFailed, }; " },
        .{ .path = "E:/demo/unrelated.zig", .draft = "pub const E = error{OpenFailed};" },
    };
    var resolver = Resolver{ .a = arena.allocator(), .io = t.io, .root = "E:/demo", .buffers = &files };
    const at = std.mem.findLast(u8, main, "OpenFailed").?;
    const result = (try resolver.resolve(origin, main, at + 1)).?.source;
    try t.expect(paths.equal(files[4].path, result.path));
    try t.expectEqualDeep(wire.Position{ .line = 2, .character = 12 }, result.position);
    try t.expect(try resolver.resolve(origin, main, std.mem.find(u8, main, "OpenFailed").?) == null);
    try t.expect(try resolver.resolve(origin, main, std.mem.find(u8, main, "// error").? + 10) == null);
}

test "an error lookup respects scope, ties, import cycles and local declaration order" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const origin = "E:/demo/main.zig";
    const files = [_]File{
        .{ .path = "E:/demo/a.zig", .draft = "const root = @import(\"main.zig\"); const E = error{Fault};" },
        .{ .path = "E:/demo/b.zig", .draft = "const E = error{Fault};" },
        .{ .path = "E:/outside.zig", .draft = "const E = error{Missing};" },
    };
    var resolver = Resolver{ .a = arena.allocator(), .io = t.io, .root = "E:/demo", .buffers = &files };
    const tied = "const a=@import(\"a.zig\"); const b=@import(\"b.zig\"); const e = error.Fault;";
    try t.expect(try resolver.resolve(origin, tied, std.mem.findLast(u8, tied, "Fault").?) == null);
    const missing = "const a=@import(\"a.zig\"); const b=@import(\"../outside.zig\"); const e=error.Missing;";
    try t.expect(try resolver.resolve(origin, missing, std.mem.findLast(u8, missing, "Missing").?) == null);
    const local_errors =
        \\const First = error{Fault};
        \\fn fail() error{Fault} { return error.Fault; }
        \\const Last = error{Fault};
    ;
    const here = (try resolver.resolve(origin, local_errors, std.mem.find(u8, local_errors, ".Fault").? + 2)).?.source;
    try t.expectEqualStrings(origin, here.path);
    try t.expectEqualDeep(wire.Position{ .line = 1, .character = 16 }, here.position);
}
