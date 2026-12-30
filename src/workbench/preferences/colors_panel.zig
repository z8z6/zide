//! Dockable syntax palette inspector. The picker owns the HSV interaction,
//! while this panel owns override inheritance and commit/rollback.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const Preferences = @import("store.zig");
const Win = @import("win");
const api = Win.api;
const UI = @import("zide_ui");
const Picker = UI.ColorPicker;
const App = @import("../app.zig");
const Scheme = @import("../../editor/colors.zig");
const syntax = @import("../../editor/syntax.zig");
const Nav = @import("language_nav.zig");
const Lang = syntax.Language;
const Role = Scheme.Role;
const ui = @import("../interface.zig");
const rect = ui.rect;
const f = ui.f;
const Panel = @This();

lang: ?Lang = null,
nav: Nav.List = .{},
choosing: bool = false,
role: Role = .keyword,
picker: Picker = .{},
bold: UI.components.Toggle = .{},
italic: UI.components.Toggle = .{},
opacity: UI.Fader = .{ .max = 100, .step = 1, .value = Scheme.default_opacity, .readout = .{ .width = 44, .suffix = "%" } },
opacity_track: ui.Rect = .{},
bounds: ui.Rect = .{},
roles_scroll: Nav.Scroll = .{},
picker_scroll: Nav.Scroll = .{},
drag_origin: ?struct { theme: ui.Theme, lang: ?Lang, role: Role, old: Scheme.Rule } = null,

pub fn select(self: *Panel, lang: ?Lang) void {
    self.lang = lang;
    self.choosing = false;
    if (lang == .plain) self.role = .normal else if (self.role.isBackground() and lang != .zig) self.role = .keyword else self.role = self.role.base();
    self.roles_scroll.offset = 0;
    self.picker_scroll.offset = 0;
    self.picker.cancel();
}
pub fn wheel(self: *Panel, p: ui.Point, delta: f32) void {
    if (self.nav.scroll.view.contains(p)) return self.nav.scroll.wheel(delta);
    if (self.roles_scroll.view.contains(p)) self.roles_scroll.wheel(delta) else self.picker_scroll.wheel(delta);
}

pub fn cancel(self: *Panel, app: *App) void {
    self.picker.cancel();
    if (self.drag_origin) |before| {
        app.code_colors.setRule(before.theme, before.lang, before.role, before.old);
        app.desk.invalidate();
        self.drag_origin = null;
    }
}
fn save(self: *Panel, app: *App, value: ?u24) !void {
    var rule = app.code_colors.rule(app.theme, self.lang, self.role);
    rule.color = value;
    try self.saveRule(app, rule);
}
fn saveRule(self: *Panel, app: *App, rule: Scheme.Rule) !void {
    const old = app.code_colors.rule(app.theme, self.lang, self.role);
    if (std.meta.eql(old, rule)) return;
    app.code_colors.setRule(app.theme, self.lang, self.role, rule);
    errdefer app.code_colors.setRule(app.theme, self.lang, self.role, old);
    try Preferences.savePreview(app);
    app.desk.invalidate();
}

fn opacityRule(self: *const Panel, app: *const App) Scheme.Rule {
    var rule = app.code_colors.rule(app.theme, self.lang, self.role);
    const percent: u8 = @intFromFloat(self.opacity.value);
    rule.opacity = if (percent == Scheme.default_opacity) null else percent;
    return rule;
}

