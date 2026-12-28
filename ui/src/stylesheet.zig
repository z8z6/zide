const std = @import("std");
const Parser = @import("zss/parser.zig");
const Context = @import("components/context.zig");
const widget = @import("components/widget.zig");
const layout = @import("layout.zig");
const draw = @import("draw_list.zig");

pub const Target = struct { name: []const u8, id: Context.Id };
pub const Diagnostic = Parser.Diagnostic;

const A = draw.Appearance;
const WidgetRule = struct {
    style: widget.Style = .{},
    parent: ?usize = null,
    parent_offset: usize = 0,
};

/// Commit both layout and component styles as a single transaction. Neither
/// compiled rules nor widget properties borrow memory from the source.
pub fn apply(ui: *Context, targets: []const Target, source: []const u8, diagnostic: *Diagnostic) !void {
    var parser = Parser{ .source = source, .diagnostic = diagnostic };
    const rules = try ui.allocator.alloc(WidgetRule, targets.len);
    defer ui.allocator.free(rules);
    @memset(rules, .{});
    var sheet: A.Sheet = .{};
    errdefer sheet.deinit(ui.allocator);
    while (try parser.nextSelector()) |selector| {
        if (selector.kind == .role) {
            try parseRole(ui.allocator, &sheet, &parser, selector);
            continue;
        }
        const name = selector.name;
        const index = findTarget(targets, name.text) orelse return parser.failAt(name.offset, "unknown widget ID");
        const kind = ui.widgetKind(targets[index].id);
        while (try parser.nextDeclaration()) |declaration| {
            if (std.mem.eql(u8, declaration.name.text, "extends")) {
                const v = declaration.value;
                if (v.text[0] != '#') return parser.failAt(v.offset, "expected a widget ID (#name)");
                const base = findTarget(targets, v.text[1..]) orelse return parser.failAt(v.offset, "unknown base widget");
                if (kind != ui.widgetKind(targets[base].id)) return parser.failAt(v.offset, "base widget must have the same kind");
                rules[index].parent = base;
                rules[index].parent_offset = v.offset;
            } else try assign(&parser, &rules[index].style, kind, declaration);
        }
    }
    // Resolve forward references without placing a user-sized chain on the stack.
    for (rules) |*rule| {
        var next = rule.parent;
        var remaining = rules.len;
        while (next) |index| : (next = rules[index].parent) {
            if (remaining == 0) return parser.failAt(rule.parent_offset, "cyclic widget inheritance");
            remaining -= 1;
            rule.style.inheritMissing(&rules[index].style);
        }
    }
    for (targets, rules) |target, *rule| ui.setStyle(target.id, rule.style);
    ui.sheet.deinit(ui.allocator);
    ui.sheet = sheet;
}

/// Parse a component-only theme for a host that has no retained Context.
pub fn compile(allocator: std.mem.Allocator, source: []const u8, diagnostic: *Diagnostic) !A.Sheet {
    var parser = Parser{ .source = source, .diagnostic = diagnostic };
    var sheet: A.Sheet = .{};
    errdefer sheet.deinit(allocator);
    while (try parser.nextSelector()) |selector| {
        if (selector.kind != .role) return parser.failAt(selector.name.offset, "widget IDs require a retained context");
        try parseRole(allocator, &sheet, &parser, selector);
    }
    return sheet;
}

fn enumValue(comptime T: type, token: []const u8) ?T {
    var name: [64]u8 = undefined;
    if (token.len > name.len) return null;
    for (token, 0..) |ch, i| name[i] = if (ch == '-') '_' else ch;
    return std.meta.stringToEnum(T, name[0..token.len]);
}

