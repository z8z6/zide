//! Shared commands for the hex editor and the docked file-layout view.
const std = @import("std");
const api = @import("win").api;
const ui = @import("../interface.zig");
const Model = @import("../../editor/binary/model.zig");
const draw = @import("draw.zig");
pub const InstructionSpan = @import("../../editor/binary/disassembly.zig").Span;
const rect = ui.rect;
const f = ui.f;

pub const Area = enum { grid, list, graph };
/// Each hit captures its own track. The hex editor and the visualization
/// can have different widths and can even live in separate native windows.
pub const Track = struct {
    x: f32,
    width: f32,

    pub fn position(self: Track, pos: usize, len: usize) f32 {
        if (len <= 1 or self.width <= 1) return self.x;
        const last = len - 1;
        return self.x + @round((self.width - 1) * f(@min(pos, last)) / f(last));
    }

    pub fn offset(self: Track, x: f32, len: usize) usize {
        if (len <= 1 or self.width <= 1) return 0;
        const last = len - 1;
        const t = std.math.clamp(@as(f64, x - self.x) / (self.width - 1), 0, 1);
        return @intFromFloat(@round(t * @as(f64, @floatFromInt(last))));
    }

    pub fn click(self: Track, model: *const Model, x: f32) ?Action {
        if (model.bytes.len == 0 or @abs(x - self.position(model.cursor, model.bytes.len)) <= 3) return null;
        const pos = self.offset(x, model.bytes.len);
        if (model.info.sectionAt(pos)) |i| return .{ .section = i };
        return .{ .byte = pos };
    }
};

pub const Action = union(enum) {
    scrub: Track,
    byte: usize,
    sample: u8,
    section: usize,
    program: usize,
    directory: usize,
    library: usize,
    members: usize,
    symbol: usize,
    record: usize,
    query,
    clear_query,
    all_symbols,
    scope: ?Model.Links.Symbol.Role,
    code: usize,
    toggle_list: bool,
    scroll: Area,
    go,
    confirm,
    cancel,
    next_change,
};

pub fn action(value: Action) ui.Action {
    return .{ .binary = value };
}

pub fn activate(model: *Model, value: Action) void {
    switch (value) {
        .byte => |offset| model.jump(offset),
        .sample => |byte| model.nextSample(byte),
        .section => |index| model.selectSection(index),
        .program => |index| {
            if (index >= model.info.programs.items.len) return;
            const p = &model.info.programs.items[index];
            if (model.info.programCode(p)) |offset| model.jumpCode(offset) else model.jump(p.target());
        },
        .directory => |index| if (index < model.info.directories.items.len) model.jump(model.info.directories.items[index].target()),
        .library => |index| if (model.links.valid and index < model.links.libraries.items.len) model.jump(model.links.libraries.items[index].target),
        .record => |index| model.jump(index),
        .code => |offset| model.jumpCode(offset),
        .symbol => |index| {
            if (!model.links.valid or index >= model.links.symbols.items.len) return;
            const sym = &model.links.symbols.items[index];
            if (sym.codeOffset(&model.info)) |offset| model.jumpCode(offset) else model.jump(sym.destination(&model.info));
        },
        .query, .clear_query => model.cancelInput(),
        .members, .all_symbols, .scope => {},
        .scroll, .scrub => {},
        .toggle_list => |show| {
            model.cancelInput();
            model.show_list = show;
            model.list.reveal = true;
        },
        .go => {
            model.cancelInput();
            model.go = 0;
        },
        .confirm => {
            const len = model.go orelse return;
            if (model.invalid_offset) return;
            const offset = std.fmt.parseInt(usize, model.digits[0..len], 16) catch {
                model.invalid_offset = true;
                return;
            };
            if (offset < model.bytes.len) model.jump(offset) else model.invalid_offset = true;
        },
        .cancel => model.cancelInput(),
        .next_change => {
            if (!model.dirty()) return;
            const next = model.cursor + 1;
            if (std.mem.findDiff(u8, model.original[next..], model.bytes[next..])) |diff| {
                model.jump(next + diff);
            } else if (std.mem.findDiff(u8, model.original[0..next], model.bytes[0..next])) |diff| {
                model.jump(diff);
            }
        },
    }
}

