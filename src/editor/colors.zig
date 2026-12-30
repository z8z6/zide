//! Color roles are separate from token kinds: assigning a special color to a
//! language feature must not change symbol detection or folding.
const std = @import("std");
const UI = @import("zide_ui");
const syntax = @import("syntax.zig");
const Language = syntax.Language;
const Theme = UI.Theme;
const Scheme = @This();

pub const Role = enum {
    normal,
    keyword,
    literal,
    number,
    comment,
    builtin,
    type_name,
    function,
    punctuation,
    field,
    special,
    zig_comptime,
    zig_comptime_background,
    zig_error,
    zon_key,
    zss_selector,
    zss_property,
    preprocessor,
    cpp_template,
    cpp_namespace,
    java_annotation,
    java_modifier,
    python_decorator,
    python_self,
    toml_table,
    toml_key,
    json_key,
    markup_tag,
    markup_attribute,
    css_selector,
    css_property,
    markdown_heading,
    markdown_link,
    cmake_command,
    cmake_variable,
    yaml_key,
    yaml_anchor,
    assembly_label,
    assembly_instruction,
    assembly_register,
    go_builtin,
    rust_macro,
    rust_lifetime,
    csharp_modifier,
    script_variable,
    script_command,
    powershell_parameter,
    csv_header,
    csv_separator,
    typescript_decorator,
    gradle_block,
    maven_property,
    ir_local,
    ir_global,
    ir_opcode,
    variable,
    parameter,
    readonly,
    enum_member,
    macro,
    namespace_name,

    pub fn isBackground(self: Role) bool {
        return self == .zig_comptime_background;
    }

    pub fn base(self: Role) Role {
        return switch (self) {
            .zig_comptime, .zig_error, .cpp_template, .cpp_namespace, .java_modifier => .keyword,
            .preprocessor, .java_annotation, .python_decorator, .cmake_variable, .yaml_anchor, .assembly_register => .builtin,
            .zss_property, .zon_key, .toml_key, .json_key, .yaml_key, .markup_attribute, .css_property => .field,
            .zss_selector, .cmake_command, .markdown_link, .assembly_instruction => .function,
            .toml_table, .markup_tag, .markdown_heading, .css_selector, .assembly_label => .type_name,
            .python_self => .normal,
            .csharp_modifier => .keyword,
            .go_builtin, .rust_macro, .script_variable, .typescript_decorator, .gradle_block, .maven_property, .ir_local => .builtin,
            .rust_lifetime => .type_name,
            .script_command, .ir_opcode => .function,
            .csv_header, .powershell_parameter, .ir_global => .field,
            .csv_separator => .punctuation,
            else => self,
        };
    }
    fn default(self: Role, theme: Theme) u24 {
        const pair: [2]u24 = switch (self.base()) {
            // Rider Dark / Light language defaults, mapped to Zide's roles.
            .keyword, .special => .{ 0x6c95eb, 0x0f54d6 },
            .zig_comptime_background => .{ 0x45406b, 0xaba3e5 },
            .builtin, .type_name => .{ 0xc191ff, 0x6b2fba },
            .namespace_name => .{ 0x9cacce, 0x475c84 },
            .parameter => .{ 0xe1b684, 0x905320 },
            .readonly, .enum_member => .{ 0x83c8da, 0x056b8b },
            .macro => .{ 0xbba4df, 0x775599 },
            .function => .{ 0x39cc9b, 0x00855f },
            .field => .{ 0x66c3cc, 0x0093a1 },
            .literal => .{ 0xc9a26d, 0x8c6c41 },
            .number => .{ 0xed94c0, 0xab2f6b },
            .comment => .{ 0x85c46c, 0x248700 },
            .punctuation, .normal, .variable => .{ 0xbdbdbd, 0x383838 },
            else => unreachable,
        };
        return pair[@intFromBool(theme == .light)];
    }
};
pub const common = [_]Role{
    .normal,   .keyword,   .type_name, .function,    .field, .builtin,        .literal, .number, .special, .punctuation, .comment,
    .variable, .parameter, .readonly,  .enum_member, .macro, .namespace_name,
};
pub fn specific(lang: ?Language) []const Role {
    return switch (lang orelse return &.{}) {
        .zig => &.{ .zig_comptime, .zig_comptime_background, .zig_error },
        .zon => &.{.zon_key},
        .zss => &.{ .zss_selector, .zss_property },
        .c => &.{.preprocessor},
        .cpp => &.{ .preprocessor, .cpp_template, .cpp_namespace },
        .java => &.{ .java_annotation, .java_modifier },
        .python => &.{ .python_decorator, .python_self },
        .toml => &.{ .toml_table, .toml_key },
        .json => &.{.json_key},
        .html, .xml => &.{ .markup_tag, .markup_attribute },
        .css => &.{ .css_selector, .css_property },
        .markdown => &.{ .markdown_heading, .markdown_link },
        .cmake => &.{ .cmake_command, .cmake_variable },
        .yaml => &.{ .yaml_key, .yaml_anchor },
        .assembly => &.{ .assembly_label, .assembly_instruction, .assembly_register },
        .go => &.{.go_builtin},
        .rust => &.{ .rust_macro, .rust_lifetime },
        .csharp => &.{ .preprocessor, .csharp_modifier },
        .shell => &.{ .script_command, .script_variable },
        .powershell => &.{ .script_command, .script_variable, .powershell_parameter },
        .csv => &.{ .csv_header, .csv_separator },
        .typescript => &.{ .typescript_decorator, .markup_tag },
        .gradle => &.{.gradle_block},
        .maven => &.{ .markup_tag, .markup_attribute, .maven_property },
        .mlir, .mir, .llvm_ir => &.{ .ir_local, .ir_global, .ir_opcode },
        .plain => &.{},
    };
}
fn belongs(lang: ?Language, role: Role) bool {
    if (lang == .plain) return role == .normal;
    return std.mem.findScalar(Role, &common, role) != null or std.mem.findScalar(Role, specific(lang), role) != null;
}
fn oneOf(s: []const u8, comptime names: []const []const u8) bool {
    inline for (names) |name| if (std.mem.eql(u8, s, name)) return true;
    return false;
}
pub fn classify(lang: Language, line: []const u8, t: syntax.Token) Role {
    const text = line[t.start..t.end];
    switch (lang) {
        .zig => if (t.kind == .keyword) {
            if (std.mem.eql(u8, text, "comptime")) return .zig_comptime;
            if (oneOf(text, &.{ "try", "catch", "error", "errdefer" })) return .zig_error;
        },
        .zon => if (t.kind == .field and std.mem.startsWith(u8, std.mem.trimStart(u8, line[t.end..], " \t"), "=")) return .zon_key,
        .zss => if (t.kind == .function) return .zss_selector else if (t.kind == .field) return .zss_property,
        .cpp, .c => {
            if (t.kind == .builtin and text[0] == '#') return .preprocessor;
            if (lang == .cpp and t.kind == .keyword) {
                if (oneOf(text, &.{ "template", "typename", "concept", "requires" })) return .cpp_template;
                if (oneOf(text, &.{ "namespace", "using" })) return .cpp_namespace;
            }
        },
        .java => {
            if (t.kind == .builtin and text[0] == '@') return .java_annotation;
            if (t.kind == .keyword and oneOf(text, &.{ "public", "private", "protected", "static", "final", "abstract", "synchronized" })) return .java_modifier;
        },
        .python => {
            if (t.kind == .builtin and text[0] == '@') return .python_decorator;
            if (t.kind == .normal and oneOf(text, &.{ "self", "cls" })) return .python_self;
        },
        .toml => if (t.kind == .field) return .toml_key else if (t.kind == .type_name) return .toml_table,
        .json => if (t.kind == .field) return .json_key,
        .html, .xml, .maven => {
            if (t.kind == .type_name) return .markup_tag;
            if (t.kind == .field) return .markup_attribute;
            if (lang == .maven and t.kind == .builtin and text[0] == '$') return .maven_property;
        },
        .css => if (t.kind == .type_name) return .css_selector else if (t.kind == .field) return .css_property,
        .markdown => if (t.kind == .type_name) return .markdown_heading else if (t.kind == .function) return .markdown_link,
        .cmake => if (t.kind == .function) return .cmake_command else if (t.kind == .builtin) return .cmake_variable,
        .yaml => if (t.kind == .field) return .yaml_key else if (t.kind == .builtin) return .yaml_anchor,
        .assembly => switch (t.kind) {
            .type_name => return .assembly_label,
            .function => return .assembly_instruction,
            .builtin => return .assembly_register,
            else => {},
        },
        .go => if (t.kind == .builtin) return .go_builtin,
        .rust => if (t.kind == .builtin) return if (text[0] == '\'') .rust_lifetime else .rust_macro,
        .csharp => {
            if (t.kind == .builtin and text[0] == '#') return .preprocessor;
            if (t.kind == .keyword and oneOf(text, &.{ "public", "private", "protected", "internal", "static", "partial", "abstract", "async", "virtual", "override", "sealed" })) return .csharp_modifier;
        },
        .shell, .powershell => {
            if (t.kind == .function) return .script_command;
            if (t.kind == .builtin) return .script_variable;
            if (lang == .powershell and t.kind == .field) return .powershell_parameter;
        },
        .csv => if (t.kind == .field) return .csv_header else if (t.kind == .punctuation) return .csv_separator,
        .typescript => {
            if (t.kind == .builtin and text[0] == '@') return .typescript_decorator;
            if (t.kind == .type_name and text[0] == '<') return .markup_tag;
        },
        .gradle => if (t.kind == .builtin and text[0] != '@') return .gradle_block,
        .mlir, .mir, .llvm_ir => {
            if (t.kind == .function) return .ir_opcode;
            if (t.kind == .builtin) return .ir_local;
            if (t.kind == .field and text[0] == '@') return .ir_global;
        },
        .plain => {},
    }
    return switch (t.kind) {
        inline else => |k| @field(Role, @tagName(k)),
    };
}