fn parseRole(allocator: std.mem.Allocator, sheet: *A.Sheet, parser: *Parser, selector: Parser.Selector) !void {
    if (std.mem.eql(u8, selector.name.text, "palette")) return parsePalette(sheet, parser, selector);
    const role = enumValue(A.Role, selector.name.text) orelse return parser.failAt(selector.name.offset, "unknown component role");
    const entry = &sheet.entries[@backingInt(role)];
    var rule = A.Rule{ .role = role, .patch = .{} };
    if (selector.preset) |v| rule.preset = enumValue(A.RenderStyle, v.text) orelse return parser.failAt(v.offset, "unknown render style");
    if (selector.state) |v| rule.when = enumValue(A.When, v.text) orelse return parser.failAt(v.offset, "unknown component state");
    while (try parser.nextDeclaration()) |declaration| {
        const name = declaration.name;
        const v = declaration.value;
        if (std.mem.eql(u8, name.text, "extends")) {
            if (selector.preset != null or selector.state != null) return parser.failAt(name.offset, "extends belongs on the base role");
            if (v.text[0] != '@') return parser.failAt(v.offset, "expected a component role (@name)");
            const parent = enumValue(A.Role, v.text[1..]) orelse return parser.failAt(v.offset, "unknown base role");
            var ancestor: ?A.Role = parent;
            while (ancestor) |current| : (ancestor = sheet.entries[@backingInt(current)].parent) {
                if (current == role) return parser.failAt(v.offset, "cyclic component inheritance");
            }
            entry.parent = parent;
            continue;
        }
        const info = @typeInfo(A.Patch).@"struct";
        var known = false;
        inline for (info.field_names, info.field_types) |field, Field| {
            if (std.mem.eql(u8, name.text, field)) {
                known = true;
                @field(rule.patch, field) = try parseProperty(field, @typeInfo(Field).optional.child, parser, v);
            }
        }
        if (!known) return parser.failAt(name.offset, "unknown component property");
        if (rule.patch.material) |finish| switch (finish) {
            .flat, .matte, .satin, .metal, .lit => {},
            .mica, .mica_alt => if (role != .chrome) return parser.failAt(v.offset, "mica is reserved for window chrome"),
            else => return parser.failAt(v.offset, "material is not a component finish"),
        };
    }
    // Stable source order within a priority. State beats base, then a
    // preset-specific declaration beats a general one for that state.
    var pos = entry.rules.items.len;
    while (pos > 0 and priority(&entry.rules.items[pos - 1]) > priority(&rule)) pos -= 1;
    try entry.rules.insert(allocator, pos, rule);
    sheet.active = true;
}

/// Material presets share the same palette. Resolve names and variants
/// once on load, so a light/dark switch only indexes two immutable values.
fn parsePalette(sheet: *A.Sheet, parser: *Parser, selector: Parser.Selector) !void {
    if (selector.preset != null or selector.state != null) return parser.failAt(selector.name.offset, "palette does not accept a preset or state");
    const theme = @import("theme.zig");
    if (sheet.palettes == null) sheet.palettes = .{ theme.Theme.dark.colors().*, theme.Theme.light.colors().* };
    const palettes = &sheet.palettes.?;
    sheet.active = true;
    while (try parser.nextDeclaration()) |declaration| {
        const name = declaration.name;
        const light = std.mem.endsWith(u8, name.text, "-light");
        const token = if (light) name.text[0 .. name.text.len - "-light".len] else name.text;
        const key = enumValue(std.meta.FieldEnum(theme.Palette), token) orelse return parser.failAt(name.offset, "unknown palette color");
        const value = try parseProperty("color", draw.Color, parser, declaration.value);
        switch (key) {
            inline else => |k| {
                if (!light) @field(palettes[0], @tagName(k)) = value;
                @field(palettes[1], @tagName(k)) = value;
            },
        }
    }
}

fn priority(rule: *const A.Rule) usize {
    return @as(usize, @backingInt(rule.when)) * 2 + @as(usize, @intFromBool(rule.preset != null));
}

fn findTarget(targets: []const Target, name: []const u8) ?usize {
    for (targets, 0..) |target, index| {
        if (std.mem.eql(u8, target.name, name)) return index;
    }
    return null;
}

fn assign(parser: *Parser, style: *widget.Style, kind: std.meta.Tag(widget.Kind), declaration: Parser.Declaration) !void {
    const info = @typeInfo(widget.Style).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        if (std.mem.eql(u8, declaration.name.text, name)) {
            const panel_only = comptime std.mem.eql(u8, name, "direction") or std.mem.eql(u8, name, "gap");
            const label_inapplicable = comptime std.mem.eql(u8, name, "padding") or
                std.mem.eql(u8, name, "background") or std.mem.eql(u8, name, "background-light") or
                std.mem.eql(u8, name, "border-radius") or
                std.mem.eql(u8, name, "intensity") or std.mem.eql(u8, name, "material");
            if ((panel_only and kind != .panel) or (label_inapplicable and kind == .label)) {
                return parser.failAt(declaration.name.offset, "property does not apply to this widget");
            }
            @field(style, name) = try parseProperty(name, @typeInfo(Field).optional.child, parser, declaration.value);
            return;
        }
    }
    return parser.failAt(declaration.name.offset, "unknown style property");
}

