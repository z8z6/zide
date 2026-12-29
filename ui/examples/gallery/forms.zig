//! A form with a live preview. Values remain in the controls.
const translate = @import("strings.zig").tr;
const sharedText = @import("zide_ui").i18n.shared.tr;
const std = @import("std");
const UI = @import("zide_ui");
const Win = @import("win");
const ui = UI.controls;
const Id = UI.Form.Id;
const rect = ui.rect;
const Fields = @This();

form: UI.Form,
name: Id,
appearance: Id,
palette: Id,
shape: Id,
amplitude: Id,
cycles: Id,
speed: Id,
spread: Id,
animate: Id,
grid: Id,
summary: Id,
phase: f32 = 0,

pub fn init(a: std.mem.Allocator) !Fields {
    var f = try UI.Form.init(a, .{ .height = 34, .gap = 10, .label_width = 92 });
    errdefer f.deinit();
    const name = try f.add("预设名称", .{ .input = .{ .placeholder = "为波形命名", .max_bytes = 96 } }, .{
        .required = true,
        .required_message = "请输入预设名称",
    });
    try f.setText(name, "潮汐  Tidal");
    var fields = Fields{
        .cycles = undefined,
        .speed = undefined,
        .spread = undefined,
        .form = undefined,
        .name = name,
        .appearance = try f.add("界面主题", .{ .segments = .{ .items = &.{ "深色", "浅色" } } }, .{}),
        .palette = try f.add("波形色彩", .{ .select = .{ .items = &.{ "冰川蓝", "薄荷绿", "紫罗兰", "日落橙" } } }, .{}),
        .shape = try f.add("波形", .{ .radio = .{ .items = &.{ "正弦", "三角", "复合" }, .selected = 2 } }, .{}),
        .amplitude = try f.add("振幅", .{ .fader = .{
            .max = 100,
            .step = 1,
            .value = 76,
            .readout = .{ .suffix = "%" },
        } }, .{}),
        .animate = undefined,
        .grid = undefined,
        .summary = undefined,
    };
    const dials = try f.add("波形调节", .{ .panel = .{ .axis = .horizontal, .gap = 8 } }, .{ .height = 74 });
    fields.cycles = try f.tree.append(dials, .fill, .{ .knob = .{ .label = "周期数", .min = 0.5, .max = 8, .step = 0.1, .value = 2.5, .readout = .{ .decimals = 1 } } });
    fields.speed = try f.tree.append(dials, .fill, .{ .knob = .{ .label = "速度", .min = 0.1, .max = 3, .step = 0.05, .value = 1, .readout = .{ .decimals = 2, .suffix = "×" } } });
    fields.spread = try f.tree.append(dials, .fill, .{ .knob = .{ .label = "相位差", .min = 0, .max = 90, .step = 1, .value = 17, .readout = .{ .suffix = "°" } } });
    f.tree.node(f.fields.items[f.fields.items.len - 1].caption).label_for = fields.cycles;
    fields.animate = try f.add("动态预览", .{ .toggle = .{ .checked = true, .label = "循环播放" } }, .{});
    fields.grid = try f.add("辅助线", .{ .checkbox = .{ .checked = true, .label = "显示参考网格" } }, .{});
    fields.summary = try f.add("", .{ .action = .{ .label = "查看预设参数", .icon = .outline, .style = .primary } }, .{});
    fields.form = f;
    return fields;
}

pub fn submit(self: *Fields, app: anytype) !void {
    const form = &self.form;
    if (!form.validate()) return;
    const desk = &app.desk;
    const window = desk.main.window;
    const details = try UI.i18n.format(desk.allocator, @import("strings.zig").catalog.message(.wave_amplitude_cycles_speed_phase_spread), .{
        form.control(self.name).input.value(),                                                               UI.i18n.text(form.control(self.palette).select.current().?),
        UI.i18n.text(form.control(self.shape).radio.current().?),                                            form.control(self.amplitude).fader.value,
        form.control(self.cycles).knob.value,                                                                form.control(self.speed).knob.value,
        form.control(self.spread).knob.value,                                                                if (form.control(self.animate).toggle.checked) translate(.loop_preview) else translate(.still),
        if (form.control(self.grid).checkbox.checked) translate(.grid_visible) else translate(.grid_hidden),
    });
    defer desk.allocator.free(details);
    const host = app.dialogs();
    if (try host.confirm(.{ .title = "预设参数", .detail = details, .accept = "复制参数", .cancel_label = "返回" })) {
        Win.desktop.putText(window, desk.allocator, details) catch {
            app.notifyCaption(true, .could_not_write_to_clipboard);
            return;
        };
        app.notifyCaption(false, .preset_copied);
    }
}