const count = std.meta.tags(Role).len;
pub const FontStyle = UI.Draw.FontStyle;
pub const default_opacity = 26;
pub const Rule = struct {
    color: ?u24 = null,
    bold: ?bool = null,
    italic: ?bool = null,
    /// Percentage for background roles. Text uses the font controls instead.
    opacity: ?u8 = null,

    pub fn opacityPercent(self: Rule) u8 {
        return self.opacity orelse default_opacity;
    }

    pub fn empty(self: Rule) bool {
        return self.color == null and self.bold == null and self.italic == null and self.opacity == null;
    }
};
const Overrides = [count]Rule;
const empty: Overrides = @splat(.{});
const Profile = struct {
    shared: Overrides = empty,
    languages: [std.meta.tags(Language).len]Overrides = @splat(empty),
    fn group(self: *const Profile, lang: ?Language) *const Overrides {
        return if (lang) |l| &self.languages[@backingInt(l)] else &self.shared;
    }
};
profiles: [2]Profile = @splat(.{}),

pub fn rule(self: *const Scheme, theme: Theme, lang: ?Language, role: Role) Rule {
    return self.profiles[@backingInt(theme)].group(lang)[@backingInt(role)];
}
pub fn setRule(self: *Scheme, theme: Theme, lang: ?Language, role: Role, value: Rule) void {
    std.debug.assert(belongs(lang, role));
    const profile = &self.profiles[@backingInt(theme)];
    const group = if (lang) |l| &profile.languages[@backingInt(l)] else &profile.shared;
    group[@backingInt(role)] = if (role.isBackground())
        .{ .color = value.color, .opacity = if (value.opacity) |v| @min(v, 100) else null }
    else
        .{ .color = value.color, .bold = value.bold, .italic = value.italic };
}
pub fn override(self: *const Scheme, theme: Theme, lang: ?Language, role: Role) ?u24 {
    return self.rule(theme, lang, role).color;
}
pub fn set(self: *Scheme, theme: Theme, lang: ?Language, role: Role, value: ?u24) void {
    var local = self.rule(theme, lang, role);
    local.color = value;
    self.setRule(theme, lang, role, local);
}