pub fn drag(self: *Panel, app: *App, action: ui.Action, p: ui.Point) void {
    if (action == .color_opacity) {
        if (!self.role.isBackground() or self.opacity_track.empty()) return;
    } else if (action.color_part == .hex or self.bounds.empty()) return;
    if (self.drag_origin == null) self.drag_origin = .{
        .theme = app.theme,
        .lang = self.lang,
        .role = self.role,
        .old = app.code_colors.rule(app.theme, self.lang, self.role),
    };
    if (action == .color_opacity) {
        if (!self.opacity.drag(self.opacity_track, p.x)) return;
        app.code_colors.setRule(app.theme, self.lang, self.role, self.opacityRule(app));
    } else {
        if (!self.picker.drag(action.color_part, self.bounds, p)) return;
        app.code_colors.set(app.theme, self.lang, self.role, self.picker.value());
    }
    app.desk.invalidate();
}
pub fn release(self: *Panel, app: *App) !void {
    const before = self.drag_origin orelse return;
    self.drag_origin = null;
    const value = app.code_colors.rule(before.theme, before.lang, before.role);
    if (std.meta.eql(before.old, value)) return;
    errdefer app.code_colors.setRule(before.theme, before.lang, before.role, before.old);
    try Preferences.savePreview(app);
}
pub fn act(self: *Panel, app: *App, action: ui.Action) !void {
    self.picker.cancel();
    switch (action) {
        .choose_role => {
            self.choosing = !self.choosing;
            self.roles_scroll.offset = 0;
            self.picker_scroll.offset = 0;
        },
        .color_role => |r| {
            self.choosing = false;
            self.role = r;
            self.picker_scroll.offset = 0;
        },
        .color_part => |part| if (part == .hex) {
            self.picker.set(app.code_colors.resolve(app.theme, self.lang, self.role));
            self.picker.begin();
        } else {
            app.controls.keyboard = action;
        },
        .color_preset => |value| try self.save(app, value),
        .color_opacity => if (self.role.isBackground() and self.opacity.set(Scheme.default_opacity))
            try self.saveRule(app, self.opacityRule(app)),
        .color_bold => try self.saveRule(app, app.code_colors.toggledFont(app.theme, self.lang, self.role, "bold")),
        .color_italic => try self.saveRule(app, app.code_colors.toggledFont(app.theme, self.lang, self.role, "italic")),
        .color_reset => try self.saveRule(app, .{}),
        else => unreachable,
    }
}

pub fn key(self: *Panel, app: *App, k: Win.KeyEvent) !bool {
    const keycode = k.virtual_key;
    if (self.picker.editing) {
        if (k.modifiers.control) {
            switch (keycode) {
                'A' => self.picker.select_all = true,
                'C' => {
                    var buf: [7]u8 = undefined;
                    const hex = try std.fmt.bufPrint(&buf, "#{s}", .{self.picker.draft[0..self.picker.length]});
                    try Win.desktop.putText(app.window, app.allocator, hex);
                },
                'V' => {
                    const input = try Win.desktop.getText(app.window, app.allocator);
                    defer app.allocator.free(input);
                    const text = std.mem.trim(u8, input, " \t\r\n");
                    if (Picker.parseHex(text) == null) return error.InvalidSyntaxColor;
                    self.picker.select_all = true;
                    _ = self.picker.typeHex(text);
                },
                else => return false,
            }
            return true;
        }
        switch (keycode) {
            api.VK_ESCAPE => self.picker.cancel(),
            api.VK_BACK, api.VK_DELETE => self.picker.backspace(),
            api.VK_RETURN, api.VK_TAB => {
                if (!self.picker.commit()) return error.InvalidSyntaxColor;
                try self.save(app, self.picker.value());
                if (keycode == api.VK_TAB) app.controls.focusNext(k.modifiers.shift);
            },
            else => {},
        }
        return true;
    }
    if (ui.Action.same(.color_opacity, app.controls.keyboard) and self.role.isBackground()) {
        const input = UI.keyCode(UI.Fader.Key, keycode) orelse return false;
        if (self.opacity.key(input)) try self.saveRule(app, self.opacityRule(app));
        return true;
    }
    if (app.controls.keyboard) |a| if (a == .color_part and a.color_part != .hex) {
        const input = UI.keyCode(Picker.Key, keycode) orelse return false;
        if (self.picker.key(a.color_part, input, k.modifiers.shift)) try self.save(app, self.picker.value());
        return true;
    };
    return false;
}

