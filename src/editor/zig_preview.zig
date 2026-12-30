//! Merge compile-time declarations with server inlays without modifying the
//! server's page cache. All offsets, including Alt previews, are source bytes.
const std = @import("std");
const Doc = @import("document.zig");
const Hints = @import("inlay_hints.zig");
const Sample = @import("zig_reflection.zig").Sample;
const columns = @import("zide_ui").columns;
const Preview = @This();
const Str = []const u8;
const A = std.mem.Allocator;

const Result = struct {
    raw: Str = "",
    value: Str = "",
    ty: Str = "",
    retry: u64 = 0,
    attempts: u8 = 0,

    pub fn short(self: Result) Str {
        if (std.mem.startsWith(u8, self.value, ".{ .")) {
            const tag = self.value[3..];
            if (std.mem.find(u8, tag, " = ")) |end| return tag[0..end];
        }
        return self.value;
    }
};

enabled: bool = false,
dirty: bool = false,
projected: Hints = .{},
source_generation: u64 = 0,
structure_generation: u64 = 0,
results: std.AutoHashMapUnmanaged(usize, Result) = .empty,

fn clear(self: *Preview, a: A) void {
    var it = self.results.valueIterator();
    while (it.next()) |result| a.free(result.raw);
    self.results.clearRetainingCapacity();
}

pub fn deinit(self: *Preview, a: A) void {
    self.clear(a);
    self.results.deinit(a);
    self.projected.deinit(a);
}

/// Keep the projected positions in step with ordinary hints. The next
/// structural publication reconciles the labels with the newly parsed AST.
pub fn edited(self: *Preview, doc: *const Doc, previous: u64, edit: @import("edit.zig")) void {
    if (self.projected.revision == null) return;
    self.clear(doc.allocator);
    self.projected.edited(doc, previous, edit);
}

pub const Evaluation = struct {
    start: usize,
    end: usize,
    value: Str,
    sample: ?*const Sample = null,
    raw: Str = "",
    is_type: bool = false,

    // Never show half of a variant or a broken UTF-8 sequence. Prefer
    // complete alternatives and a count when the expression is short.
    pub fn fit(self: Evaluation, buf: []u8, cells: usize) Str {
        if (columns.width(self.value, 0) <= cells) return self.value;
        if (self.sample) |s| {
            const prefix: Str = if (s.example_line != null) "≈ " else "";
            const first = s.values.items[0];
            if (s.values.items.len > 1) {
                const short = std.fmt.bufPrint(buf, "{s}{s} +{d}{s}", .{ prefix, first, s.values.items.len - 1, if (s.more) "…" else "" }) catch return "…";
                if (columns.width(short, 0) <= cells) return short;
            }
        }
        const n = columns.offsetAt(self.value, cells -| 1);
        return std.fmt.bufPrint(buf, "{s}…", .{self.value[0..n]}) catch "…";
    }
};

pub fn get(self: *const Preview, doc: *const Doc, row: usize) ?Evaluation {
    if (!self.enabled or self.projected.revision != doc.revision or doc.index.revision != doc.revision) return null;
    return self.resolve(doc, row);
}

fn resolve(self: *const Preview, doc: *const Doc, row: usize) ?Evaluation {
    if (doc.index.zig_notes.reflection.get(row)) |sample| return .{ .start = sample.start, .end = sample.end, .value = sample.summary, .sample = sample };
    const item = self.results.get(row) orelse return null;
    if (item.value.len == 0 or row >= doc.index.zig_notes.lines.items.len) return null;
    const note = doc.index.zig_notes.lines.items[row];
    return .{ .start = note.expr_start, .end = note.expr_end, .value = item.short(), .raw = item.raw, .is_type = std.mem.eql(u8, item.ty, "type") };
}

pub fn next(self: *const Preview, doc: *const Doc, first: usize, last: usize, now: u64) ?usize {
    if (!self.enabled or self.projected.revision != doc.revision) return null;
    const lines = doc.index.zig_notes.lines.items;
    var row = first;
    while (row <= last and row < lines.len) : (row += 1) {
        const note = lines[row];
        if (note.expr_end == 0 or doc.index.folds.hidden(row)) continue;
        if (doc.index.zig_notes.reflection.get(row) != null) continue;
        if (self.results.get(row)) |old| {
            if (old.value.len != 0 or old.attempts >= 3 or old.retry > now) continue;
        } else if (self.results.count() >= 512) continue;
        return note.start;
    }
    return null;
}

// Only the initializer in a matching declaration is a result. A hover
// containing only "comptime_int" or the original source is not an evaluation.
fn parse(raw: Str, name: Str, expr: Str) ?Result {
    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |line| {
        const s = std.mem.trim(u8, line, " \r\t");
        if (s.len == 0 or std.mem.startsWith(u8, s, "\x60\x60\x60")) continue;
        if (!std.mem.startsWith(u8, s, "const ")) return null;
        const tail = s[6..];
        if (!std.mem.startsWith(u8, tail, name) or tail.len <= name.len or tail[name.len] != ':') return null;
        const rest = tail[name.len + 1 ..];
        const split = std.mem.find(u8, rest, " = ") orelse return null;
        const ty = std.mem.trim(u8, rest[0..split], " ");
        const value = std.mem.trim(u8, rest[split + 3 ..], " ;");
        if (ty.len == 0 or std.mem.eql(u8, ty, "unknown") or value.len == 0 or std.mem.eql(u8, value, "unknown") or std.mem.eql(u8, value, expr)) return null;
        return .{ .raw = raw, .ty = ty, .value = value };
    }
    return null;
}

