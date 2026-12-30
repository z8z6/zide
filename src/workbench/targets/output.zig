//! Each workspace has a single output panel with three independent jobs.
//! A new invocation replaces only its own channel, even if another is live.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Info = @import("../panel_info.zig");
const Job = @import("../../editor/build_job.zig");
const Scroll = @import("../panel_scroll.zig");
const Output = @This();
const Axis = @FieldType(ui.Action, "output_scroll");
const rect = ui.rect;
const f = ui.f;
const right = ui.right;
const row_height = 22;
const size = 12.6;

build: Job,
tests: Job,
run: Job,
tab: Job.Tab = .build,
vertical: Scroll = .{},
horizontal: Scroll = .{ .horizontal = true },

pub fn init(a: std.mem.Allocator, io: std.Io) Output {
    const idle = Job{ .allocator = @import("zide_ui").Memory.select(a, .background), .io = io };
    return .{ .build = idle, .tests = idle, .run = idle };
}
pub fn deinit(self: *Output) void {
    self.build.deinit();
    self.tests.deinit();
    self.run.deinit();
}
pub fn get(self: *Output, tab: Job.Tab) *Job {
    return switch (tab) {
        .build => &self.build,
        .tests => &self.tests,
        .run => &self.run,
    };
}
pub fn current(self: *Output) *Job {
    return self.get(self.tab);
}
pub fn busy(self: *const Output) bool {
    return self.build.future != null or self.tests.future != null or self.run.future != null;
}

pub fn wheel(self: *Output, delta: f32, horizontal: bool) void {
    const job = self.current();
    if (job.lines.items.len == 0) return;
    if (horizontal) {
        job.offset_x = std.math.clamp(job.offset_x + delta * 54, 0, self.horizontal.excess);
    } else {
        const count = @max(1, ui.index(@abs(delta) * 3));
        if (delta < 0) job.scroll -|= count else job.scroll += count;
        job.follow = false;
    }
}
pub fn scrollTo(self: *Output, axis: Axis, p: ui.Point, press: bool) void {
    const bar = if (axis == .horizontal) &self.horizontal else &self.vertical;
    if (press) bar.press(p) else bar.drag(p);
    const job = self.current();
    if (axis == .horizontal) {
        job.offset_x = bar.offset;
    } else {
        job.scroll = ui.index(@round(bar.offset / row_height));
        job.follow = bar.offset >= bar.excess;
    }
}