fn label(r: Role) []const u8 {
    return switch (r) {
        .normal => "普通文本",
        .keyword => "关键字",
        .type_name => "类型",
        .function => "函数",
        .field => "字段",
        .variable => "变量",
        .parameter => "形参",
        .readonly => "只读变量",
        .enum_member => "枚举成员",
        .macro => "宏定义",
        .namespace_name => "命名空间名称",
        .builtin => "内置符号",
        .literal => "字符串",
        .number => "数字",
        .special => "语言常量",
        .punctuation => "标点与运算符",
        .comment => "注释",
        .zig_comptime => translate(.comptime_label),
        .zig_comptime_background => translate(.comptime_background),
        .zig_error => "错误处理",
        .zon_key, .toml_key, .json_key, .yaml_key => "配置键",
        .zss_selector, .css_selector => "选择器",
        .zss_property, .css_property => "样式属性",
        .toml_table => "表名",
        .markup_tag => "标签名",
        .markup_attribute => "属性名",
        .markdown_heading => "标题",
        .markdown_link => "链接",
        .cmake_command => "命令",
        .cmake_variable => "变量引用",
        .yaml_anchor => "锚点与别名",
        .assembly_label => "标签名",
        .assembly_instruction => "指令",
        .assembly_register => "寄存器",
        .go_builtin => "内置函数",
        .rust_macro => "宏调用",
        .rust_lifetime => "生命周期",
        .csharp_modifier => "修饰符",
        .script_command => "命令",
        .script_variable => "脚本变量",
        .powershell_parameter => "命令参数",
        .csv_header => "列标题",
        .csv_separator => "分隔符",
        .typescript_decorator => "装饰器",
        .gradle_block => "任务与配置块",
        .maven_property => "属性引用",
        .ir_local => "局部值与寄存器",
        .ir_global => "全局符号",
        .ir_opcode => "操作码",
        .preprocessor => "预处理指令",
        .cpp_template => "模板与约束",
        .cpp_namespace => "命名空间",
        .java_annotation => "注解",
        .java_modifier => "修饰符",
        .python_decorator => "装饰器",
        .python_self => "实例与类引用",
    };
}
const zig_block =
    \\comptime {
    \\    const n = @sizeOf(u32);
    \\    std.debug.assert(n == 4);
    \\}
;

fn source(lang: Lang) []const u8 {
    return switch (lang) {
        .zig => zig_block ++ "\n// Parse a token\npub fn parse() !u8 {\n    const text = \"2A\";\n    return try std.fmt.parseInt(u8, text, 16);\n}",
        .zon => ".{\n    .name = .zide,\n    .version = \"1.0.0\",\n    .paths = .{ \"src\" },\n}",
        .c => "#include <stdio.h>\n// Display the result\nint main(void) {\n    printf(\"%d\", 42);\n    return 0;\n}",
        .cpp => "#include <vector>\nnamespace scene {\n    template <typename T>\n    T scale(T x) { return x * 2; }\n} // scene",
        .java => "// Message.java\npublic class Message {\n    @Override\n    public String toString() {\n        return \"Zide\";\n    }\n}",
        .python => "# Panel factory\nclass Panel:\n    @classmethod\n    def create(cls, name=\"Zide\"):\n        return cls(name, 42)",
        .zss => "#editor {\n    background: #202124;\n    border-radius: 5;\n    padding: 12;\n}",
        .plain => "Zide\nPlain text\n1234567890",
        .toml => "# Project\n[package]\nname = \"zide\"\nversion = \"1.0\"\nworkers = 4",
        .json => "{\n  \"name\": \"zide\",\n  \"tools\": [1, 2],\n  \"enabled\": true\n}",
        .html => "<!-- Workspace -->\n<section id=\"main\">\n  <h1>Zide</h1>\n  <p>Editor</p>\n</section>",
        .xml => "<?xml version=\"1.0\"?>\n<workspace>\n  <tool id=\"editor\" />\n</workspace>",
        .css => "/* Toolbar */\n.toolbar {\n  color: #aed8ed;\n  padding: 8px;\n}",
        .markdown => "# Zide\n\n[Guide](docs.md)\n- **Editor**\n- `build.zig`",
        .cmake => "# Application\nproject(Zide)\nset(SRC main.c)\nadd_executable(zide\n  ${SRC})",
        .yaml => "# Workspace\neditor: &defaults\n  name: \"Zide\"\n  tabs: 4\nview: *defaults",
        .assembly => "; Add two numbers\nsum:\n  mov eax, ecx\n  add eax, edx\n  ret",
        .go => "package view\n\nfunc size(items []int) int {\n    return len(items)\n}",
        .rust => "fn show<'a>(name: &'a str) {\n    println!(\"Hello {name}\");\n}",
        .csharp => "#region View\npublic class Panel {\n    public int Width => 240;\n}\n#endregion",
        .shell => "#!/bin/sh\nshow() {\n    echo $HOME\n}\nshow",
        .powershell => "function Get-Workspace {\n    Get-Item -Path $HOME\n}\nGet-Workspace",
        .csv => "name,score,enabled\n\"Blue, sky\",92,true\nCyan,78,false",
        .typescript => "@Component()\nexport class Panel {\n  render() {\n    return <View />;\n  }\n}",
        .gradle => "plugins {\n    id(\"java\")\n}\nrepositories { mavenCentral() }",
        .maven => "<project>\n  <artifactId>app</artifactId>\n  <version>$" ++ "{revision}</version>\n</project>",
        .mlir => "func.func @double(%x: i32) -> i32 {\n  %r = arith.addi %x, %x : i32\n  return %r : i32\n}",
        .mir => "---\nname: copy\nbody: |\n  bb.0:\n    $eax = COPY $edi\n    RET 0, $eax",
        .llvm_ir => "define i32 @double(i32 %x) {\nentry:\n  %r = add i32 %x, %x\n  ret i32 %r\n}",
    };
}

