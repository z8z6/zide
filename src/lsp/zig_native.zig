//! Identify explicit Zig-to-C references without evaluating build.zig,
//! compiling the project, or treating an arbitrary Zig field as a C call.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const Reference = @This();
const Token = @import("../zig_tokens.zig").Token;
const Cursor = @import("../zig_tokens.zig").Cursor;

/// Empty symbol means the user selected the literal in @cInclude.
symbol: []const u8 = "",
headers: []const []const u8 = &.{},
module: ?[]const u8 = null,

fn imported(a: Allocator, symbol: []const u8, name: []const u8) !?Reference {
    if (eq(u8, name, "std") or eq(u8, name, "builtin") or eq(u8, name, "root")) return null;
    return .{ .symbol = try a.dupe(u8, symbol), .module = try a.dupe(u8, name) };
}

fn includes(a: Allocator, s: *Cursor, symbol: []const u8) !Reference {
    var headers: std.ArrayList([]const u8) = .empty;
    var depth: usize = 1;
    while (depth > 0) {
        const t = s.next();
        if (t.tag == .eof) break;
        if (t.tag == .l_paren) depth += 1;
        if (t.tag == .r_paren) depth -= 1;
        if (!t.is("@cInclude") or !s.eat("(")) continue;
        depth += 1;
        const path = s.next().string() orelse continue;
        if (headers.items.len < 64) try headers.append(a, try a.dupe(u8, path));
    }
    return .{ .symbol = try a.dupe(u8, symbol), .headers = headers.items };
}

/// Resolve simple const aliases in either declaration order. An ordinary
/// field on a value or a Zig function with the same spelling is not evidence.
fn bind(a: Allocator, source: [:0]const u8, receiver: ?[]const u8, symbol: []const u8, hops: usize) Allocator.Error!?Reference {
    if (hops >= 5) return null;
    var s = Cursor.init(source);
    while (true) {
        const tok = s.next();
        if (tok.tag == .eof) return null;
        if (tok.tag == .keyword_extern and receiver == null) {
            var check = s;
            var kind = check.next();
            if (kind.tag == .string_literal) kind = check.next();
            if (kind.tag != .keyword_fn and kind.tag != .keyword_var and kind.tag != .keyword_const) continue;
            const name = check.next().id() orelse continue;
            if (eq(u8, name, symbol)) return .{ .symbol = try a.dupe(u8, symbol) };
        }
        if (tok.tag != .keyword_const) continue;
        const id = s.next().id() orelse continue;
        if (!eq(u8, id, receiver orelse symbol) or !s.eat("=")) continue;
        const value = s.next();
        if (value.is("@cImport") and receiver != null and s.eat("(")) return try includes(a, &s, symbol);
        if (value.is("@import") and s.eat("(")) {
            const name = s.next().string() orelse continue;
            if (!s.eat(")")) continue;
            if (receiver != null) return imported(a, symbol, name);
            if (s.eat(".")) {
                const member = s.next().id() orelse continue;
                if (s.eat(";")) return imported(a, member, name);
            }
        }
        const alias = value.id() orelse continue;
        if (s.eat(";")) {
            if (receiver != null) return bind(a, source, alias, symbol, hops + 1);
            return bind(a, source, null, alias, hops + 1);
        }
        if (receiver == null and s.eat(".")) {
            const member = s.next().id() orelse continue;
            if (s.eat(";")) return bind(a, source, alias, member, hops + 1);
        }
    }
}

pub fn at(a: Allocator, source: [:0]const u8, pos: usize) !?Reference {
    var s = Cursor.init(source);
    var trail: [5]Token = @splat(.{});
    while (true) {
        const t = s.next();
        if (t.tag == .eof or t.start > pos) return null;
        if (pos < t.start + t.text.len or (pos == t.start + t.text.len and t.tag == .identifier)) {
            if (trail[1].is("@cInclude") and trail[0].is("(")) {
                const path = t.string() orelse return null;
                const headers = try a.alloc([]const u8, 1);
                headers[0] = try a.dupe(u8, path);
                return .{ .headers = headers };
            }
            const name = t.id() orelse return null;
            if (trail[0].tag != .period) return bind(a, source, null, name, 0);
            if (trail[1].id()) |receiver| {
                if (trail[2].tag == .period) {
                    if (!trail[1].is("api") and !trail[1].is("c") and !trail[1].is("bindings")) return null;
                    return bind(a, source, trail[3].id() orelse return null, name, 0);
                }
                return bind(a, source, receiver, name, 0);
            }
            if (trail[1].is(")") and trail[3].is("(") and trail[4].is("@import")) {
                return imported(a, name, trail[2].string() orelse return null);
            }
            return null;
        }
        std.mem.copyBackwards(Token, trail[1..], trail[0..4]);
        trail[0] = t;
    }
}

fn nearby(header: []const u8, origin: []const u8) usize {
    const folder = std.fs.path.dirname(header) orelse return 0;
    const from = std.fs.path.dirname(origin) orelse return 0;
    return if (Paths.hasSuffix(from, folder)) folder.len else 0;
}