fn parseProperty(comptime name: []const u8, comptime T: type, parser: *Parser, token: Parser.Token) !T {
    if (comptime std.mem.eql(u8, name, "intensity")) {
        const v = std.fmt.parseFloat(f32, token.text) catch return parser.failAt(token.offset, "expected an intensity from 0 to 1");
        if (!std.math.isFinite(v) or v < 0 or v > 1) return parser.failAt(token.offset, "expected an intensity from 0 to 1");
        return v;
    }
    if (comptime std.mem.eql(u8, name, "font-size")) {
        const v = try parseLength(parser, token);
        if (v < 1 or v > 256) return parser.failAt(token.offset, "expected a font size in [1dp, 256dp]");
        return v;
    }
    if (T == draw.ButtonStyle) return enumValue(T, token.text) orelse parser.failAt(token.offset, "expected 'flat' or 'tactile'");
    if (T == layout.Length) {
        if (std.mem.eql(u8, token.text, "fill")) return .fill;
        return .{ .fixed = try parseLength(parser, token) };
    }
    if (T == f32) return parseLength(parser, token);
    if (T == draw.Material) {
        return enumValue(draw.Material, token.text) orelse
            parser.failAt(token.offset, "unknown material");
    }
    if (T == layout.Axis) {
        if (std.mem.eql(u8, token.text, "row")) return .horizontal;
        if (std.mem.eql(u8, token.text, "column")) return .vertical;
        return parser.failAt(token.offset, "expected 'row' or 'column'");
    }
    if (T == draw.Color) {
        if (token.text.len != 7 or token.text[0] != '#') return parser.failAt(token.offset, "expected a color in #RRGGBB format");
        for (token.text[1..]) |byte| {
            if (!std.ascii.isHex(byte)) return parser.failAt(token.offset, "expected a color in #RRGGBB format");
        }
        var color: draw.Color = .{ 0, 0, 0, 1 };
        for (0..3) |index| {
            const start = 1 + 2 * index;
            const channel = std.fmt.parseInt(u8, token.text[start..][0..2], 16) catch
                return parser.failAt(token.offset, "expected a color in #RRGGBB format");
            color[index] = @as(f32, @floatFromInt(channel)) / 255.0;
        }
        return color;
    }
    @compileError("missing ZSS value decoder");
}

fn parseLength(parser: *Parser, token: Parser.Token) !f32 {
    if (std.mem.eql(u8, token.text, "0")) return 0;
    if (!std.mem.endsWith(u8, token.text, "dp")) return parser.failAt(token.offset, "expected a length in dp");
    const value = std.fmt.parseFloat(f32, token.text[0 .. token.text.len - 2]) catch
        return parser.failAt(token.offset, "invalid length");
    if (!std.math.isFinite(value) or value < 0) return parser.failAt(token.offset, "expected a non-negative finite length");
    return value;
}

test "light background switches without reloading ZSS and falls back to a shared colour" {
    const t = std.testing;
    var ctx = try Context.init(t.allocator, .{ .axis = .vertical });
    defer ctx.deinit();
    var list = draw.List{ .allocator = t.allocator };
    defer list.deinit();
    ctx.arrange(.{ .width = 64, .height = 64 });
    const targets = [_]Target{.{ .name = "root", .id = Context.root }};
    var diag: Diagnostic = undefined;
    try apply(&ctx, &targets, "#root {background: #121315; background-light: #f1f2fa;}", &diag);
    const rgb = @import("theme.zig").rgb;
    try ctx.buildDrawList(&list);
    try t.expectEqual(rgb(0x121315), list.commands.items[0].paint.rectangle.color);
    list.theme = .light;
    try ctx.buildDrawList(&list);
    try t.expectEqual(rgb(0xf1f2fa), list.commands.items[0].paint.rectangle.color);
    try t.expectError(error.InvalidStylesheet, apply(&ctx, &targets, "#root {background-light: #invalid;}", &diag));
    try ctx.buildDrawList(&list);
    try t.expectEqual(rgb(0xf1f2fa), list.commands.items[0].paint.rectangle.color);
    try apply(&ctx, &targets, "#root {background: #a0a0a0;}", &diag);
    try ctx.buildDrawList(&list);
    try t.expectEqual(rgb(0xa0a0a0), list.commands.items[0].paint.rectangle.color);
}