fn sample(c: ui.Canvas, b: ui.Rect, scheme: *const Scheme, lang: Lang) !void {
    const p = c.colors();
    const header = rect(b.x, b.y, b.width, 25);
    try c.label(header, translate(.live_preview), 12, p.sub);
    if (b.width > 128) try c.text(header, .{ .value = Nav.title(lang), .size = 11.5, .color = p.muted, .right = true });
    const box = rect(b.x, b.y + 28, b.width, b.height - 28);
    try c.border(box, p.line, 5, c.tone(0x151517, 0xf9fafc));
    const body = c.clipped(box.inset(5));
    var rows = std.mem.splitScalar(u8, source(lang), '\n');
    const size: f32 = std.math.clamp((box.width - 22) / 23.0, 10.8, 13.6);
    const cell = UI.columns.cellWidth(size);
    const palette = scheme.palette(c.list.theme, lang);
    var y = box.y + 8;
    var state: syntax.Lexer.State = .normal;
    var offset: usize = 0;
    while (rows.next()) |line| {
        if (lang == .zig and offset < zig_block.len)
            try body.fill(rect(box.x + 5, y, box.width - 10, 19), palette.color(.zig_comptime_background), 0);
        var lex: syntax.Lexer = .{ .line = line, .lang = lang, .state = state, .base = offset, .source = source(lang), .tsx = lang == .typescript };
        while (lex.next()) |tok| {
            const x = box.x + 11 + cell * f(UI.columns.width(line[0..tok.start], 0));
            if (x >= ui.right(box)) continue;
            const role = Scheme.classify(lang, line, tok);
            try body.text(rect(x, y, ui.right(box) - x, 19), .{ .value = line[tok.start..tok.end], .face = .editor, .size = size, .color = palette.color(role), .font_style = palette.font(role) });
        }
        state = lex.state;
        offset += line.len + 1;
        y += 19;
    }
}
fn sharedRoles(lang: ?Lang) []const Role {
    return if (lang == .plain) Scheme.common[0..1] else &Scheme.common;
}
fn list(self: *Panel, c: ui.Canvas, b: ui.Rect, scheme: *const Scheme) !void {
    const p = c.colors();
    const own = Scheme.specific(self.lang);
    const shared = sharedRoles(self.lang);
    const step = std.math.clamp(@floor((b.height - 72) / f(own.len + shared.len)), 27, 33);
    const total = step * f(own.len + shared.len) + (if (own.len != 0) @as(f32, 69) else 39);
    var y = try self.roles_scroll.begin(c, .{ .pref_scroll = .roles }, b, total) + 4;
    const w = b.width - 18;
    const area = c.clipped(b);
    try c.vline(ui.right(b) - 1, b.y, b.height, p.line);
    var highlight = area.listHighlight(@src(), .{ .radius = 4, .gap = 1 });
    for ([2][]const Role{ own, shared }, 0..) |group, section| {
        if (group.len == 0) continue;
        const heading = if (section == 0) translate(.language_specific) else if (self.lang == null) translate(.common_colors) else translate(.shared_roles);
        try area.label(rect(b.x + 14, y, w - 10, 30), heading, 11.5, p.muted);
        y += 30;
        for (group) |role| {
            const row = rect(b.x + 7, y, w, step - 1);
            y += step;
            if (ui.bottom(row) < b.y or row.y > ui.bottom(b)) continue;
            const local = scheme.rule(c.list.theme, self.lang, role);
            const value = scheme.resolve(c.list.theme, self.lang, role);
            const selected = self.role == role;
            if (selected) try area.fill(row, p.menu_selection, 4);
            const caption = c.tr(label(role));
            _ = try area.listItem(&highlight, row, .{ .color_role = role }, caption);
            const swatch = rect(row.x + 8, ui.cy(row) - 6, 12, 12);
            try area.border(swatch, ui.alpha(p.ink, 0.21), 3, ui.rgb(value));
            const show_hex = w >= 195 and c.font(.ui, 12.4).width(caption) <= w - 102;
            const body = rect(row.x + 28, row.y, w - (if (show_hex) @as(f32, 102) else 45), row.height);
            try area.clipped(body).label(body, c.tr(label(role)), 12.4, if (selected) p.ink else p.sub);
            if (show_hex) try area.text(rect(ui.right(row) - 76, row.y, 58, row.height), .{ .face = .code, .value = try c.format("#{X:0>6}", .{value}), .size = 11.3, .right = true, .color = if (selected) p.sub else p.muted });
            if (!local.empty()) try area.fill(rect(ui.right(row) - 11, ui.cy(row) - 2, 4, 4), p.gold, 2);
        }
    }
    try highlight.paint();
}