/// Only pair variables in the same function. A project can provide several
/// modules named "bindings"; prefer the one beside the importing source.
pub fn translatedHeader(source: [:0]const u8, module: []const u8, origin: []const u8) ?[]const u8 {
    var mappings: [64]struct { name: []const u8, path: []const u8 } = undefined;
    var count: usize = 0;
    var active: ?[]const u8 = null;
    var answer: ?[]const u8 = null;
    var best: usize = 0;
    var ambiguous = false;
    var s = Cursor.init(source);
    while (true) {
        const token = s.next();
        if (token.tag == .eof) break;
        if (token.tag == .keyword_fn) {
            active = null;
            count = 0;
        }
        if (token.tag == .semicolon) active = null;
        if (token.tag == .keyword_const) {
            var copy = s;
            const name = copy.next().id() orelse continue;
            if (copy.eat("=")) active = name;
        }
        if (token.is("addTranslateC") and active != null and count < mappings.len) {
            var scan = s;
            while (true) {
                const t = scan.next();
                if (t.tag == .eof or t.tag == .semicolon) break;
                if (!t.is("root_source_file") or !scan.eat("=")) continue;
                if (scan.next().tag != .identifier or !scan.eat(".") or !scan.eat("path") or !scan.eat("(")) break;
                const path = scan.next().string() orelse break;
                mappings[count] = .{ .name = active.?, .path = path };
                count += 1;
                break;
            }
        }
        if (!token.is("addImport") or !s.eat("(")) continue;
        const name = s.next().string() orelse continue;
        if (!eq(u8, module, name) or !s.eat(",")) continue;
        const key = s.next().id() orelse continue;
        for (mappings[0..count]) |m| if (eq(u8, key, m.name)) {
            const score = nearby(m.path, origin);
            if (answer == null or score > best) {
                answer = m.path;
                best = score;
                ambiguous = false;
            } else if (score == best and !eq(u8, answer.?, m.path)) ambiguous = true;
        };
    }
    return if (ambiguous) null else answer;
}

/// A pub extern declaration in an imported .zig file can also be the
/// bridge. Do not capture an ordinary Zig wrapper that has its own body.
pub fn wrapper(a: Allocator, source: [:0]const u8, symbol: []const u8) !?Reference {
    const reference = try bind(a, source, null, symbol, 0) orelse return null;
    if (reference.module != null) return null;
    return reference;
}

test "native references retain the matching import, headers, aliases and externs" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\const other = @cImport({ @cInclude("wrong.h"); });
        \\const c = @cImport({ @cInclude("sample.h"); @cInclude("audio/mix.h"); });
        \\const send = c.mix;
        \\extern "bridge" fn stop() void;
        \\fn play() void { c.mix(); send(); stop(); }
        \\// c.missing()
        \\const text = "stop()";
    ;
    const ref = (try at(a, source, std.mem.findLast(u8, source, "c.mix").? + 3)).?;
    try t.expectEqualStrings("mix", ref.symbol);
    try t.expectEqual(2, ref.headers.len);
    try t.expectEqualStrings("sample.h", ref.headers[0]);
    try t.expectEqualStrings("audio/mix.h", ref.headers[1]);
    const header = (try at(a, source, std.mem.find(u8, source, "sample.h").? + 1)).?;
    try t.expectEqualStrings("", header.symbol);
    try t.expectEqualStrings("sample.h", header.headers[0]);
    try t.expectEqualStrings("mix", (try at(a, source, std.mem.find(u8, source, "send()").?)).?.symbol);
    try t.expectEqualStrings("stop", (try at(a, source, std.mem.find(u8, source, "stop();").?)).?.symbol);
    try t.expect(try at(a, source, std.mem.find(u8, source, "missing").?) == null);
    try t.expect(try at(a, source, std.mem.findLast(u8, source, "stop()").?) == null);
}

test "Zig module bindings can be traced without running the build" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const source = "const api = @import(\"driver\"); fn play() void { api.sample(); }";
    const reference = (try at(arena.allocator(), source, std.mem.find(u8, source, "sample").?)).?;
    const build =
        \\const generated = b.addTranslateC(.{ .root_source_file = b.path("audio.h"), .target = target });
        \\mod.addImport("driver", generated.createModule());
    ;
    try t.expectEqualStrings("audio.h", translatedHeader(build, reference.module.?, "play.zig").?);
    try t.expect(translatedHeader(build, "unrelated", "play.zig") == null);
    const other = "const c = struct { fn sample() void {} }; fn play() void { c.sample(); }";
    try t.expect(try at(arena.allocator(), other, std.mem.findLast(u8, other, "sample").?) == null);
}

test "separate scopes may reuse a translated module name" {
    const build =
        \\fn window() void {
        \\  const native = b.addTranslateC(.{.root_source_file=b.path("src/win/windows.h")});
        \\  m.addImport("bindings",native.createModule());
        \\}
        \\fn render() void {
        \\  const native = b.addTranslateC(.{.root_source_file=b.path("src/render/gpu.h")});
        \\  m.addImport("bindings",native.createModule());
        \\}
    ;
    try std.testing.expectEqualStrings("src/render/gpu.h", translatedHeader(build, "bindings", "E:\\demo\\src\\render\\root.zig").?);
    try std.testing.expectEqualStrings("src/win/windows.h", translatedHeader(build, "bindings", "E:/demo/src/win/window.zig").?);
    try std.testing.expect(translatedHeader(build, "bindings", "main.zig") == null);
}