pub fn store(self: *Preview, doc: *const Doc, offset: usize, raw: Str, now: u64) !void {
    if (self.projected.revision != doc.revision or offset >= doc.text().len) return;
    const row = doc.rowAt(offset);
    const note = doc.index.zig_notes.at(doc, row) orelse return;
    if (note.start != offset or note.expr_end == 0) return;
    const entry = try self.results.getOrPut(doc.allocator, row);
    if (!entry.found_existing) entry.value_ptr.* = .{};
    const result = entry.value_ptr;
    if (result.value.len != 0) return;
    result.attempts +|= 1;
    result.retry = now + 1000;
    const copy = try doc.allocator.dupe(u8, raw);
    result.* = parse(copy, doc.text()[note.start..note.end], doc.text()[note.expr_start..note.expr_end]) orelse {
        doc.allocator.free(copy);
        return;
    };
    self.dirty = true;
}

pub fn update(self: *Preview, doc: *const Doc) !void {
    const out = &self.projected;
    if (!self.enabled or doc.index.lang != .zig or doc.index.revision != doc.revision or
        doc.index.zig_notes.lines.items.len == 0)
    {
        if (out.revision != null) {
            self.clear(doc.allocator);
            out.clear();
        }
        return;
    }
    const raw = &doc.inlay_hints;
    if (out.revision != doc.revision) {
        self.clear(doc.allocator);
    } else if (!self.dirty and self.source_generation == raw.generation and
        self.structure_generation == doc.index.structure_generation) return;
    out.items.clearRetainingCapacity();
    out.revision = null;
    const a = doc.allocator;
    var pending = raw.active(doc.revision);
    for (doc.index.zig_notes.lines.items, 0..) |base, row| {
        if (base.end <= base.start) continue;
        const note = doc.index.zig_notes.at(doc, row) orelse continue;
        const result = self.resolve(doc, row);
        if (note.phase != .compile and result == null) continue;
        const byte = note.end - doc.startOf(row);
        while (pending.len != 0 and (pending[0].row < row or (pending[0].row == row and pending[0].byte < byte))) {
            try out.items.append(a, pending[0]);
            pending = pending[1..];
        }
        var label: Str = "";
        if (pending.len != 0 and pending[0].row == row and pending[0].byte == byte and pending[0].kind == .type_hint) {
            label = pending[0].text();
            pending = pending[1..];
        }
        var item = Hints.Item{ .row = row, .byte = byte, .column = doc.tabs.width(doc.line(row)[0..byte], 0), .cells = 3, .len = 0, .kind = .type_hint, .zig_note = true };
        if (note.kind == .type_value or std.mem.eql(u8, label, ": type")) label = "";
        var buf: [256]u8 = undefined;
        if (result) |res| hint: {
            const prefix = if (std.mem.eql(u8, label, ": comptime_int") or std.mem.eql(u8, label, ": comptime_float")) "" else label;
            if (res.sample) |sample| if (sample.values.items.len > 1) {
                label = std.fmt.bufPrint(&buf, "{s}{s}×{d}{s}", .{ prefix, if (prefix.len == 0) "" else "  ", sample.values.items.len, if (sample.more) "+" else "" }) catch prefix;
                break :hint;
            };
            var short: [128]u8 = undefined;
            const value = res.fit(&short, 16);
            label = std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ prefix, if (prefix.len == 0) "" else " = ", value }) catch res.value;
        }
        var len = @min(26, label.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(label[0..len])) len -= 1;
        @memcpy(item.label[0..len], label[0..len]);
        if (len < label.len) {
            @memcpy(item.label[len..][0..3], "…");
            len += 3;
        }
        item.len = @intCast(len);
        item.cells += (columns.width(item.text(), 0) * 4 + 4) / 5;
        try out.items.append(a, item);
    }
    try out.items.appendSlice(a, pending);
    out.generation = (out.generation +% 1) | (1 << 63);
    out.revision = doc.revision;
    self.source_generation = raw.generation;
    self.structure_generation = doc.index.structure_generation;
    self.dirty = false;
}

test "reflection merges computed results at names and leaves runtime locals alone" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "test.zig", "const T = @TypeOf(@as(u32, 1));\nconst sz = @sizeOf(T);\nfn foo(n:u32) void {\n const x = n;\n}");
    defer doc.deinit();
    doc.zig_preview.enabled = true;
    try doc.reflow(50);
    const p = &doc.zig_preview;
    try p.store(&doc, p.next(&doc, 0, 1, 0).?, "\x60\x60\x60zig\nconst T: type = u32\n\x60\x60\x60", 0);
    try p.store(&doc, p.next(&doc, 0, 1, 0).?, "const sz: comptime_int = 4", 0);
    try doc.reflow(50);
    const items = doc.visualHints().active(doc.revision);
    try t.expectEqual(2, items.len);
    try t.expectEqual(7, items[0].byte);
    try t.expectEqualStrings("u32", items[0].text());
    try t.expectEqualStrings("4", items[1].text());
    try t.expect(parse("const sz: comptime_int", "sz", "@sizeOf(T)") == null);
    try t.expect(parse("const sz: comptime_int = 4", "s", "@sizeOf(T)") == null);
    try t.expectEqualStrings(".int", parse("const i: Type = .{ .int = .{ .bits = 32 } }", "i", "@typeInfo(T)").?.short());
}
