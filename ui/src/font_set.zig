//! A desktop shares immutable font files across its swapchains. Font choice
//! is shared too, but each renderer keys its own glyphs by the physical face.
const std = @import("std");
const Font = @import("zide_ui").TrueType;
const Draw = @import("zide_ui").Draw;
const Set = @This();

const Face = struct {
    mapping: std.Io.File.MemoryMap,
    font: Font,
    file: []const u8,

    fn load(process: std.process.Init, names: []const []const u8) !?Face {
        const dir = process.environ_map.get("WINDIR") orelse return null;
        for (names) |name| {
            const path = try std.fs.path.join(process.gpa, &.{ dir, "Fonts", name });
            defer process.gpa.free(path);
            const file = std.Io.Dir.cwd().openFile(process.io, path, .{}) catch continue;
            defer file.close(process.io);
            const len = file.length(process.io) catch continue;
            if (len == 0 or len > 64 * 1024 * 1024) continue;
            // TrueType only borrows slices. Fault in the tables and glyphs that we
            // actually use, especially for large CJK collections.
            var mapping = file.createMemoryMap(process.io, .{
                .len = @intCast(len),
                .protection = .{ .read = true },
                .populate = false,
            }) catch |err| {
                if (err == error.OutOfMemory) return err;
                continue;
            };
            const font = Font.open(mapping.memory) catch {
                mapping.destroy(process.io);
                continue;
            };
            return .{ .mapping = mapping, .font = font, .file = name };
        }
        return null;
    }
};

const Slot = enum { cjk, regular, strong, mono, simhei, consolas, courier };
const count = @typeInfo(Slot).@"enum".field_names.len;
io: std.Io,
faces: [count]?Face = @splat(null),
variants: [count][3]?Face = @splat(@splat(null)),
variants_loaded: [count]bool = @splat(false),
current: Draw.Fonts = .{},

pub fn create(process: std.process.Init) !*Set {
    const self = try process.gpa.create(Set);
    self.* = .{ .io = process.io };
    errdefer self.destroy(process.gpa);
    self.faces[@backingInt(Slot.cjk)] = try Face.load(process, &.{ "msyh.ttc", "simhei.ttf", "NotoSansSC-VF.ttf" }) orelse return error.NoSampleFont;
    self.faces[@backingInt(Slot.regular)] = try Face.load(process, &.{ "segoeui.ttf", "arial.ttf" });
    self.faces[@backingInt(Slot.strong)] = try Face.load(process, &.{ "seguisb.ttf", "segoeuib.ttf", "arialbd.ttf" });
    self.faces[@backingInt(Slot.mono)] = try Face.load(process, &.{ "CascadiaMono.ttf", "consola.ttf", "cour.ttf" });
    try self.loadVariants(process, .mono);
    return self;
}

pub fn destroy(self: *Set, allocator: std.mem.Allocator) void {
    for (&self.faces) |*face| if (face.*) |*f| f.mapping.destroy(self.io);
    for (&self.variants) |*group| {
        for (group) |*face| if (face.*) |*f| f.mapping.destroy(self.io);
    }
    allocator.destroy(self);
}

fn ensure(self: *Set, process: std.process.Init, slot: Slot, file: []const u8) !void {
    const face = &self.faces[@backingInt(slot)];
    if (face.* == null) face.* = try Face.load(process, &.{file}) orelse return error.FontUnavailable;
    try self.loadVariants(process, slot);
}

fn loadVariants(self: *Set, process: std.process.Init, slot: Slot) !void {
    const i = @backingInt(slot);
    if (self.variants_loaded[i]) return;
    const base = self.faces[i] orelse return;
    const files: [3][]const u8 = if (std.mem.eql(u8, base.file, "consola.ttf"))
        .{ "consolab.ttf", "consolai.ttf", "consolaz.ttf" }
    else if (std.mem.eql(u8, base.file, "cour.ttf"))
        .{ "courbd.ttf", "couri.ttf", "courbi.ttf" }
    else if (std.mem.eql(u8, base.file, "CascadiaMono.ttf"))
        .{ "CascadiaMono-Bold.ttf", "CascadiaMonoItalic.ttf", "CascadiaMono-BoldItalic.ttf" }
    else
        return;
    for (files, &self.variants[i]) |name, *variant| {
        if (variant.* == null) variant.* = try Face.load(process, &.{name});
    }
    self.variants_loaded[i] = true;
}

pub fn styled(self: *const Set, i: usize, style: Draw.FontStyle) struct { font: *const Font, synthetic: Draw.FontStyle } {
    const bits: u2 = @bitCast(style);
    if (bits != 0) {
        if (self.variants[i][bits - 1]) |*f| return .{ .font = &f.font, .synthetic = .{} };
        if (style.bold and style.italic) {
            if (self.variants[i][1]) |*f| return .{ .font = &f.font, .synthetic = .{ .bold = true } };
            if (self.variants[i][0]) |*f| return .{ .font = &f.font, .synthetic = .{ .italic = true } };
        }
    }
    return .{ .font = self.get(i), .synthetic = style };
}

/// Load optional faces only when requested. A failed selection keeps both
/// previous choices, including those in already detached windows.
pub fn select(self: *Set, process: std.process.Init, fonts: Draw.Fonts) !void {
    if (fonts.ui == .simhei) try self.ensure(process, .simhei, "simhei.ttf");
    switch (fonts.editor) {
        .auto => {},
        .consolas => try self.ensure(process, .consolas, "consola.ttf"),
        .courier => try self.ensure(process, .courier, "cour.ttf"),
    }
    self.current = fonts;
}

pub fn index(self: *const Set, role: Draw.Face, cp: u21) u8 {
    const slot: Slot = switch (role) {
        .editor => if (cp >= 0x2e80) .cjk else switch (self.current.editor) {
            .auto => .mono,
            .consolas => .consolas,
            .courier => .courier,
        },
        // Numeric readouts and terminals keep the same column metrics
        // regardless of the user's document font.
        .code => if (cp >= 0x2e80) .cjk else .mono,
        .ui, .strong, .display => switch (self.current.ui) {
            .system => if (cp >= 0x2e80) .cjk else if (role == .ui) .regular else .strong,
            .yahei => .cjk,
            .simhei => .simhei,
        },
    };
    return @backingInt(slot);
}

pub fn fallback(self: *const Set) *const Font {
    return &self.faces[@backingInt(Slot.cjk)].?.font;
}

pub fn get(self: *const Set, i: usize) *const Font {
    return if (self.faces[i]) |*face| &face.font else self.fallback();
}