test "ZSS roles resolve general, preset, state and host overrides independently of file order" {
    const t = std.testing;
    const rgb = @import("theme.zig").rgb;
    var issue: Diagnostic = undefined;
    var sheet = try compile(t.allocator,
        \\@palette { focus: #b1b1ac; focus-light: #545450; menu-selection: #4f504e; }
        \\@dropdown.matte:open { background: #222220; background-light: #f0f0ed; }
        \\@dropdown:disabled { color: #80807d; }
        \\@dropdown:hover { color: #dddddd; }
        \\@dropdown { extends: @button; border-radius: 4dp; }
        \\@button { color: #dddddc; border-radius: 9dp; intensity: 0.7; }
        \\@dropdown { border-radius: 5dp; }
        \\@segment.matte:selected { background: #3f403f; }
        \\@segment { color: #abcdef; }
    , &issue);
    defer sheet.deinit(t.allocator);
    var list = draw.List{ .allocator = t.allocator };
    defer list.deinit();
    list.setAppearance(.{ .sheet = &sheet });
    var view = list.appearance();
    try t.expectEqual(rgb(0xb1b1ac), view.colors().focus);
    try t.expectEqual(rgb(0x4f504e), view.colors().menu_selection);
    try t.expectEqual(rgb(0x222220), view.resolve(.dropdown, .{ .expanded = true }).background);
    try t.expectEqual(rgb(0xdddddd), view.resolve(.dropdown, .{ .hovered = true }).color);
    try t.expectEqual(rgb(0x80807d), view.resolve(.dropdown, .{ .hovered = true, .disabled = true }).color);
    try t.expectEqual(rgb(0x3f403f), view.resolve(.segment, .{ .selected = true }).background);
    try t.expectEqual(@as(f32, 0), view.style(.segment).background[3]);
    try t.expectEqual(@as(f32, 5), view.style(.dropdown).radius.?);
    try t.expectEqual(@as(f32, 9), view.style(.button).radius.?);
    try t.expectEqual(@as(f32, 0.7), view.style(.dropdown).intensity);
    view.theme = .light;
    try t.expectEqual(rgb(0x545450), view.colors().focus);
    try t.expectEqual(rgb(0xf0f0ed), view.resolve(.dropdown, .{ .expanded = true }).background);
    view.render_style = .minimal;
    try t.expectEqual(.flat, view.style(.dropdown).material);
    try t.expect(!std.meta.eql(rgb(0xf0f0ed), view.resolve(.dropdown, .{ .expanded = true }).background));
    view.overrides = &.{.{ .role = .dropdown, .patch = .{ .@"border-radius" = 2 } }};
    try t.expectEqual(@as(f32, 2), view.style(.dropdown).radius.?);
    try t.expectEqual(@as(f32, 5), list.appearance().style(.dropdown).radius.?);
    try t.expect(!std.meta.eql(rgb(0x545450), (A{ .theme = .light }).colors().focus));
}

test "widget inheritance is limited to presentation, supports forward bases and rolls back with the whole stylesheet" {
    const t = std.testing;
    const rgb = @import("theme.zig").rgb;
    var ctx = try Context.init(t.allocator, .{ .axis = .vertical });
    defer ctx.deinit();
    const a = try ctx.append(Context.root, .fill, .{ .panel = .{ .axis = .vertical } });
    const b = try ctx.append(Context.root, .fill, .{ .panel = .{ .axis = .vertical } });
    const caption = try ctx.append(a, .fill, .{ .label = .{ .value = "Hello", .size = 17 } });
    const button = try ctx.append(b, .fill, .{ .action = .{ .label = "OK" } });
    const targets = [_]Target{
        .{ .name = "root", .id = Context.root }, .{ .name = "a", .id = a },           .{ .name = "b", .id = b },
        .{ .name = "caption", .id = caption },   .{ .name = "button", .id = button },
    };
    var diag: Diagnostic = undefined;
    try apply(&ctx, &targets,
        \\#root { font-size: 13dp; color: #ccccca; color-light: #333332; button-style: flat; }
        \\#b { extends: #a; background: #090807; }
        \\#a { padding: 2dp; background: #232321; background-light: #eeeeec; border-radius: 4dp; }
        \\@panel.matte { background: #ffeecc; border-radius: 9dp; intensity: 0.33; }
        \\@button.matte { border-radius: 7dp; color-light: #112234; font-size: 14dp; }
        \\#button { border-radius: 3dp; }
    , &diag);
    var list = draw.List{ .allocator = t.allocator, .theme = .light };
    defer list.deinit();
    ctx.arrange(.{ .width = 160, .height = 80 });
    try ctx.buildDrawList(&list);
    try t.expectEqual(@as(f32, 2), ctx.node(b).style.padding.?);
    try t.expectEqual(null, ctx.node(caption).style.padding);
    try t.expectEqual(rgb(0xeeeeec), list.commands.items[0].paint.rectangle.color);
    try t.expectEqual(@as(f32, 4), list.commands.items[0].paint.rectangle.radius);
    try t.expectEqual(@as(f32, 0.33), list.commands.items[0].paint.rectangle.intensity);
    try t.expectEqual(@as(f32, 13), list.commands.items[1].paint.text.size);
    try t.expectEqual(rgb(0x333332), list.commands.items[1].paint.text.color);
    try t.expectEqual(rgb(0x090807), list.commands.items[2].paint.rectangle.color);
    try t.expectEqual(@as(f32, 4), list.commands.items[2].paint.rectangle.radius);
    try t.expectEqual(.flat, list.commands.items[3].paint.rectangle.material);
    try t.expectEqual(@as(f32, 3), list.commands.items[3].paint.rectangle.radius);
    try t.expectEqual(@as(f32, 14), list.commands.items[4].paint.text.size);
    try t.expectEqual(rgb(0x112234), list.commands.items[4].paint.text.color);
    try t.expect(list.sheet == null and list.button_style == null);
    const old = list.commands.items[3].paint.rectangle;
    for ([_][]const u8{
        "#b {extends: #a;} #a {extends: #b;}",
        "#b {extends: #caption;}",
        "@menu {extends: @popup;} @popup {extends: @menu;}",
        "@menu {extends: @unknown;}",
        "@button.matte {extends: @tool-button;}",
        "@button.mist {color: #ffffff;}",
        "@dropdown:bogus {material: matte;}",
        "@menu {border-radius: -1dp;}",
        "@menu {intensity: nan;}",
        "@menu {intensity: 1.1;}",
        "@button {font-size: -4dp;}",
        "@dropdown {font-size: 257dp;}",
        "@palette {not-a-color: #112233;}",
        "@menu {material: graph-node;}",
        "@menu {material: chrome;}",
        "@button {border-radius: 1dp;} #root {font-size: 0;}",
    }) |invalid| {
        try t.expectError(error.InvalidStylesheet, apply(&ctx, &targets, invalid, &diag));
        try t.expect(diag.line > 0 and diag.column > 0);
        try ctx.buildDrawList(&list);
        try t.expectEqual(old, list.commands.items[3].paint.rectangle);
        const old_view = A{ .sheet = &ctx.sheet };
        try t.expectEqual(@as(f32, 7), old_view.style(.button).radius.?);
    }
    try apply(&ctx, &targets, "", &diag);
    try t.expect(!ctx.sheet.active and ctx.node(b).style.padding == null);
}

test "an open menu keeps its parent's text outside the original clip and applies item rules" {
    const t = std.testing;
    const rgb = @import("theme.zig").rgb;
    var ctx = try Context.init(t.allocator, .{ .axis = .vertical });
    defer ctx.deinit();
    const panel = try ctx.append(Context.root, .{ .fixed = 34 }, .{ .panel = .{ .axis = .horizontal } });
    const select = try ctx.append(panel, .fill, .{ .select = .{ .items = &.{ "Mint", "Ice" } } });
    const targets = [_]Target{ .{ .name = "root", .id = Context.root }, .{ .name = "tools", .id = panel }, .{ .name = "choice", .id = select } };
    var diag: Diagnostic = undefined;
    try apply(&ctx, &targets,
        \\#root { color: #cccccc; font-size: 12dp; }
        \\#tools { color: #a1b2c3; font-size: 15dp; }
        \\@dropdown { font-size: 11dp; }
        \\#choice { font-size: 14dp; }
        \\@menu-item:selected { color: #ffeeaa; font-size: 16dp; }
    , &diag);
    ctx.arrange(.{ .width = 240, .height = 160 });
    ctx.focus(select);
    _ = ctx.dispatch(.{ .key = .{ .code = .space } });
    _ = ctx.dispatch(.{ .key = .{ .code = .space, .action = .release } });
    try t.expect(ctx.menuOpen());
    var list = draw.List{ .allocator = t.allocator };
    defer list.deinit();
    try ctx.buildDrawList(&list);
    var labels: usize = 0;
    for (list.commands.items) |cmd| {
        if (cmd.paint != .text) continue;
        const label = cmd.paint.text;
        // The dropdown ID wins over its role. Its font is inherited by the
        // popup rows unless a menu-item rule explicitly replaces it.
        const chosen = labels == 1;
        try t.expectEqual(@as(f32, if (chosen) 16 else 14), label.size);
        try t.expectEqual(if (chosen) rgb(0xffeeaa) else rgb(0xa1b2c3), label.color);
        if (labels != 0) try t.expect(cmd.bounds.y >= 34);
        labels += 1;
    }
    try t.expectEqual(@as(usize, 3), labels);
    try t.expect(list.text_color == null and list.text_size == null and list.sheet == null);
}

test "directly painted dropdown and group use the same state rules as retained controls" {
    const t = std.testing;
    const ui = @import("components/controls.zig");
    const Choice = @import("components/choice.zig");
    const Kit = ui.Toolkit(enum { first, second });
    var diag: Diagnostic = undefined;
    var sheet = try compile(t.allocator,
        \\@dropdown.matte:open { border-radius: 3dp; background: #412723; font-size: 13dp; }
        \\@toggle-group { material: flat; background: #010203; }
        \\@segment:selected { border-radius: 2dp; intensity: 0.75; }
        \\@menu-item:selected { background: #223325; }
        \\@menu-item:hover { background: #295441; }
    , &diag);
    defer sheet.deinit(t.allocator);
    var list = draw.List{ .allocator = t.allocator, .sheet = &sheet };
    defer list.deinit();
    var ctl = Kit.Controls{ .allocator = t.allocator, .reduce_motion = true };
    defer ctl.deinit();
    const box = ui.rect(0, 0, 200, 32);
    const c = Kit.Canvas{ .list = &list, .controls = &ctl, .scratch = t.allocator, .time = 0, .clip = ui.rect(0, 0, 250, 180), .scale = 1.25 };
    try c.segments(box, &.{ .{ .label = "A", .action = .first }, .{ .label = "B", .action = .second } }, 1);
    try t.expectEqual(.flat, list.commands.items[0].paint.rectangle.material);
    try t.expectEqual(ui.rgb(0x010203), list.commands.items[0].paint.rectangle.color);
    var key_seen = false;
    for (list.commands.items) |cmd| if (cmd.paint == .rectangle and cmd.paint.rectangle.material == .button_cap) {
        try t.expectEqual(@as(f32, 2), cmd.paint.rectangle.radius);
        try t.expectEqual(@as(f32, 0.75), cmd.paint.rectangle.intensity);
        key_seen = true;
    };
    try t.expect(key_seen);
    list.clear();
    var choice = Choice{ .items = &.{ "Orange", "Mint" } };
    choice.open(box, c.clip);
    try choice.paintSelect(c, box, .{}, true);
    try t.expectEqual(@as(f32, 3), list.commands.items[0].paint.rectangle.radius);
    try t.expectEqual(ui.rgb(0x412723), list.commands.items[0].paint.rectangle.color);
    for (list.commands.items) |cmd| {
        if (cmd.paint == .text) {
            try t.expectEqual(@as(f32, 13), cmd.paint.text.size);
            break;
        }
    } else return error.MissingDropdownLabel;
    choice.highlight = 1;
    try choice.paintMenu(c);
    var selected_y: ?f32 = null;
    for (list.commands.items) |cmd| {
        if (cmd.paint != .rectangle) continue;
        if (std.meta.eql(cmd.paint.rectangle.color, ui.rgb(0x223325))) selected_y = cmd.bounds.y;
        if (std.meta.eql(cmd.paint.rectangle.color, ui.rgb(0x295441))) {
            try t.expect(selected_y != null);
            try t.expectEqual(Choice.row_height, cmd.bounds.y - selected_y.?);
            return;
        }
    }
    return error.MissingMenuHighlight;
}
