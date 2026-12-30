//! All strings in this view borrow static text or the current frame's scratch.
const std = @import("std");
const ui = @import("controls.zig");
const Memory = @import("../memory.zig");
const tr = @import("../messages.zig").tr;
const rect = ui.rect;
const f = ui.f;
const Rect = ui.Rect;
const Color = ui.Color;
const debug_audit = @import("builtin").mode == .debug;

fn title(id: Memory.Domain) []const u8 {
    return switch (id) {
        .permanent => tr(.mem_permanent),
        .frame => tr(.mem_frame),
        .workspace => tr(.workspace),
        .document => tr(.mem_document),
        .scratch => tr(.mem_scratch),
        .cache => tr(.mem_cache),
        .background => tr(.mem_background),
        .gpu => tr(.mem_device),
    };
}

fn scope(id: Memory.Domain) []const u8 {
    return switch (id) {
        .permanent => tr(.mem_permanent_tip),
        .frame => tr(.mem_frame_tip),
        .workspace => tr(.mem_workspace_tip),
        .document => tr(.mem_document_tip),
        .scratch => tr(.mem_scratch_tip),
        .cache => tr(.mem_cache_tip),
        .background => tr(.mem_background_tip),
        .gpu => tr(.mem_device_tip),
    };
}

fn bytes(c: anytype, size: usize) ![]const u8 {
    if (size == 0) return "0 B";
    if (size < 1024) return c.format("{d} B", .{size});
    if (size < 1024 * 1024) return c.format("{d:.1} KiB", .{f(size) / 1024});
    if (size < 1024 * 1024 * 1024) return c.format("{d:.1} MiB", .{f(size) / 1048576});
    return c.format("{d:.2} GiB", .{f(size) / 1073741824});
}

fn number(c: anytype, b: Rect, text: []const u8, color: Color) !void {
    try c.text(b, .{ .value = text, .face = .code, .size = 11.6, .color = color, .right = true });
}

const Field = enum {
    live,
    peak,
    limit,
    allocs,
    growths,
    reuse,
    denied,
    audit,

    fn label(self: Field) []const u8 {
        return switch (self) {
            .live => tr(.mem_active),
            .peak => tr(.mem_peak),
            .limit => tr(.mem_budget),
            .allocs => tr(.mem_allocations),
            .growths => tr(.mem_growths),
            .reuse => tr(.mem_reuse),
            .denied => tr(.mem_denied),
            .audit => if (debug_audit) tr(.mem_audit) else tr(.mem_samples),
        };
    }
    fn value(self: Field, c: anytype, s: Memory.Stats) ![]const u8 {
        return switch (self) {
            .live => bytes(c, s.live),
            .peak => bytes(c, s.peak),
            .limit => bytes(c, s.limit),
            .allocs => c.format("{d}", .{s.allocations}),
            .growths => c.format("{d}", .{s.growths}),
            .reuse => if (s.reusePercent()) |pct| c.format("{d:.1}%", .{pct}) else "—",
            .denied => c.format("{d}", .{s.denied}),
            .audit => c.format("{d}", .{if (debug_audit) s.violations else s.samples}),
        };
    }
    fn ink(self: Field, c: anytype, s: Memory.Stats) Color {
        const colors = c.colors();
        return switch (self) {
            .live => colors.ink,
            .reuse => if (s.samples != 0) colors.aqua else colors.muted,
            .denied => if (s.denied != 0) colors.red else colors.muted,
            .audit => if (debug_audit and s.violations != 0) colors.gold else colors.muted,
            else => colors.sub,
        };
    }
};
const fields = std.enums.values(Field);

fn budget(c: anytype, b: Rect, id: Memory.Domain, s: Memory.Stats) !void {
    const colors = c.colors();
    const ratio = f(s.live) / f(@max(s.limit, 1));
    const tint = if (ratio >= 0.9) colors.red else if (ratio >= 0.75) colors.gold else if (id == .gpu) colors.lilac else colors.sky;
    try c.fill(b, colors.edge, 1);
    if (s.live != 0) try c.fill(rect(b.x, b.y, @max(2, b.width * ratio), b.height), tint, 1);
    if (s.peak > s.live) try c.vline(b.x + (b.width - 1) * f(s.peak) / f(@max(s.limit, 1)), b.y - 1, b.height + 2, colors.muted);
}

fn line(c: anytype, b: Rect, id: ?Memory.Domain, sample: ?Memory.Stats) !void {
    if (c.clip.empty()) return;
    const colors = c.colors();
    const name_width = std.math.clamp(b.width * 0.19, 130, 240);
    const step = (b.width - name_width - 16) / f(fields.len);
    if (id) |domain| {
        try c.strong(rect(b.x + 14, b.y + 1, name_width - 23, b.height - 9), title(domain), 12, colors.ink);
        try budget(c, rect(b.x + 14, ui.bottom(b) - 7, name_width - 25, 2), domain, sample.?);
    } else {
        try c.label(rect(b.x + 14, b.y, name_width, b.height), tr(.mem_module), 11.6, colors.muted);
    }
    for (fields, 0..) |field, i| {
        const cell = rect(b.x + name_width + f(i) * step, b.y, step - 2, b.height);
        if (sample) |s| {
            try number(c, cell, try field.value(c, s), field.ink(c, s));
        } else {
            try c.text(cell, .{ .value = field.label(), .right = true, .size = 11.2, .color = colors.muted });
        }
    }
}

