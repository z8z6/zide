//! Line annotations for the selected LLDB frame. Only read names returned
//! by the adapter. Source text is never sent to an expression evaluator.
const std = @import("std");
const Doc = @import("../../editor/document.zig");
const syntax = @import("../../editor/syntax.zig");
const Session = @import("../../debugger/session.zig");
const Variable = Session.model.Variable;
const Workspace = @import("../../editor/workspace.zig");
const ui = @import("../interface.zig");
const Values = @This();
const eql = std.mem.eql;

// Store a small independent copy. A resume can release the adapter's frame
// arena before the next paint, and an edit can reallocate the source text.
const Entry = struct {
    label: [64]u8 = undefined,
    label_len: usize,
    data: [96]u8 = undefined,
    data_len: usize,

    pub fn name(self: *const Entry) []const u8 {
        return self.label[0..self.label_len];
    }
    pub fn value(self: *const Entry) []const u8 {
        return self.data[0..self.data_len];
    }
};

epoch: ?u64 = null,
uid: u64 = 0,
revision: u64 = 0,
variables: usize = 0,
row: usize = 0,
items: [6]Entry = undefined,
len: usize = 0,
requested: [4]i64 = undefined,
requests: usize = 0,

pub fn line(self: *const Values, session: *const Session, doc: *const Doc, row: usize) []const Entry {
    if (session.state != .paused or self.epoch != session.epoch or self.uid != doc.uid or
        self.revision != doc.revision or self.row != row) return &.{};
    return self.items[0..self.len];
}

/// Use only the remaining space on the last visual row. These annotations
/// never participate in source layout, hit testing, selection or copying.
pub fn paint(self: *const Values, c: ui.Canvas, room: ui.Rect, size: f32, session: *const Session, doc: *const Doc, row: usize) !bool {
    if (room.empty() or room.x < c.clip.x) return false;
    const font = c.font(.editor, size);
    const gap = @ceil(size * 1.3);
    var x = room.x;
    var shown = false;
    for (self.line(session, doc, row)) |*item| {
        const label = try c.format("{s} = ", .{item.name()});
        const width = @ceil(font.width(label));
        const available = ui.right(room) - x - width - 2;
        if (available < font.width("…")) continue;
        const value = try font.fit(c.scratch, item.value(), @min(available, size * 18));
        if (value.len == 0 or eql(u8, value, "…")) continue;
        if (shown) try c.vline(x - gap * 0.5, room.y + (room.height - size) / 2, size, ui.alpha(c.colors().sub, 0.40));
        try c.text(ui.rect(x, room.y, width + 1, room.height), .{
            .value = label,
            .face = .editor,
            .size = size,
            .color = c.tone(0xbeb8a6, 0x685c46),
        });
        x += width;
        const used = @ceil(font.width(value));
        try c.text(ui.rect(x, room.y, used + 2, room.height), .{
            .value = value,
            .face = .editor,
            .size = size,
            .color = c.tone(0x8adccd, 0x006358),
        });
        x += used + gap;
        shown = true;
    }
    return shown;
}

/// Called from the debugger poll, never from painting. Fetch a bounded
/// number of directly accessed members without expanding the variables UI.
pub fn update(self: *Values, session: *Session, ws: *Workspace) !void {
    if (self.epoch != session.epoch) self.* = .{ .epoch = session.epoch };
    if (session.state != .paused or session.scopes.len == 0) return;
    const frame = session.frame() orelse return;
    if (!frame.source.valid()) return;
    const doc = &ws.tabs.items[ws.findTab(frame.source.file) orelse return];
    const row = frame.source.line - 1;
    if (row >= doc.lineCount()) return;
    if (self.uid == doc.uid and self.revision == doc.revision and self.variables == session.variable_count) return;
    try doc.index.update(doc);
    self.uid = doc.uid;
    self.revision = doc.revision;
    self.variables = session.variable_count;
    self.row = row;
    const first = self.requests;
    self.collect(doc, row, session.scopes);
    for (self.requested[first..self.requests]) |ref| {
        const parent = Variable.find(session.scopes, ref) orelse continue;
        try session.loadChildren(parent);
    }
}

fn named(nodes: []const Variable, name: []const u8) ?*const Variable {
    for (nodes) |*node| if (eql(u8, node.name, name)) return node;
    return null;
}
fn lookup(scopes: []const Variable, name: []const u8) ?*const Variable {
    var fallback: ?*const Variable = null;
    for (scopes) |scope| {
        if (scope.registers) continue;
        const variable = named(scope.children orelse continue, name) orelse continue;
        if (std.ascii.eqlIgnoreCase(scope.name, "Locals")) return variable;
        if (fallback == null) fallback = variable;
    }
    return fallback;
}
fn request(self: *Values, node: *const Variable) void {
    if (node.ref <= 0 or node.loading or self.requests == self.requested.len) return;
    if (std.mem.findScalar(i64, self.requested[0..self.requests], node.ref) != null) return;
    self.requested[self.requests] = node.ref;
    self.requests += 1;
}

