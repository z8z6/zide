//! Only the user's data/config directory selects executables. Neither
//! settings in a repository nor per-project caches can launch a formatter.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const path = std.fs.path;
pub const Language = @import("../languages/registry.zig").Language;
const Edits = @import("edits.zig");
const Settings = @This();

pub const Provider = enum { auto, builtin, lsp, external, off };
pub const Field = enum { executable, arguments, config_file, lsp_options };
pub const Config = struct {
    provider: Provider = .auto,
    indent: u8 = 2,
    spaces: bool = true,
    trim_trailing: bool = false,
    final_newline: bool = true,
    executable: []const u8 = "",
    arguments: []const u8 = "",
    config_file: []const u8 = "",
    lsp_options: []const u8 = "",

    pub fn resolved(self: Config, lang: Language) Provider {
        if (self.provider != .auto) return self.provider;
        return switch (lang) {
            .c, .cpp, .java, .toml, .css, .html, .yaml, .xml, .cmake, .go, .rust, .csharp, .typescript, .gradle, .maven => .lsp,
            else => .builtin,
        };
    }

    pub fn options(self: Config) Edits.Options {
        return .{
            .tabSize = self.indent,
            .insertSpaces = self.spaces,
            .trimTrailingWhitespace = self.trim_trailing,
            .insertFinalNewline = self.final_newline,
        };
    }

    pub fn get(self: Config, field: Field) []const u8 {
        return switch (field) {
            inline else => |tag| @field(self, @tagName(tag)),
        };
    }

    pub fn set(self: *Config, field: Field, value: []const u8) void {
        switch (field) {
            inline else => |tag| @field(self, @tagName(tag)) = value,
        }
    }

    pub fn clone(self: Config, a: Allocator) !Config {
        var copy = self;
        for (std.meta.tags(Field)) |field| copy.set(field, try a.dupe(u8, self.get(field)));
        return copy;
    }

    fn validate(self: Config, scratch: Allocator) !void {
        if (self.indent == 0 or self.indent > 8) return error.InvalidIndentation;
        for (std.meta.tags(Field)) |field| {
            const value = self.get(field);
            if (value.len == 0) continue;
            if (value.len > 16384 or !std.unicode.utf8ValidateSlice(value) or std.mem.findAny(u8, value, "\x00\r\n") != null) return error.InvalidFormatterSettings;
            switch (field) {
                .config_file, .executable => {
                    if (!path.isAbsolute(value) or std.mem.findScalar(u8, value, '"') != null) return error.InvalidFormatterPath;
                    if (field == .executable and !std.ascii.eqlIgnoreCase(path.extension(value), ".exe")) return error.InvalidFormatterPath;
                },
                .lsp_options => _ = try Edits.parameters(scratch, self.options(), self.lsp_options),
                .arguments => {},
            }
        }
    }
};

/// Only explicitly changed fields override global defaults. Choosing a
/// formatter for a single language must not freeze its indentation policy.
const Override = struct {
    provider: ?Provider = null,
    indent: ?u8 = null,
    spaces: ?bool = null,
    trim_trailing: ?bool = null,
    final_newline: ?bool = null,
    executable: ?[]const u8 = null,
    arguments: ?[]const u8 = null,
    config_file: ?[]const u8 = null,
    lsp_options: ?[]const u8 = null,

    fn merge(self: Override, global: Config) Config {
        var cfg = global;
        inline for (@typeInfo(Config).@"struct".field_names) |name| {
            if (@field(self, name)) |value| @field(cfg, name) = value;
        }
        return cfg;
    }

    fn update(self: *Override, previous: Config, next: Config, global: Config) void {
        inline for (@typeInfo(Config).@"struct".field_names) |name| {
            const value = @field(next, name);
            const before = @field(previous, name);
            const base = @field(global, name);
            const string = @TypeOf(value) == []const u8;
            if (if (string) !std.mem.eql(u8, before, value) else before != value) {
                @field(self, name) = if (if (string) std.mem.eql(u8, value, base) else value == base) null else value;
            }
        }
    }
};

const Values = struct {
    global: Config = .{},
    languages: std.enums.EnumFieldStruct(Language, ?Override, @as(?Override, null)) = .{},
};
values: Values = .{},
arena: std.heap.ArenaAllocator.State = .{},

pub fn deinit(self: *Settings, a: Allocator) void {
    self.arena.promote(a).deinit();
    self.* = .{};
}