pub fn opensCode(model: *const Model, value: Action) bool {
    switch (value) {
        .section => |i| if (i >= model.info.sections.items.len or !model.info.sections.items[i].executable) return false,
        .program => |i| if (i >= model.info.programs.items.len or model.info.programCode(&model.info.programs.items[i]) == null) return false,
        .symbol => |i| {
            if (!model.links.valid or i >= model.links.symbols.items.len) return false;
            const s = &model.links.symbols.items[i];
            return s.codeOffset(&model.info) == model.cursor;
        },
        .code => {},
        else => return false,
    }
    return model.info.codeAt(model.cursor) != null;
}

pub fn input(model: *Model, codepoint: u21) !void {
    if (codepoint > 127) return;
    const b: u8 = @intCast(codepoint);
    if (model.go) |len| {
        if (len == 1 and model.digits[0] == '0' and std.ascii.toLower(b) == 'x') {
            model.go = 0;
        } else if (std.ascii.isHex(b)) {
            if (len == model.digits.len) {
                model.invalid_offset = true;
                return;
            }
            model.digits[len] = std.ascii.toUpper(b);
            model.go = len + 1;
            model.invalid_offset = false;
        }
        return;
    }
    if (model.read_only) return;
    const n = std.fmt.charToDigit(b, 16) catch return;
    try model.enterHex(@intCast(n));
}

pub fn key(model: *Model, code: u16, ctrl: bool) bool {
    if (ctrl and code == 'G') {
        activate(model, .go);
        return true;
    }
    if (model.go) |len| {
        switch (code) {
            api.VK_ESCAPE => model.cancelInput(),
            api.VK_BACK => {
                model.go = len -| 1;
                model.invalid_offset = false;
            },
            api.VK_RETURN => activate(model, .confirm),
            else => {},
        }
        return !ctrl;
    }
    if (model.read_only and (code == api.VK_DELETE or code == api.VK_BACK)) return true;
    const pos = model.cursor;
    const cols = model.columns;
    const page = cols * @max(1, model.grid.visible -| 1);
    switch (code) {
        api.VK_LEFT => model.jump(pos -| 1),
        api.VK_RIGHT => model.jump(pos + 1),
        api.VK_UP => model.jump(pos -| cols),
        api.VK_DOWN => model.jump(pos + cols),
        api.VK_PRIOR => model.jump(pos -| page),
        api.VK_NEXT => model.jump(pos + page),
        api.VK_HOME => model.jump(if (ctrl) 0 else pos - pos % cols),
        api.VK_END => model.jump(if (ctrl) model.bytes.len else pos - pos % cols + cols - 1),
        api.VK_BACK => if (model.pending != null) model.cancelInput() else model.jump(pos -| 1),
        api.VK_ESCAPE => if (model.pending != null) model.cancelInput() else return false,
        else => return false,
    }
    return true;
}

fn window(model: *Model, area: Area) *Model.Window {
    return switch (area) {
        .grid => &model.grid,
        .list => &model.list,
        .graph => &model.graph,
    };
}

fn rows(model: *const Model, area: Area) usize {
    return switch (area) {
        .grid => (model.bytes.len + model.columns - 1) / model.columns,
        .list => model.info.sections.items.len,
        .graph => model.graph_count orelse model.info.sections.items.len,
    };
}

fn bounds(w: *const Model.Window) ui.Rect {
    return rect(w.x, w.y, w.width, w.height);
}

pub fn wheel(model: *Model, p: ui.Point, delta: f32) void {
    const area: Area = if (bounds(&model.list).contains(p)) .list else if (bounds(&model.grid).contains(p)) .grid else if (bounds(&model.graph).contains(p)) .graph else .grid;
    wheelArea(model, area, delta);
}