// Each property inherits independently. A color-only language override
// follows later changes to the common weight and slant.
fn attribute(self: *const Scheme, theme: Theme, lang: ?Language, role: Role, comptime field: []const u8) @FieldType(Rule, field) {
    return @field(self.rule(theme, lang, role), field) orelse self.inherited(theme, lang, role, field);
}
fn inherited(self: *const Scheme, theme: Theme, lang: ?Language, role: Role, comptime field: []const u8) @FieldType(Rule, field) {
    const base = role.base();
    if (lang == null or role.isBackground()) return null;
    if (base != role) if (@field(self.rule(theme, lang, base), field)) |v| return v;
    return @field(self.rule(theme, null, base), field);
}
pub fn toggledFont(self: *const Scheme, theme: Theme, lang: ?Language, role: Role, comptime field: []const u8) Rule {
    var current = self.rule(theme, lang, role);
    const fallback = self.inherited(theme, lang, role, field) orelse
        (std.mem.eql(u8, field, "italic") and role.base() == .comment);
    const desired = !(@field(current, field) orelse fallback);
    @field(current, field) = if (desired == fallback) null else desired;
    return current;
}
pub fn resolve(self: *const Scheme, theme: Theme, lang: ?Language, role: Role) u24 {
    return self.attribute(theme, lang, role, "color") orelse role.default(theme);
}
pub fn fontStyle(self: *const Scheme, theme: Theme, lang: ?Language, role: Role) FontStyle {
    return .{
        .bold = self.attribute(theme, lang, role, "bold") orelse false,
        .italic = self.attribute(theme, lang, role, "italic") orelse (role.base() == .comment),
    };
}
pub const Palette = struct {
    rgb: [count]UI.controls.Color,
    fonts: [count]FontStyle,
    pub fn color(self: *const Palette, role: Role) UI.controls.Color {
        return self.rgb[@backingInt(role)];
    }
    pub fn font(self: *const Palette, role: Role) FontStyle {
        return self.fonts[@backingInt(role)];
    }
};
pub fn palette(self: *const Scheme, theme: Theme, lang: Language) Palette {
    var result: Palette = undefined;
    for (std.meta.tags(Role)) |role| {
        result.rgb[@backingInt(role)] = UI.controls.rgb(self.resolve(theme, lang, role));
        if (role.isBackground()) {
            const opacity = self.rule(theme, lang, role).opacityPercent();
            result.rgb[@backingInt(role)][3] = @as(f32, @floatFromInt(opacity)) / 100;
            result.fonts[@backingInt(role)] = .{};
        } else result.fonts[@backingInt(role)] = self.fontStyle(theme, lang, role);
    }
    return result;
}