fn collect(self: *Values, doc: *const Doc, row: usize, scopes: []const Variable) void {
    self.len = 0;
    const source = doc.line(row);
    var lexer = syntax.Lexer.forLine(doc.index.lang, doc, row, doc.index.mini.items[row].state);
    var previous: ?syntax.Token = null;
    var budget: usize = 160;
    while (lexer.next()) |token| {
        if (self.len == self.items.len or budget == 0) break;
        budget -= 1;
        defer previous = token;
        const name = source[token.start..token.end];
        switch (token.kind) {
            .normal, .type_name => {},
            .keyword, .special => if (!eql(u8, name, "this") and !eql(u8, name, "self")) continue,
            else => continue,
        }
        if (previous) |prev| {
            // The new local on a declaration line can still contain
            // uninitialized stack memory at a pre-instruction breakpoint.
            const before = source[prev.start..prev.end];
            if (prev.kind == .type_name or eql(u8, before, "const") or eql(u8, before, "let") or
                eql(u8, before, "var") or eql(u8, before, "auto") or eql(u8, before, ".")) continue;
        }
        if (std.mem.endsWith(u8, std.mem.trimEnd(u8, source[0..token.start], " \t"), "->")) continue;
        const root = lookup(scopes, name) orelse continue;
        // Resolve obj.field and obj->field from the variable tree. Never
        // substitute a similarly named local for an inaccessible member.
        const tail = std.mem.trimStart(u8, source[token.end..], " \t");
        const skip: usize = if (std.mem.startsWith(u8, tail, "->")) 2 else if (std.mem.startsWith(u8, tail, ".")) 1 else 0;
        if (skip != 0) {
            const field = std.mem.trimStart(u8, tail[skip..], " \t");
            var n: usize = 0;
            while (n < field.len and syntax.Lexer.ident(field[n])) n += 1;
            if (n == 0 or std.mem.startsWith(u8, std.mem.trimStart(u8, field[n..], " \t"), "(")) continue;
            const children = root.children orelse {
                self.request(root);
                continue;
            };
            const child = named(children, field[0..n]) orelse continue;
            self.add(source[token.start .. source.len - field.len + n], child.value);
        } else self.add(name, root.value);
    }
}

fn add(self: *Values, name: []const u8, raw: []const u8) void {
    if (self.len == self.items.len) return;
    const value = std.mem.trim(u8, raw, " \r\n\t");
    if (value.len == 0 or eql(u8, value, "<optimized out>") or eql(u8, value, "<unavailable>")) return;
    for (self.items[0..self.len]) |*item| if (eql(u8, item.name(), name)) return;
    const entry = &self.items[self.len];
    if (name.len == 0 or name.len > entry.label.len) return;
    entry.label_len = name.len;
    @memcpy(entry.label[0..name.len], name);
    const ellipsis = "…";
    var end = @min(value.len, entry.data.len);
    if (end < value.len) {
        end -= ellipsis.len;
        while (end != 0 and value[end] & 0xc0 == 0x80) end -= 1;
        @memcpy(entry.data[end..][0..ellipsis.len], ellipsis);
    }
    for (value[0..end], 0..) |byte, i| entry.data[i] = if (std.ascii.isControl(byte)) ' ' else byte;
    entry.data_len = if (end == value.len) end else end + ellipsis.len;
    self.len += 1;
}