fn inspector(self: *Panel, c: ui.Canvas, b: ui.Rect, scheme: *const Scheme, document_lang: Lang) !void {
    const theme = c.list.theme;
    const p = c.colors();
    const margin = std.math.clamp(@floor(b.width * 0.055), 10, 24);
    const w = b.width - 2 * margin;
    const x = b.x + margin;
    const preview_lang = self.lang orelse if (document_lang == .plain) Lang.zig else document_lang;
    const sample_h = 64 + 19 * f(std.mem.countScalar(u8, source(preview_lang), '\n') + 1);
    const compact = b.width < 275 or b.height < 295;
    const font_y: f32 = if (compact) 39 else 58;
    const stacked = w < 155;
    const header_h = font_y + @as(f32, if (stacked) 60 else 34);
    const picker_h = if (compact) std.math.clamp(b.height - header_h - 5, 125, 198) else std.math.clamp(@floor((b.height - 210) * 0.64), 175, 290);
    const y = try self.picker_scroll.begin(c, .{ .pref_scroll = .picker }, b, header_h + picker_h + 40 + sample_h);
    const area = c.clipped(b);
    const value = scheme.resolve(theme, self.lang, self.role);
    const rule = scheme.rule(theme, self.lang, self.role);
    const overridden = !rule.empty();
    const background = self.role.isBackground();
    const use_default = self.lang == null or background;
    const caption = c.tr(label(self.role));
    if (self.drag_origin == null and self.picker.value() != value) self.picker.set(value);
    const reset_label = translate(if (use_default) .reset else .inherit);
    const reset_w = if (w >= 260 and c.font(.strong, 15.5).width(caption) <= w - 115) @as(f32, 111) else 27;
    const reset = rect(x + w - reset_w, y + if (compact) @as(f32, 5) else 13, reset_w, 27);
    if (reset_w > 30 and overridden) try area.textButton(reset, .color_reset, .{ .icon = .undo, .label = reset_label }) else if (overridden) try area.tool(reset, .color_reset, .undo, reset_label, false) else if (reset_w > 30) try area.text(reset, .{ .value = translate(if (theme == .dark) .dark_theme else .light_theme), .right = true, .size = 11.8, .color = p.muted });
    const name = rect(x, y + 7, w - (if (overridden or reset_w > 30) reset_w + 4 else 0), 28);
    try area.clipped(name).text(name, .{ .value = caption, .size = 15.5, .face = .strong, .color = p.ink });
    const state = if (overridden) translate(.custom_style) else if (use_default) translate(.theme_default) else if (self.role.base() != self.role and !scheme.rule(theme, self.lang, self.role.base()).empty()) c.tr(label(self.role.base())) else translate(.inherited);
    if (!compact) try area.label(rect(x, y + 32, w, 22), try c.format("{s}  ·  {s}", .{ Nav.title(self.lang), state }), 11.6, p.muted);
    if (background) {
        const space: f32 = if (stacked) 0 else 64;
        const track = rect(x + space, y + font_y + @as(f32, if (stacked) 26 else 0), w - space, 24);
        if (c.interactive) self.opacity_track = track;
        self.opacity.value = f(rule.opacityPercent());
        const title = translate(.background_opacity);
        try area.label(rect(x, y + font_y, if (stacked) w else space, 24), title, 12.2, p.ink);
        try area.fader(track, .color_opacity, self.opacity, title);
    } else {
        const style = scheme.fontStyle(theme, self.lang, self.role);
        self.bold.checked = style.bold;
        self.italic.checked = style.italic;
        const span = if (stacked) w else @min(132, w / 2);
        for ([_]*UI.components.Toggle{ &self.bold, &self.italic }, 0..) |toggle, i| {
            const left = if (stacked) x else x + span * f(i);
            const top = if (stacked) y + font_y + 26 * f(i) else y + font_y;
            const label_text = if (span < 76) (if (i == 0) "B" else "I") else translate(if (i == 0) .bold else .italic);
            try area.text(rect(left, top, span - 39, 24), .{ .value = label_text, .size = 12.2, .font_style = .{ .bold = i == 0, .italic = i == 1 }, .color = p.ink });
            try area.toggle(rect(left + span - 39, top + 2, 34, 20), if (i == 0) .color_bold else .color_italic, toggle);
        }
    }
    const bounds = rect(x, y + header_h, w, picker_h);
    if (c.interactive) self.bounds = bounds;
    const l = Picker.layout(bounds);
    var focus: ?Picker.Part = null;
    for (std.meta.tags(Picker.Part)) |part| {
        const action = ui.Action{ .color_part = part };
        _ = try area.protectedHit(l.bounds(part), action, c.tr(switch (part) {
            .field => "饱和度和亮度",
            .hue => "色相",
            .hex => "输入十六进制颜色，按回车确认",
        }));
        if (action.same(c.controls.keyboard) or action.same(c.controls.pressed)) focus = part;
    }
    try self.picker.paint(area, bounds, focus);
    const presets = if (theme == .dark) [_]u24{ 0xf0f1f4, 0x94a3b8, 0xe9a59a, 0xecbd80, 0xe3d59d, 0xa7d7aa, 0x79d8c7, 0x84bff6, 0xb1abef, 0xd6a2e6 } else [_]u24{ 0x1e2632, 0x526174, 0xaf393b, 0xab4c0c, 0x876400, 0x337531, 0x006962, 0x145fad, 0x494fae, 0x833a93 };
    const n = std.math.clamp(ui.index(w / 22), 3, presets.len);
    const step = w / f(n);
    for (presets[0..n], 0..) |hex, i| {
        const cell = rect(x + step * f(i), ui.bottom(bounds) + 4, step, 26);
        const heat = try area.hit(cell, .{ .color_preset = hex }, try c.format("#{X:0>6}", .{hex}));
        const size = @min(17, step - 3) + heat * 2;
        try area.border(ui.mid(cell, size, size), if (hex == value) p.focus else ui.alpha(p.ink, 0.16), 4, ui.rgb(hex));
    }
    try sample(area, rect(x, ui.bottom(bounds) + 40, w, sample_h - 12), scheme, preview_lang);
}
pub fn paint(self: *Panel, c: ui.Canvas, b: ui.Rect, scheme: *const Scheme, document_lang: Lang) !void {
    if (b.width < 110 or b.height < 30) return;
    const body = try self.nav.paint(c, b, .colors, self.lang);
    if (body.empty()) return;
    if (body.width >= 420) {
        if (c.interactive) self.choosing = false;
        const w = std.math.clamp(@floor(body.width * 0.41), 165, 265);
        try self.list(c, rect(body.x, body.y, w, body.height), scheme);
        try self.inspector(c, rect(body.x + w, body.y, body.width - w, body.height), scheme, document_lang);
    } else {
        const head = rect(body.x + 8, body.y + 4, body.width - 16, 26);
        const p = c.colors();
        const tip = translate(if (self.choosing) .back_to_color_picker else .select_a_color_role);
        const bg = try c.buttonFace(head, .choose_role, tip, .{});
        try c.icon(rect(bg.x + 5, bg.y, 18, bg.height), .palette, 13, c.list.theme.iconColor(.palette));
        try c.label(rect(bg.x + 29, bg.y, bg.width - 55, bg.height), tip, 12, p.ink);
        try c.icon(rect(ui.right(bg) - 24, bg.y, 18, bg.height), if (self.choosing) .up else .down, 11, p.sub);
        const remaining = rect(body.x, body.y + 34, body.width, body.height - 34);
        if (remaining.empty()) return;
        if (self.choosing) {
            try self.list(c, remaining, scheme);
        } else {
            if (c.interactive) self.roles_scroll.view = .{};
            try self.inspector(c, remaining, scheme, document_lang);
        }
    }
}