pub fn wheelArea(model: *Model, area: Area, delta: f32) void {
    const w = window(model, area);
    w.remainder += delta * 3;
    const steps = ui.index(@abs(w.remainder));
    if (steps == 0) return;
    w.first = if (w.remainder < 0) w.first -| steps else @min(w.first + steps, rows(model, area) -| w.visible);
    w.remainder -= @trunc(w.remainder);
    w.reveal = false;
}

fn thumb(w: *const Model.Window, total: usize) ui.Rect {
    const h = @min(w.height, @max(22, w.height * f(w.visible) / f(@max(1, total))));
    const top = (w.height - h) * f(w.first) / f(@max(1, total -| w.visible));
    return rect(w.x + w.width - 10, w.y + top, 10, h);
}

pub fn scroll(model: *Model, value: Action, p: ui.Point, press: bool) void {
    if (value != .scroll) return;
    const w = window(model, value.scroll);
    const total = rows(model, value.scroll);
    const t = thumb(w, total);
    if (press) w.grab = if (t.contains(p)) p.y - t.y else t.height / 2;
    const ratio = std.math.clamp((p.y - w.y - w.grab) / @max(1, w.height - t.height), 0, 1);
    const last = total -| w.visible;
    w.first = @min(last, ui.index(@round(ratio * f(last))));
    w.reveal = false;
}

pub fn begin(model: *Model, area: Area, b: ui.Rect, row_height: f32) *Model.Window {
    const w = window(model, area);
    w.x = b.x;
    w.y = b.y;
    w.height = b.height;
    w.width = b.width;
    w.visible = @max(1, ui.index(b.height / row_height));
    if (w.reveal) {
        const target: ?usize = if (area == .grid) model.cursor / model.columns else if (area == .graph and model.graph_count != null) null else model.selected_section;
        if (target) |i| {
            // A long jump should expose bytes following the target. A single
            // step across either edge should scroll by only one row.
            if (i + 1 < w.first or i > w.first + w.visible) {
                w.first = i -| (w.visible / 4);
            } else if (i < w.first) {
                w.first = i;
            } else if (i >= w.first + w.visible) {
                w.first = i + 1 - w.visible;
            }
        }
        w.reveal = false;
    }
    w.first = @min(w.first, rows(model, area) -| w.visible);
    return w;
}

pub fn scrollbar(model: *Model, area: Area, c: ui.Canvas) !void {
    const w = window(model, area);
    const total = rows(model, area);
    if (total <= w.visible) return;
    const a = action(.{ .scroll = area });
    const t = thumb(w, total);
    const heat = try c.protectedHit(rect(t.x, w.y, t.width, w.height), a, "");
    try c.fill(t.inset(2), c.scrollThumb(heat, a.same(c.controls.pressed)), 3);
}

/// A workspace preview has an independent width and must not consume a
/// pending reveal, change the active column count or move the real viewport.
pub fn paint(model: *Model, c: ui.Canvas, b: ui.Rect, font_size: f32, span: ?InstructionSpan, show_info: bool) !void {
    var preview = model.*;
    try draw.editor(if (c.interactive) model else &preview, c.clipped(b), b, font_size, span, show_info);
}

pub fn visualize(model: *Model, c: ui.Canvas, b: ui.Rect, show_info: bool) !void {
    var preview = model.*;
    try draw.graph(if (c.interactive) model else &preview, c.clipped(b), b, show_info);
}

pub fn distribution(model: *Model, c: ui.Canvas, b: ui.Rect, show_info: bool) !void {
    if (b.empty()) return;
    const state = if (c.interactive) try model.scanDistribution(1024 * 1024) else model.distribution orelse return;
    try @import("distribution.zig").paint(model, state, c.clipped(b), b, show_info);
}

