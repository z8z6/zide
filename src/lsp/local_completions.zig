//! Offline completions when a data language server has no schema. A real
//! server response always wins. These edits are single-token replacements.
const std = @import("std");
const wire = @import("protocol.zig");
const Language = @import("../languages/registry.zig").Language;
const Allocator = std.mem.Allocator;
const Completion = wire.Completion;
const window_bytes = 256 * 1024;

pub fn fallback(a: Allocator, q: wire.Query) ![]const Completion {
    if (q.offset > q.text.len) return &.{};
    const lang = Language.detect(q.path);
    if (lang != .toml and lang != .yaml) return &.{};
    const left = q.text[0..q.offset];
    const line_start = if (std.mem.findScalarLast(u8, left, '\n')) |lf| lf + 1 else 0;
    var start = q.offset;
    while (start > line_start and token(q.text[start - 1])) start -= 1;
    var end = q.offset;
    while (end < q.text.len and token(q.text[end])) end += 1;
    if (end - start > 128) return &.{};
    var out = Candidates{ .a = a, .prefix = q.text[start..q.offset], .start = start, .end = end, .matching = q.matching };
    if (lang == .toml) {
        const before = std.mem.trim(u8, q.text[line_start..start], " \t");
        if (before.len == 0 or before[0] == '[') {
            try tomlKeys(&out, q.text, line_start, before);
        } else if (before[before.len - 1] == '=' and bareKey(before) != null) {
            for ([_][]const u8{ "true", "false", "inf", "nan" }) |keyword| try out.add(keyword);
        }
    } else if (start > line_start and q.text[start - 1] == '*') {
        const marker = start - 1;
        const before = q.text[line_start..marker];
        if (!isNode(before) or std.mem.findAny(u8, before, "#\"'") != null) return &.{};
        // An alias can only refer to an earlier anchor in the same YAML
        // document. Bound the work when editing a generated multi-MB file.
        const low = marker -| window_bytes;
        var lines = std.mem.splitBackwardsScalar(u8, q.text[low..marker], '\n');
        while (lines.next()) |raw| {
            if (out.items.items.len == 128) break;
            const line = std.mem.trimEnd(u8, raw[0 .. std.mem.findAny(u8, raw, "#\"'") orelse raw.len], " \t\r");
            if (std.mem.eql(u8, line, "---") or std.mem.eql(u8, line, "...")) break;
            var at: usize = 0;
            while (std.mem.findScalarPos(u8, line, at, '&')) |amp| {
                if (isNode(line[0..amp])) {
                    var i = amp + 1;
                    while (i < line.len and token(line[i])) i += 1;
                    try out.add(line[amp + 1 .. i]);
                }
                if (out.items.items.len == 128) break;
                at = amp + 1;
            }
        }
    }
    return out.items.items;
}

fn token(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 128;
}

const Table = struct {
    name: []const u8,
    repeated: bool,

    fn parse(line: []const u8) ?Table {
        const h = std.mem.trim(u8, line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len], " \t\r");
        if (h.len < 3 or h[0] != '[' or h[h.len - 1] != ']') return null;
        const array = h[1] == '[';
        if (array and (h.len < 5 or h[h.len - 2] != ']')) return null;
        const key = if (array) h[2 .. h.len - 2] else h[1 .. h.len - 1];
        if (!bare(key)) return null;
        return .{ .name = key, .repeated = array };
    }

    fn similar(self: Table, other: Table) bool {
        if (self.repeated or other.repeated) return self.repeated == other.repeated and std.mem.eql(u8, self.name, other.name);
        const dot = std.mem.findScalarLast(u8, self.name, '.') orelse return false;
        return dot == std.mem.findScalarLast(u8, other.name, '.') and std.mem.eql(u8, self.name[0..dot], other.name[0..dot]);
    }
};

fn bare(key: []const u8) bool {
    if (key.len == 0 or key.len > 128) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    return true;
}

fn bareKey(line: []const u8) ?[]const u8 {
    const eq = std.mem.findScalar(u8, line, '=') orelse return null;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    return if (bare(key)) key else null;
}