pub fn customized(self: *const Settings, lang: Language) bool {
    return switch (lang) {
        inline else => |tag| @field(self.values.languages, @tagName(tag)) != null,
    };
}

pub fn get(self: *const Settings, lang: ?Language) Config {
    const global = self.values.global;
    const override = switch (lang orelse return global) {
        inline else => |tag| @field(self.values.languages, @tagName(tag)) orelse return global,
    };
    return override.merge(global);
}

fn init(a: Allocator, values: Values) !Settings {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    var validation = std.heap.ArenaAllocator.init(a);
    defer validation.deinit();
    var owned = values;
    try values.global.validate(validation.allocator());
    owned.global = try values.global.clone(arena.allocator());
    inline for (comptime std.meta.tags(Language)) |lang| {
        if (@field(owned.languages, @tagName(lang))) |*v| {
            try v.merge(values.global).validate(validation.allocator());
            inline for (comptime std.meta.tags(Field)) |field| {
                if (@field(v, @tagName(field))) |bytes| @field(v, @tagName(field)) = try arena.allocator().dupe(u8, bytes);
            }
        }
    }
    return .{ .arena = arena.state, .values = owned };
}

pub fn changed(self: *const Settings, a: Allocator, lang: ?Language, config: ?Config) !Settings {
    var next = self.values;
    if (lang) |language| {
        const target = switch (language) {
            inline else => |tag| &@field(next.languages, @tagName(tag)),
        };
        if (config) |value| {
            var record = target.* orelse Override{};
            record.update(self.get(language), value, self.values.global);
            target.* = if (std.meta.eql(record, Override{})) null else record;
        } else target.* = null;
    } else next.global = config orelse .{};
    return init(a, next);
}

const file = @import("../storage/config_file.zig"){
    .name = "formatters.json",
    .invalid = error.InvalidFormatterSettings,
    .max_bytes = 2 * 1024 * 1024,
    .emit_nulls = false,
};

pub fn read(a: Allocator, io: Io, dir: []const u8) !?Settings {
    const parsed = try file.read(Values, a, io, dir, null) orelse return null;
    defer parsed.deinit();
    return try init(a, parsed.value);
}

pub fn write(self: *const Settings, a: Allocator, io: Io, dir: []const u8) !void {
    try file.write(a, io, dir, self.values);
}

test "formatters round trip by language, including those sharing a server" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    defer a.free(dir);
    const initial = Settings{};
    var first = try initial.changed(a, .c, .{ .provider = .lsp, .indent = 3, .lsp_options = "{\"columnLimit\":72}" });
    defer first.deinit(a);
    var next = try first.changed(a, .cpp, .{
        .provider = .external,
        .executable = "E:\\Tools\\clang-format.exe",
        .arguments = "--style=file:{config} --assume-filename={file}",
        .config_file = "E:\\My Code\\.clang-format",
    });
    defer next.deinit(a);
    try next.write(a, t.io, dir);
    var loaded = (try read(a, t.io, dir)).?;
    defer loaded.deinit(a);
    try t.expectEqual(.auto, loaded.get(.rust).provider);
    try t.expectEqual(.external, loaded.get(.cpp).provider);
    try t.expectEqualStrings("E:\\My Code\\.clang-format", loaded.get(.cpp).config_file);
    try t.expectEqual(3, loaded.get(.c).indent);
    try t.expectEqual(2, loaded.get(.cpp).indent);
    var global = try loaded.changed(a, null, .{ .indent = 6, .spaces = false });
    defer global.deinit(a);
    try t.expectEqual(.external, global.get(.cpp).provider);
    try t.expectEqual(6, global.get(.cpp).indent);
    try t.expectEqual(3, global.get(.c).indent);
    try t.expect(!global.get(.c).spaces);
    try t.expectEqual(2, initial.get(.go).indent);
    try t.expect(initial.get(.go).spaces);
    try t.expectEqualStrings(first.get(.c).lsp_options, loaded.get(.c).lsp_options);
    try t.expectError(error.InvalidFormatterPath, loaded.changed(a, .python, .{ .executable = "local.exe" }));
    try t.expectError(error.InvalidIndentation, loaded.changed(a, .json, .{ .indent = 9 }));
    try t.expectError(error.InvalidFormatterOptions, loaded.changed(a, .json, .{ .lsp_options = "{oops}" }));
    var reset = try loaded.changed(a, .cpp, null);
    defer reset.deinit(a);
    try t.expectEqual(.auto, reset.get(.cpp).provider);
    try t.expectEqual(.lsp, reset.get(.c).provider);
}