test "binary input jumps in file coordinates and protects read-only tabs" {
    const t = std.testing;
    var m = try Model.init(t.allocator, "0123456789abcdef");
    defer m.deinit();
    try t.expect(key(&m, 'G', true));
    for ("0xF") |ch| try input(&m, ch);
    try t.expect(key(&m, api.VK_RETURN, false));
    try t.expectEqual(15, m.cursor);
    try input(&m, '7');
    try t.expect(!m.dirty());
    try t.expect(key(&m, api.VK_ESCAPE, false));
    try input(&m, 'F');
    try input(&m, 'e');
    try t.expectEqual(0xfe, m.bytes[15]);
    try t.expectEqual(15, m.cursor);
    activate(&m, .go);
    for ("10") |ch| try input(&m, ch);
    activate(&m, .confirm);
    try t.expect(m.invalid_offset and m.cursor == 15);
    try t.expect(key(&m, api.VK_BACK, false));
    activate(&m, .confirm);
    try t.expectEqual(1, m.cursor);
    activate(&m, .next_change);
    try t.expectEqual(15, m.cursor);
    m.undo(false);
    m.read_only = true;
    try input(&m, '0');
    try input(&m, '1');
    try t.expectEqual(null, m.pending);
    try t.expectError(error.AccessDenied, m.setByte(0, 'a'));
    try t.expectError(error.AccessDenied, m.save(t.io, "unused", false));
    try t.expect(key(&m, api.VK_HOME, true));
    try t.expectEqual(0, m.cursor);
    activate(&m, .go);
    try input(&m, 'b');
    try t.expect(key(&m, api.VK_RETURN, false));
    try t.expectEqual(11, m.cursor);
    try t.expect(!m.dirty());
}

test "binary canvas keeps both views independent, hit tests bytes and members, scrolls and reflows" {
    const t = std.testing;
    var scratch = std.heap.ArenaAllocator.init(t.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var controls = ui.Controls{ .allocator = a };
    var list = @import("zide_ui").Draw.List{ .allocator = a };
    var c = ui.Canvas{ .time = 0, .scale = 1, .controls = &controls, .list = &list, .scratch = a, .clip = rect(0, 0, 1450, 600) };
    var ar: std.ArrayList(u8) = .empty;
    try ar.appendSlice(a, "!<arch>\n");
    for (0..60) |_| {
        var header: [60]u8 = undefined;
        _ = try std.fmt.bufPrint(&header, "{s:<16}{s:<32}{d:<10}" ++ std.coff.archive_end_of_header, .{ "member.o/", "", 4 });
        try ar.appendSlice(a, &header);
        try ar.appendSlice(a, "test");
    }
    var m = try Model.init(t.allocator, ar.items);
    defer m.deinit();
    try paint(&m, c, rect(0, 0, 1000, 440), 14, null, false);
    try visualize(&m, c, rect(1000, 0, 450, 440), false);
    try t.expectEqual(16, m.columns);
    try t.expect(m.list.width > 0 and m.graph.width > 0 and m.grid.width > 0);
    var cells: usize = 0;
    var member_rows: usize = 0;
    for (controls.hits.items) |hit| {
        if (hit.action != .binary) continue;
        const value = hit.action.binary;
        if (value == .byte and value.byte == 2) {
            const center = ui.Point{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) };
            try t.expectEqual(value, controls.hit(center).?.action.binary);
            cells += 1;
        } else if (value == .section and value.section == 2) {
            activate(&m, value);
            member_rows += 1;
        }
    }
    try t.expectEqual(2, cells);
    try t.expect(member_rows >= 2);
    try t.expectEqual(196, m.cursor);
    wheel(&m, .{ .x = 1120, .y = 200 }, 1);
    try t.expectEqual(3, m.graph.first);
    try t.expectEqual(0, m.grid.first);
    wheel(&m, .{ .x = 500, .y = 240 }, 1);
    try t.expectEqual(3, m.grid.first);
    scroll(&m, .{ .scroll = .grid }, .{ .x = 995, .y = 550 }, true);
    try t.expectEqual((m.bytes.len + 15) / 16 - m.grid.visible, m.grid.first);
    m.jump(0x700);
    try paint(&m, c, rect(0, 0, 1000, 440), 14, null, false);
    try t.expect(m.grid.first < m.cursor / m.columns);
    try t.expect(m.cursor / m.columns + 1 < m.grid.first + m.grid.visible);
    try m.setByte(196, 0xff);
    c.interactive = false;
    try paint(&m, c, rect(0, 0, 230, 200), 15, null, true);
    try t.expectEqual(16, m.columns);
    try t.expect(m.grid.reveal);
    c.interactive = true;
    list.theme = .light;
    activate(&m, .go);
    try paint(&m, c, rect(0, 0, 315, 360), 15, null, true);
    try t.expect(m.columns < 16 and m.columns >= 1);
    try t.expect(m.grid.first <= m.cursor / m.columns);
    try paint(&m, c, rect(0, 0, 73, 82), 26, null, false);
    try visualize(&m, c, rect(0, 0, 80, 60), true);
}