// Persist only actual overrides, keyed by stable names (never enum numbers).
fn writeGroup(writer: anytype, name: []const u8, values: *const Overrides) !void {
    var started = false;
    for (values, std.meta.tags(Role)) |v, role| {
        if (v.empty()) continue;
        if (!started) {
            try writer.objectField(name);
            try writer.beginObject();
            started = true;
        }
        var buf: [7]u8 = undefined;
        try writer.objectField(@tagName(role));
        const object = v.bold != null or v.italic != null or v.opacity != null;
        if (object) try writer.beginObject();
        if (v.color) |hex| {
            if (object) try writer.objectField("color");
            try writer.write(std.fmt.bufPrint(&buf, "#{X:0>6}", .{hex}) catch unreachable);
        }
        inline for (.{ "bold", "italic", "opacity" }) |field| {
            if (@field(v, field)) |on| {
                try writer.objectField(field);
                try writer.write(on);
            }
        }
        if (object) try writer.endObject();
    }
    if (started) try writer.endObject();
}
pub fn jsonStringify(self: *const Scheme, writer: anytype) !void {
    try writer.beginObject();
    for (&self.profiles, std.meta.tags(Theme)) |*profile, theme| {
        try writer.objectField(@tagName(theme));
        try writer.beginObject();
        try writeGroup(writer, "common", &profile.shared);
        for (std.meta.tags(Language)) |lang| try writeGroup(writer, @tagName(lang), profile.group(lang));
        try writer.endObject();
    }
    try writer.endObject();
}
pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Scheme {
    var result: Scheme = .{};
    const root = try std.json.Value.jsonParse(a, source, options);
    if (root != .object) return result;
    for (std.meta.tags(Theme)) |theme| {
        const profile = root.object.get(@tagName(theme)) orelse continue;
        if (profile != .object) continue;
        var groups = profile.object.iterator();
        while (groups.next()) |entry| {
            const key = entry.key_ptr.*;
            const lang: ?Language = if (std.mem.eql(u8, key, "common")) null else std.meta.stringToEnum(Language, key) orelse continue;
            if (entry.value_ptr.* != .object) continue;
            for (std.meta.tags(Role)) |role| {
                if (!belongs(lang, role)) continue;
                const value = entry.value_ptr.object.get(@tagName(role)) orelse continue;
                if (value == .string) result.set(theme, lang, role, UI.ColorPicker.parseHex(value.string));
                if (value != .object) continue;
                var item = Rule{};
                if (value.object.get("color")) |hex| {
                    if (hex == .string) item.color = UI.ColorPicker.parseHex(hex.string);
                }
                if (value.object.get("opacity")) |opacity| {
                    if (opacity == .integer and opacity.integer >= 0 and opacity.integer <= 100)
                        item.opacity = @intCast(opacity.integer);
                }
                inline for (.{ "bold", "italic" }) |field| {
                    if (value.object.get(field)) |on| {
                        if (on == .bool) @field(item, field) = on.bool;
                    }
                }
                result.setRule(theme, lang, role, item);
            }
        }
    }
    return result;
}