pub fn paint(self: *Output, canvas: ui.Canvas, b: ui.Rect, ws: *const @import("../../editor/workspace.zig"), show_info: bool) !void {
    if (b.empty()) return;
    const job = self.current();
    const c = canvas.clipped(b);
    const colors = c.colors();
    const h: f32 = 29;
    try c.coat(rect(b.x, b.y, b.width, h), colors.bar, 0, 0.65);
    const running = job.future != null;
    const count = job.lines.items.len;
    const controls: f32 = 34 + @as(f32, if (running) 28 else 0) + @as(f32, if (count != 0) 28 else 0);
    const has_info = job.title.len != 0 or job.success != null or job.cancelled or running;
    const trailing = controls + @as(f32, if (has_info) 28 else 0);
    const width = @min(192, @max(0, b.width - trailing - 13));
    const tabs = rect(b.x + 6, b.y + 3, width, h - 6);
    if (width >= 72) try c.segments(tabs, &.{
        .{ .action = .{ .output_tab = .build }, .label = if (width >= 130) translate(.build) else "", .icon = .hammer, .tip = translate(.build_output) },
        .{ .action = .{ .output_tab = .tests }, .label = if (width >= 130) translate(.tests) else "", .icon = .flask, .tip = translate(.test_output) },
        .{ .action = .{ .output_tab = .run }, .label = if (width >= 130) translate(.run) else "", .icon = .play_outline, .tip = translate(.run_output) },
    }, @backingInt(self.tab));
    const area = Info.split(rect(b.x, b.y + h, b.width, b.height - h), has_info and show_info);
    if (has_info) try Info.button(c, rect(right(b) - trailing + 2, b.y + 3, 24, 23), .output, show_info, if (job.success == false and !job.cancelled) translate(.task_failed) else null);
    if (area.info) |r| {
        const state = if (running) translate(.executing) else if (job.cancelled) translate(.stopped) else if (job.success) |ok| if (ok) translate(.task_completed) else translate(.task_failed) else "";
        try Info.line(c, r, state, job.title);
    }
    if (running) try c.flatTool(rect(right(b) - controls + 2, b.y + 3, 24, 23), .cmd(.stop_task), .stop, translate(.stop_this_task), false);
    if (count != 0) try c.flatTool(rect(right(b) - 60, b.y + 3, 24, 23), .copy_output, .copy, translate(.copy_all_output), false);
    try c.flatTool(rect(right(b) - 32, b.y + 3, 24, 23), .cmd(.clear_output), .clear_list, translate(.clear_output), false);
    if (running and !c.controls.reduce_motion) try c.material(rect(b.x, b.y + h - 2, b.width, 8), colors.accent, 0, .filament, 2);

    if (count == 0) {
        try c.icon(rect(b.x + 16, area.body.y + 13, 20, 24), .log, 15, c.list.theme.iconColor(.log));
        return c.label(rect(b.x + 45, area.body.y + 13, b.width - 61, 24), if (running) translate(.waiting_for_output) else switch (self.tab) {
            .build => translate(.no_build_output),
            .tests => translate(.no_tests_have_run_yet),
            .run => translate(.no_target_has_run_yet),
        }, 12.7, colors.sub);
    }

    const text_width = @max(1, b.width - 34);
    const extent = f(job.longest) * c.font(.code, size).width("M") + 2;
    const rows = rect(b.x, area.body.y + 5, b.width, area.body.height - 5 - @as(f32, if (extent > text_width) 11 else 0));
    if (rows.empty()) return;
    const page = @max(1, ui.index(rows.height / row_height));
    const last = count -| page;
    const first = if (job.follow) last else @min(job.scroll, last);
    const left = @min(job.offset_x, @max(0, extent - text_width));
    if (c.interactive) {
        job.scroll = first;
        job.follow = first == last;
        job.offset_x = left;
        self.vertical.offset = f(first) * row_height;
        self.horizontal.offset = left;
    }
    _ = try self.vertical.begin(c, .{ .output_scroll = .vertical }, rows, rows.height + f(last) * row_height);
    _ = try self.horizontal.begin(c, .{ .output_scroll = .horizontal }, rect(b.x + 18, ui.bottom(b) - 11, text_width, 10), extent);

    const content = c.clipped(rows);
    const text = content.clipped(rect(b.x + 18, rows.y, text_width, rows.height));
    var highlight = content.listHighlight(@src(), .{ .id = @backingInt(self.tab), .radius = 2 });
    for (first..@min(count, first + page + 1)) |i| {
        const y = rows.y + f(i - first) * row_height;
        if (y >= ui.bottom(rows)) break;
        const row = job.lines.items[i];
        const failed = std.ascii.findIgnoreCase(row, "error:") != null or (i + 1 == count and job.success == false and !job.cancelled);
        const source = job.diagnostics.at(ws, i);
        if (source != null) {
            _ = try content.listItem(&highlight, rect(b.x + 8, y, b.width - 20, row_height), .{ .jump_output = i }, translate(.go_to_the_problem));
        }
        const tint = if (source) |issue| switch (issue.severity) {
            .err => colors.red,
            .warning => colors.gold,
            .info => colors.sky,
        } else if (failed) colors.red else if (i + 1 == count and job.success == true) colors.success else if (std.mem.startsWith(u8, row, "$ ")) colors.sky else colors.sub;
        try text.code(rect(b.x + 18 - left, y, text_width + left, row_height), row, size, tint);
    }
    try highlight.paint();
}