test "binary distribution charts all 256 bins and locates a sample without editing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var controls = ui.Controls{ .allocator = a };
    var list = @import("zide_ui").Draw.List{ .allocator = a };
    var c = ui.Canvas{ .time = 0, .scale = 1, .controls = &controls, .list = &list, .scratch = a, .clip = rect(0, 0, 710, 560) };
    var m = try Model.init(t.allocator, "AabcAA\x00\xff");
    defer m.deinit();
    c.interactive = false;
    try distribution(&m, c, c.clip, false);
    try t.expectEqual(null, m.distribution);
    c.interactive = true;
    try distribution(&m, c, c.clip, false);
    try t.expect(!m.distributionPending());
    var bins: [256]bool = @splat(false);
    for (controls.hits.items) |hit| {
        if (hit.action != .binary or hit.action.binary != .sample) continue;
        bins[hit.action.binary.sample] = true;
    }
    try t.expect(std.mem.allEqual(bool, &bins, true));
    activate(&m, .{ .sample = 'A' });
    try t.expectEqual(4, m.cursor);
    activate(&m, .{ .sample = 255 });
    try t.expectEqual(7, m.cursor);
    try t.expect(!m.dirty());
    controls.hover = action(.{ .sample = 0 });
    try distribution(&m, c, rect(0, 0, 226, 194), true);
    try distribution(&m, c, rect(0, 0, 68, 37), false);
}

test "binary large-file statistics advance one chunk per interactive frame" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var controls = ui.Controls{ .allocator = a };
    var list = @import("zide_ui").Draw.List{ .allocator = a };
    var c = ui.Canvas{ .time = 0, .scale = 1, .controls = &controls, .list = &list, .scratch = a, .clip = rect(0, 0, 390, 340) };
    const raw = try a.alloc(u8, 1024 * 1024 + 3);
    @memset(raw, 0xaa);
    var m = try Model.initOwned(a, raw);
    defer m.deinit();
    try distribution(&m, c, c.clip, false);
    try t.expect(m.distributionPending());
    const state = m.distribution.?;
    try t.expectEqual(1024 * 1024, state.scanned);
    c.interactive = false;
    try distribution(&m, c, c.clip, false);
    try t.expectEqual(1024 * 1024, state.scanned);
    try m.setByte(0, 0x11);
    try m.setByte(raw.len - 1, 0x22);
    c.interactive = true;
    try distribution(&m, c, c.clip, false);
    try t.expect(!m.distributionPending());
    try t.expectEqual(raw.len - 2, state.counts[0xaa]);
    try t.expectEqual(1, state.counts[0x11]);
    try t.expectEqual(1, state.counts[0x22]);
}

test "section track reaches both byte boundaries and respects its local origin" {
    const t = std.testing;
    const track = Track{ .x = 51.25, .width = 101 };
    try t.expectEqual(0, track.offset(-16, 301));
    try t.expectEqual(150, track.offset(101.25, 301));
    try t.expectEqual(300, track.offset(230, 301));
    try t.expectEqual(0, track.offset(88, 0));
    try t.expectEqual(0, track.offset(155, 1));
    try t.expectEqual(0, (Track{ .x = 50, .width = 1 }).offset(90, 65536));
    const n = 128 * 1024 * 1024;
    try t.expectEqual(n - 1, track.offset(track.position(n - 1, n), n));
    for (0..101) |x| try t.expectEqual(track.x + f(x), track.position(track.offset(track.x + f(x), n), n));
}