fn compact(c: anytype, b: Rect, id: Memory.Domain, s: Memory.Stats, columns: usize) !void {
    if (c.clip.empty()) return;
    const colors = c.colors();
    const pad: f32 = 12;
    const step = (b.width - 2 * pad + 6) / f(columns);
    try c.strong(rect(b.x + pad, b.y + 3, b.width - 2 * pad, 22), title(id), 12.4, colors.ink);
    try budget(c, rect(b.x + pad, b.y + 26, b.width - 2 * pad, 2), id, s);
    for (fields, 0..) |field, i| {
        const x = b.x + pad + f(i % columns) * step;
        const y = b.y + 32 + f(i / columns) * 20;
        const w = step - 6;
        const cell = rect(x, y, w, 20);
        try c.fittedTitle(rect(x, y, @max(0, w - 69), 20), field.label(), 10.9, .ui, colors.muted);
        try number(c, cell, try field.value(c, s), field.ink(c, s));
    }
}

pub fn paint(c: anytype, b: Rect, snapshot: *const Memory.Snapshot, scroll: *usize, inspect: ?@TypeOf(c).ActionType) !void {
    const colors = c.colors();
    var total: usize = 0;
    for (Memory.domains) |id| {
        if (id != .gpu) total +|= snapshot.get(id).live;
    }
    // CPU and Vulkan can refer to the same host-visible pages.
    const summary_h: f32 = if (b.width >= 337) 34 else 54;
    const summary_w = if (b.width >= 337) b.width * 0.5 else b.width;
    for ([_][]const u8{ tr(.mem_managed), tr(.mem_device) }, [_]usize{ total, snapshot.get(.gpu).live }, 0..) |label, n, i| {
        const x = b.x + if (b.width >= 337) f(i) * summary_w else 0;
        const y = b.y + if (b.width >= 337) @as(f32, 0) else f(i) * 26;
        const cell = rect(x + 13, y, summary_w - 27, @min(34, summary_h / (if (b.width >= 337) @as(f32, 1) else 2)));
        if (inspect) |action| _ = try c.hit(cell, action, if (i == 0) tr(.mem_managed_tip) else tr(.mem_device_tip));
        try c.fittedTitle(rect(cell.x, y, @max(0, cell.width - 74), cell.height), label, 11.8, .ui, colors.sub);
        try number(c, cell, try bytes(c, n), if (i == 0) colors.sky else colors.lilac);
    }
    try c.hline(b.x, b.y + summary_h - 1, b.width, colors.line);
    const wide = b.width >= 816;
    const columns: usize = if (b.width >= 602) 4 else if (b.width >= 298) 2 else 1;
    const row_h: f32 = if (wide) 38 else 38 + f(fields.len / columns) * 20;
    const header_h: f32 = if (wide) 25 else 0;
    if (wide) try line(c, rect(b.x, b.y + summary_h, b.width, header_h), null, null);
    const view = rect(b.x, b.y + summary_h + header_h, b.width, b.height - summary_h - header_h);
    if (view.empty()) return;
    const cells = c.clipped(view);
    const height = row_h * f(Memory.domains.len);
    const extra = @max(0, height - view.height);
    scroll.* = @min(scroll.*, ui.index(@ceil(extra / 16)));
    const offset = @min(f(scroll.*) * 16, extra);
    for (Memory.domains, 0..) |id, index| {
        const row = rect(view.x, view.y - offset + f(index) * row_h, b.width, row_h);
        const section = cells.clipped(row);
        if (section.clip.empty()) continue;
        const s = snapshot.get(id);
        if (section.clip.contains(c.controls.pointer)) {
            if (c.list_hover) try section.fill(row, ui.alpha(colors.ink, 0.045), 0);
            if (inspect) |action| {
                const caption = if (s.samples == 0) scope(id) else try c.formatText(@import("../i18n.zig").shared.message(.mem_reuse_tip), .{ scope(id), s.reused, s.samples });
                const tip = if (debug_audit and s.last_address != 0) try c.format("{s}\n{s}   0x{x}", .{ caption, tr(.mem_audit), s.last_address }) else caption;
                _ = try section.hit(row, action, tip);
            }
        }
        if (wide) try line(section, row, id, s) else try compact(section, row, id, s, columns);
        try section.hline(b.x + 12, ui.bottom(row) - 1, b.width - 24, colors.line);
    }
    if (extra > 0) {
        const scale = view.height / height;
        try cells.fill(rect(ui.right(b) - 5, view.y + offset * scale, 4, view.height * scale), cells.scrollThumb(0, false), 2);
    }
}
