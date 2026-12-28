const ui = @import("controls.zig");
const State = @import("state.zig");
const theme = @import("../theme.zig");

pub const Style = enum { normal, primary, danger, subtle };
label: []const u8,
style: Style = .normal,
appearance: ?@import("../draw_list.zig").ButtonStyle = null,
icon: ?ui.Icon = null,

pub fn role(self: @This()) ui.Appearance.Role {
    return switch (self.style) {
        .primary => .primary_button,
        .danger => .danger_button,
        .normal, .subtle => .button,
    };
}

pub fn paint(self: @This(), canvas: anytype, r: ui.Rect, state: State) !void {
    if (r.empty()) return;
    const c = canvas.clipped(r);
    var view = c.appearance();
    if (self.appearance) |value| view.button_style = value;
    const style = view.resolve(self.role(), state);
    const top = try ui.Keycap.surface(canvas, r, .{
        .profile = .button,
        .travel = 1.6,
        .appearance = self.appearance,
        .resolved = style,
        .quiet = self.style == .subtle,
    }, state);
    const ink = style.color;
    const size = style.font_size orelse 12.6;
    const font = c.font(.ui, size);
    const pad: f32 = if (self.icon != null) 21 else 0;
    const text = try font.fit(c.scratch, c.tr(self.label), r.width - pad - 8);
    if (self.icon) |icon| {
        const x = if (text.len > 0) ui.cx(r) - (pad + font.width(text)) * 0.5 else ui.cx(r) - 8;
        // Raised primary caps are dark in both themes. On colored caps
        // keep the label's foreground if the accent would be hard to see.
        const tint = if (state.disabled or self.style == .danger or theme.IconGroup.of(icon) == .neutral)
            ink
        else if (self.style == .primary) primary: {
            const accent = theme.Theme.dark.iconColor(icon);
            break :primary if (theme.contrast(accent, style.background) >= 3) accent else ink;
        } else c.list.theme.iconColor(icon);
        try c.icon(ui.rect(x, top.y, 16, top.height), icon, 15, tint);
    }
    if (text.len != 0) try c.center(ui.rect(top.x + pad, top.y, top.width - pad, top.height), text, size, ink);
}