test "paused values use local scope, resolve fields once and ignore comments, literals and new bindings" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "mix.zig",
        \\const left = scaled - self.pan + scaled + self.pan; // hidden
        \\log("scaled", hidden); // self.pan
        \\const x = self.level(scaled);
    );
    defer doc.deinit();
    try doc.index.update(&doc);
    var regs = [_]Variable{.{ .name = "hidden", .value = "RAX" }};
    var globals = [_]Variable{.{ .name = "scaled", .value = "9" }};
    var fields = [_]Variable{.{ .name = "pan", .value = "2" }};
    var locals = [_]Variable{
        .{ .name = "left", .value = "garbage" },
        .{ .name = "scaled", .value = "21" },
        .{ .name = "self", .ref = 123 },
        .{ .name = "pan", .value = "400" },
    };
    const scopes = [_]Variable{
        .{ .name = "Registers", .registers = true, .children = &regs },
        .{ .name = "Globals", .children = &globals },
        .{ .name = "Locals", .children = &locals },
    };
    var v: Values = .{};
    v.collect(&doc, 0, &scopes);
    try t.expectEqual(1, v.len);
    try t.expectEqualStrings("scaled", v.items[0].name());
    try t.expectEqualStrings("21", v.items[0].value());
    try t.expectEqualSlices(i64, &.{123}, v.requested[0..v.requests]);
    locals[2].children = &fields;
    v.collect(&doc, 0, &scopes);
    try t.expectEqual(2, v.len);
    try t.expectEqualStrings("self.pan", v.items[1].name());
    try t.expectEqualStrings("2", v.items[1].value());
    v.collect(&doc, 1, &scopes);
    try t.expectEqual(0, v.len);
    v.collect(&doc, 2, &scopes);
    try t.expectEqual(1, v.len);
    try t.expectEqualStrings("scaled", v.items[0].name());
    try t.expect(!locals[2].open);
}

test "inline values are bound to a paused frame, document, line and source revision" {
    const t = std.testing;
    var ws: Workspace = .{ .allocator = t.allocator, .io = t.io };
    defer ws.deinit();
    try ws.adopt(try Doc.init(t.allocator, "E:\\work\\a.zig", "return a;\n"));
    try ws.adopt(try Doc.init(t.allocator, "E:\\work\\b.zig", "return a;\n"));
    var session = Session.init(t.allocator, t.io, undefined);
    defer session.deinit();
    session.state = .paused;
    session.frames = &.{.{ .id = 10, .name = "get", .source = .{ .file = "e:/work/a.zig", .line = 1 }, .pc = null }};
    var locals = [_]Variable{.{ .name = "a", .value = "6" }};
    var scopes = [_]Variable{.{ .name = "Locals", .children = &locals }};
    session.scopes = &scopes;
    session.variable_count = 2;
    var v: Values = .{};
    try v.update(&session, &ws);
    const doc = &ws.tabs.items[0];
    try t.expectEqual(1, v.line(&session, doc, 0).len);
    try t.expectEqual(0, v.line(&session, doc, 1).len);
    try t.expectEqual(0, v.line(&session, ws.doc(), 0).len);
    session.state = .running;
    try t.expectEqual(0, v.line(&session, doc, 0).len);
    session.state = .paused;
    session.epoch += 1;
    try t.expectEqual(0, v.line(&session, doc, 0).len);
    locals[0].value = "25";
    try v.update(&session, &ws);
    try t.expectEqualStrings("25", v.line(&session, doc, 0)[0].value());
    try doc.insert(" ");
    try t.expectEqual(0, v.line(&session, doc, 0).len);
}

test "C++ fields respect object scope even when a local has the same name" {
    const t = std.testing;
    var doc = try Doc.init(t.allocator, "mix.cpp",
        \\int sum = this->count + Input + missing-> count; /* ignored
        \\   Input */ return count;
    );
    defer doc.deinit();
    try doc.index.update(&doc);
    var fields = [_]Variable{.{ .name = "count", .value = "8" }};
    var locals = [_]Variable{
        .{ .name = "this", .ref = 2, .children = &fields },
        .{ .name = "Input", .value = "21" },
        .{ .name = "count", .value = "3" },
        .{ .name = "sum", .value = "uninitialized" },
    };
    const scopes = [_]Variable{.{ .name = "Locals", .children = &locals }};
    var v: Values = .{};
    v.collect(&doc, 0, &scopes);
    try t.expectEqual(2, v.len);
    try t.expectEqualStrings("this->count", v.items[0].name());
    try t.expectEqualStrings("8", v.items[0].value());
    try t.expectEqualStrings("Input", v.items[1].name());
    v.collect(&doc, 1, &scopes);
    try t.expectEqual(1, v.len);
    try t.expectEqualStrings("count", v.items[0].name());
    try t.expectEqualStrings("3", v.items[0].value());
}

test "inline values fit a single UTF-8 line and omit unavailable results" {
    const t = std.testing;
    var v: Values = .{};
    v.add("x", "<optimized out>");
    v.add("y", "<unavailable>");
    v.add("z", "  ");
    try t.expectEqual(0, v.len);
    v.add("名", "  春\n秋\t ");
    try t.expectEqualStrings("春 秋", v.items[0].value());
    const long = @as([92]u8, @splat('a')) ++ "世界";
    v.add("text", long);
    try t.expect(std.unicode.utf8ValidateSlice(v.items[1].value()));
    try t.expect(std.mem.endsWith(u8, v.items[1].value(), "…"));
}