fn preview(self: *Fields, canvas: anytype, box: ui.Rect) !void {
    const c = canvas.clipped(box);
    const colors = c.colors();
    const form = &self.form;
    const ink = switch (form.control(self.palette).select.selected) {
        0 => c.tone(0x6cbaff, 0x1267c9),
        1 => c.tone(0x53e2bf, 0x008569),
        2 => c.tone(0xb89bff, 0x7845c2),
        else => c.tone(0xffb077, 0xc25508),
    };
    const moving = form.control(self.animate).toggle.checked;
    try ui.Surface.frameStyle(c, box, c.style(.card), 6);
    const inner = box.inset(16);
    try c.fittedTitle(rect(inner.x, box.y + 10, inner.width - 82, 23), form.control(self.name).input.value(), 13.4, .strong, colors.ink);
    const right = ui.right(inner);
    try c.fill(rect(right - 65, box.y + 18, 6, 6), if (moving) ink else colors.muted, 3);
    try c.label(rect(right - 52, box.y + 10, 52, 22), if (moving) translate(.playing) else sharedText(.paused), 11.8, colors.sub);
    const plot = rect(inner.x, box.y + 38, inner.width, box.height - 58);
    if (plot.empty()) return;
    if (form.control(self.grid).checkbox.checked) {
        for (1..12) |i| try c.vline(plot.x + plot.width * ui.f(i) / 12, plot.y, plot.height, ui.alpha(ink, 0.12));
        for (1..4) |i| try c.hline(plot.x, plot.y + plot.height * ui.f(i) / 4, plot.width, ui.alpha(ink, 0.12));
    }
    const shape = form.control(self.shape).radio.selected;
    const amplitude = form.control(self.amplitude).fader.fraction();
    const cycles = form.control(self.cycles).knob.value;
    const spread = form.control(self.spread).knob.value * (std.math.pi / 180.0);
    for (0..5) |layer| {
        const data = try c.scratch.alloc(f32, 256);
        const depth = ui.f(4 - layer);
        for (data, 0..) |*y, i| {
            const t = ui.f(i) / ui.f(data.len - 1);
            const angle = (t * cycles - self.phase) * std.math.tau - depth * spread;
            const wave = switch (shape) {
                0 => @sin(angle),
                1 => 1 - @abs(@mod(angle / std.math.pi, 2) - 1) * 2,
                else => 0.68 * @sin(angle) + 0.32 * @cos(3 * angle + self.phase * std.math.tau),
            };
            y.* = 0.5 + wave * amplitude * (0.49 - depth * 0.045);
        }
        try c.plot(plot, .{
            .data = data,
            .color = ui.alpha(ink, if (layer == 4) 1 else 0.43 - depth * 0.08),
            .thickness = if (layer == 4) 1.7 else 1,
            .area = if (layer == 4) 0.07 else 0,
        });
    }
    const progress = UI.components.Progress{ .value = self.phase, .height = 2, .tint = ink };
    try progress.paint(c, rect(inner.x, ui.bottom(box) - 13, inner.width, 6));
}

pub fn paint(self: *Fields, canvas: anytype, area: ui.Rect, dt: f32) !void {
    if (area.empty()) return;
    const c = canvas.clipped(area);
    if (self.form.control(self.animate).toggle.checked) self.phase = @mod(self.phase + dt * self.form.control(self.speed).knob.value / 6, 1);
    const width = @min(588, area.width);
    const x = ui.cx(area) - width / 2;
    const panel_h = std.math.clamp(area.height - 464, 90, 184);
    var y = area.y;
    if (area.height > 270 and width > 130) {
        try self.preview(c, rect(x, y, width, panel_h));
        y += panel_h + 20;
    }
    try self.form.paint(c, rect(x, y, width, @max(1, ui.bottom(area) - y)));
}