/// Infer suggestions from sibling tables and earlier entries of an array
/// of tables. Leave quoted keys and uncertain structures to Taplo.
fn tomlKeys(out: *Candidates, text: []const u8, line_start: usize, before: []const u8) !void {
    const array = std.mem.startsWith(u8, before, "[[");
    const namespace = if (before.len == 0) "" else before[if (array) @as(usize, 2) else 1..];
    var previous = std.mem.splitBackwardsScalar(u8, text[line_start -| window_bytes..line_start], '\n');
    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(out.a);
    var current: ?Table = null;
    var pending: std.ArrayList([]const u8) = .empty;
    defer pending.deinit(out.a);
    if (before.len == 0) {
        // Exclude keys declared below the insertion point as well.
        const end = @min(text.len, line_start + window_bytes);
        var next = std.mem.splitScalar(u8, text[line_start..end], '\n');
        _ = next.next();
        while (next.next()) |raw| {
            const line = std.mem.trimStart(u8, raw, " \t");
            if (std.mem.startsWith(u8, line, "[")) break;
            if (bareKey(line)) |key| try used.put(out.a, key, {});
        }
    }
    while (previous.next()) |raw| {
        if (out.items.items.len >= 128) break;
        const line = std.mem.trimStart(u8, raw, " \t");
        if (std.mem.startsWith(u8, line, "[")) {
            const table = Table.parse(line) orelse break;
            if (before.len != 0) {
                if (array != table.repeated or !std.mem.startsWith(u8, table.name, namespace)) continue;
                const tail = table.name[namespace.len..];
                if (array) {
                    try out.add(tail);
                } else if (std.mem.findScalar(u8, tail, '.')) |dot| {
                    // Repeating a normal table would create an invalid TOML
                    // document. Offer only its namespace for a new sibling.
                    try out.add(tail[0 .. dot + 1]);
                }
            } else if (current) |section| {
                // Scanning backwards, a table's keys precede its header.
                if (section.similar(table)) for (pending.items) |key| try out.add(key);
                pending.clearRetainingCapacity();
            } else current = table;
        } else if (before.len == 0) {
            const key = bareKey(line) orelse continue;
            if (current == null) {
                try used.put(out.a, key, {});
            } else if (pending.items.len < 256 and !used.contains(key) and out.matching.starts(key, out.prefix)) {
                try pending.append(out.a, key);
            }
        }
    }
}

/// Accept a YAML anchor/alias in a value position, not in a comment, quoted
/// fragment or URL. Handle the common block and flow collection forms.
fn isNode(before: []const u8) bool {
    const prefix = std.mem.trimEnd(u8, before, " \t");
    if (prefix.len == 0) return true;
    return std.mem.findScalar(u8, ":-[{,", prefix[prefix.len - 1]) != null;
}

const Candidates = struct {
    a: Allocator,
    matching: @import("../matching.zig"),
    prefix: []const u8,
    start: usize,
    end: usize,
    items: std.ArrayList(Completion) = .empty,

    fn add(self: *Candidates, value: []const u8) !void {
        if (value.len == 0 or value.len > 128 or self.items.items.len >= 128 or !self.matching.starts(value, self.prefix)) return;
        for (self.items.items) |existing| if (std.mem.eql(u8, existing.insert, value)) return;
        try self.items.append(self.a, .{ .label = value, .insert = value, .from = self.start, .to = self.end });
    }
};

test "offline TOML values and YAML anchors are bounded and scoped" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config = "enabled = tr";
    const values = try fallback(a, .{ .path = "a.toml", .text = config, .offset = config.len, .revision = 0 });
    try t.expectEqual(1, values.len);
    try t.expectEqualStrings("true", values[0].insert);
    const text = "prev: &bad\n---\n# thing: &bogus\nexample: \"content: &bogus\"\ndefaults: &base\n  port: 2\nservice: *b";
    const aliases = try fallback(a, .{ .path = "a.yml", .text = text, .offset = text.len, .revision = 1 });
    try t.expectEqual(1, aliases.len);
    try t.expectEqualStrings("base", aliases[0].insert);
    try t.expectEqual(text.len - 1, aliases[0].from);
}

test "TOML suggestions stay within sibling tables and avoid duplicates" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { source: []const u8, expected: []const u8 }{
        .{ .source = "[services.dev]\nport = 80\nenabled = true\n[services.prod]\n|\nport = 443", .expected = "enabled" },
        .{ .source = "[[bin]]\nname = \"sample\"\n[[bi|", .expected = "bin" },
        .{ .source = "[[bin]]\nname = \"sample\"\n[[bin]]\nna|", .expected = "name" },
        .{ .source = "[server.dev]\nurl = \"\"\n[ser|", .expected = "server." },
    };
    for (cases) |case| {
        const offset = std.mem.findScalar(u8, case.source, '|').?;
        const list = try fallback(a, .{ .path = "example.toml", .text = case.source, .offset = offset, .revision = 1 });
        errdefer std.debug.print("TOML fixture: {s}\n", .{case.source});
        try t.expectEqual(1, list.len);
        try t.expectEqualStrings(case.expected, list[0].insert);
    }
}