test "syntax colors inherit across role and language, but never across themes" {
    const t = std.testing;
    var s: Scheme = .{};
    s.set(.dark, null, .keyword, 0x123456);
    try t.expectEqual(0x123456, s.resolve(.dark, .zig, .zig_comptime));
    try t.expectEqual(0x0f54d6, s.resolve(.light, .zig, .zig_comptime));
    s.set(.dark, .zig, .keyword, 0x876543);
    s.set(.dark, .zig, .zig_comptime, 0x001abc);
    try t.expectEqual(0x001abc, s.resolve(.dark, .zig, .zig_comptime));
    try t.expectEqual(0x876543, s.resolve(.dark, .zig, .zig_error));
    try t.expectEqual(0x123456, s.resolve(.dark, .cpp, .cpp_template));
    s.set(.light, .xml, .markup_tag, 0x12abcd);
    try t.expect(s.override(.light, .html, .markup_tag) == null);
    s.set(.dark, .markdown, .markdown_link, 0x445566);
    s.setRule(.dark, null, .keyword, .{ .color = 0x123456, .bold = true });
    s.setRule(.dark, .zig, .zig_error, .{ .italic = true });
    try t.expect(s.fontStyle(.dark, .zig, .zig_error).bold and s.fontStyle(.dark, .zig, .zig_error).italic);
    try t.expect(!s.fontStyle(.light, .zig, .zig_error).bold);
    try t.expect(s.fontStyle(.dark, .zig, .comment).italic);
    s.setRule(.dark, .zig, .comment, .{ .italic = false });
    s.set(.dark, .zig, .comment, 0xaabbcc);
    try t.expect(!s.fontStyle(.dark, .zig, .comment).italic);
    try t.expect(s.fontStyle(.dark, .rust, .comment).italic);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, s, .{});
    defer t.allocator.free(encoded);
    const read = try std.json.parseFromSlice(Scheme, t.allocator, encoded, .{});
    defer read.deinit();
    try t.expectEqualDeep(s, read.value);
    s.set(.dark, .zig, .zig_comptime, null);
    try t.expectEqual(0x876543, s.resolve(.dark, .zig, .zig_comptime));
    s.set(.dark, .zig, .keyword, null);
    try t.expectEqual(0x123456, s.resolve(.dark, .zig, .zig_comptime));
}

