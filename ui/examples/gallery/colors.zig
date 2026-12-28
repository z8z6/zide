//! A stand-alone picker. The gallery chooses how the color is used, and
//! assigns actions to the three hit regions published by the component.
const std = @import("std");
const UI = @import("zide_ui");
const ui = UI.controls;
const Picker = UI.ColorPicker;
const types = @import("types.zig");
const Demo = @This();
const rect = ui.rect;
const initial = 0x779fe9;
const Group = UI.ToggleGroup(types.Action);

picker: Picker = Picker.init(initial),
bounds: ui.Rect = .{},
options: [3]Group.Item = .{
    .{ .action = .{ .preview = .letters }, .selected = true },
    .{ .action = .{ .preview = .outline } },
    .{ .action = .{ .preview = .tones }, .selected = true },
},

pub fn group(self: *Demo) Group {
    return .{ .items = &self.options, .mode = .multiple };
}

pub fn activate(self: *Demo, part: Picker.Part) void {
    if (part == .hex) self.picker.begin();
}
pub fn drag(self: *Demo, part: Picker.Part, p: ui.Point) void {
    _ = self.picker.drag(part, self.bounds, p);
}
pub fn reset(self: *Demo) void {
    self.picker.set(initial);
}
pub fn paint(self: *Demo, canvas: types.Canvas, area: ui.Rect) !void {
    const c = canvas.clipped(area);
    const p = c.colors();
    const wide = area.width >= 650;
    const w = if (wide) @min(@floor(area.width * 0.6), 550) else area.width;
    const h = std.math.clamp(area.height - (if (wide) @as(f32, 0) else 98), 174, 408);
    const panel = rect(area.x, area.y, w, h);
    try ui.Surface.frameStyle(c, panel, c.style(.card), 6);
    const margin = @min(18, w * 0.05);
    self.bounds = rect(panel.x + margin, panel.y + margin, w - margin * 2, h - margin * 2);
    const controls = Picker.layout(self.bounds);
    var focus: ?Picker.Part = null;
    for (std.meta.tags(Picker.Part)) |part| {
        const action = types.Action{ .picker = part };
        const tip = switch (part) {
            .field => c.tr("饱和度和亮度"),
            .hue => c.tr("色相"),
            .hex => c.tr("十六进制颜色"),
        };
        _ = try c.protectedHit(controls.bounds(part), action, tip);
        if (std.meta.eql(c.controls.pressed, @as(?types.Action, action)) or std.meta.eql(c.controls.keyboard, @as(?types.Action, action))) focus = part;
    }
    try self.picker.paint(c, self.bounds, focus);
    const preview = if (wide) rect(ui.right(panel) + 16, panel.y, @min(380, area.width - w - 16), h) else rect(panel.x, ui.bottom(panel) + 12, w, area.height - h - 12);
    if (preview.height < 48) return;
    try ui.Surface.frameStyle(c, preview, c.style(.card), 6);
    const x = preview.x + 14;
    const top = preview.y + 11;
    const size = preview.width - 28;
    try c.strong(rect(x, top, size - 76, 27), c.tr("实时预览"), 13, p.ink);
    try c.textButton(rect(ui.right(preview) - 86, top, 72, 27), .reset_picker, .{ .label = c.tr("重置"), .icon = .undo });
    const value = ui.rgb(self.picker.value());
    const toggles = self.group();
    const tall = preview.height > 170;
    if (tall) {
        self.options[0].label = c.tr("文字");
        self.options[1].label = c.tr("描边");
        self.options[2].label = c.tr("色阶");
        try toggles.paint(c, rect(x, top + 38, size, 31));
    }
    const tones = !tall or toggles.selected(.{ .preview = .tones });
    if (preview.height > 129) {
        const first = top + @as(f32, if (tall) 81 else 41);
        const demo = rect(x, first, size, ui.bottom(preview) - first - @as(f32, if (tones) 54 else 15));
        try c.fill(demo, value, 6);
        const text = if (0.2126 * value[0] + 0.7152 * value[1] + 0.0722 * value[2] > 0.57) ui.rgb(0x111215) else ui.rgb(0xffffff);
        if (toggles.selected(.{ .preview = .outline })) try c.outline(demo.inset(7), ui.alpha(text, 0.55));
        if (toggles.selected(.{ .preview = .letters })) try c.text(demo, .{ .value = "Aa", .size = @min(44, demo.height * 0.6), .centered = true, .face = .strong, .color = text });
    }
    if (!tones) return;
    const step = size / 9;
    for (0..9) |i| {
        const x0 = x + ui.f(i) * step;
        const target = if (i < 4) ui.rgb(0xffffff) else ui.rgb(0x101014);
        try c.fill(rect(x0, ui.bottom(preview) - 44, step - 2, 29), ui.mix(value, target, @abs(ui.f(i) - 4) * 0.19), 3);
    }
}