test "comptime background is a Zig-only color with independent opacity and theme defaults" {
    const t = std.testing;
    const role = Role.zig_comptime_background;
    var s: Scheme = .{};
    try t.expect(belongs(.zig, role) and !belongs(null, role) and !belongs(.cpp, role));
    const dark = s.palette(.dark, .zig).color(role);
    const light = s.palette(.light, .zig).color(role);
    try t.expect(dark[2] > dark[0] and light[2] > light[0] and dark[3] > 0.20);
    s.set(.dark, .zig, .zig_comptime, 0x333333);
    try t.expectEqualDeep(dark, s.palette(.dark, .zig).color(role));
    s.setRule(.dark, .zig, role, .{ .opacity = 42, .bold = true });
    s.set(.dark, .zig, role, 0x224466);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, s, .{});
    defer t.allocator.free(encoded);
    const read = try std.json.parseFromSlice(Scheme, t.allocator, encoded, .{});
    defer read.deinit();
    try t.expectEqualDeep(Rule{ .color = 0x224466, .opacity = 42 }, read.value.rule(.dark, .zig, role));
    try t.expectEqualDeep(UI.controls.alpha(UI.controls.rgb(0x224466), 0.42), read.value.palette(.dark, .zig).color(role));
    try t.expectEqualDeep(light, read.value.palette(.light, .zig).color(role));
    s.setRule(.dark, .zig, role, .{});
    try t.expectEqualDeep(dark, s.palette(.dark, .zig).color(role));
}

test "language color roles preserve token identity" {
    for ([_]struct { Language, []const u8, Role }{
        .{ .zig, "comptime", .zig_comptime },            .{ .cpp, "#include", .preprocessor },                     .{ .java, "@Test", .java_annotation },
        .{ .python, "@classmethod", .python_decorator }, .{ .python, "self", .python_self },                       .{ .c, "#define", .preprocessor },
        .{ .zon, ".key = true", .zon_key },              .{ .zss, "color: #223344", .zss_property },               .{ .python, "# class", .comment },
        .{ .toml, "[package]", .toml_table },            .{ .toml, "\"path\" = 12", .toml_key },                   .{ .json, "\"path\": 12", .json_key },
        .{ .html, "<section id=\"z\">", .markup_tag },   .{ .xml, "<ui:Dock/>", .markup_tag },                     .{ .css, ".title {", .css_selector },
        .{ .css, "border-radius: 3px;", .css_property }, .{ .markdown, "# Chapter", .markdown_heading },           .{ .markdown, "[docs](a.md)", .markdown_link },
        .{ .cmake, "function (main)", .cmake_command },  .{ .cmake, "${SRC}", .cmake_variable },                   .{ .yaml, "port: 8080", .yaml_key },
        .{ .yaml, "&default", .yaml_anchor },            .{ .assembly, "main:", .assembly_label },                 .{ .assembly, "MOV AX, 12", .assembly_instruction },
        .{ .assembly, "%rax", .assembly_register },      .{ .go, "make([]byte, 8)", .go_builtin },                 .{ .rust, "'session", .rust_lifetime },
        .{ .rust, "println!(\"ok\")", .rust_macro },     .{ .csharp, "public record Info", .csharp_modifier },     .{ .csharp, "#region", .preprocessor },
        .{ .shell, "$HOME", .script_variable },          .{ .powershell, "Write-Output", .script_command },        .{ .powershell, "-Path", .powershell_parameter },
        .{ .csv, "\"full,name\",id", .csv_header },      .{ .csv, ",", .csv_separator },                           .{ .typescript, "@Component", .typescript_decorator },
        .{ .gradle, "dependencies {", .gradle_block },   .{ .maven, "$" ++ "{project.version}", .maven_property }, .{ .mlir, "arith.addi", .ir_opcode },
        .{ .mir, "$rax", .ir_local },                    .{ .llvm_ir, "@render()", .ir_global },
    }) |case| {
        var lexer: syntax.Lexer = .{ .lang = case[0], .line = case[1] };
        var role: Role = .normal;
        while (lexer.next()) |tok| {
            role = classify(case[0], case[1], tok);
            if (role != .punctuation) break;
        }
        try std.testing.expectEqual(case[2], role);
    }
}
