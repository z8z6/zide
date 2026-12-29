//! Shared, file-coordinate inspector for PE sections/directories and ELF
//! sections/program headers. The same information survives a narrow dock.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Info = @import("../../editor/binary/info.zig");
const Section = Info.Section;
const rect = ui.rect;
pub const Kind = enum { section, program, directory };

pub fn perms(c: ui.Canvas, s: *const Section) ![]const u8 {
    return c.format("{c}{c}{c}", .{ if (s.readable) @as(u8, 'R') else '-', if (s.writable) @as(u8, 'W') else '-', if (s.executable) @as(u8, 'X') else '-' });
}

pub fn attributes(c: ui.Canvas, info: *const Info, s: *const Section, kind: Kind) ![]const u8 {
    if (kind == .directory) return if (s.index == 4) "WIN_CERTIFICATE" else "IMAGE_DATA_DIRECTORY";
    const elf = info.format == .elf64 or info.format == .elf32;
    if (elf and kind == .section and !info.segments) {
        const ty = Info.elfType(s.tag) orelse try c.format("0x{X}", .{s.tag});
        return c.format("{s}   {s}", .{ ty, try perms(c, s) });
    }
    if (kind == .program or info.segments) return perms(c, s);
    const ty = if (s.flags & 0x20 != 0) "CODE" else if (s.flags & 0x40 != 0) "DATA" else if (s.flags & 0x80 != 0) "BSS" else "COFF";
    return c.format("{s}   {s}", .{ ty, try perms(c, s) });
}

pub fn mapNames(c: ui.Canvas, info: *const Info, s: *const Section, kind: Kind) ![]const u8 {
    if (info.segments or (kind == .section and info.programs.items.len == 0)) return "";
    const set = if (kind == .section) info.programs.items else info.sections.items;
    var names: std.ArrayList(u8) = .empty;
    for (set) |*other| {
        const area = if (kind == .section) other else s;
        const inner = if (kind == .section) s else other;
        if (kind == .directory) {
            if (s.size == 0 or s.offset < other.offset or s.offset - other.offset >= other.size) continue;
        } else {
            if (area.address == null or inner.address == null or inner.address.? < area.address.?) continue;
            const delta = inner.address.? - area.address.?;
            if (delta >= area.virtual_size or inner.virtual_size > area.virtual_size - delta) continue;
            if (inner.size > 0 and (inner.offset < area.offset or inner.offset - area.offset >= area.size or inner.size > area.size - (inner.offset - area.offset))) continue;
        }
        if (names.items.len != 0) try names.appendSlice(c.scratch, "   ");
        if (names.items.len > 300) {
            try names.appendSlice(c.scratch, "…");
            break;
        }
        try names.appendSlice(c.scratch, other.name());
    }
    return names.items;
}

pub fn location(c: ui.Canvas, info: *const Info, s: *const Section) ![]const u8 {
    const address = s.address orelse return "—";
    return c.format("{s} 0x{X}", .{ if (info.image_base != null) "RVA" else "VA", address });
}

pub fn detail(c: ui.Canvas, b: ui.Rect, info: *const Info, s: *const Section, kind: Kind) !void {
    if (b.height < 40 or b.width < 80) return;
    const p = c.colors();
    const x = b.x + 10;
    try c.fill(b, ui.alpha(p.sub, 0.047), 0);
    try c.hline(b.x, b.y, b.width, p.line);
    const meta = try attributes(c, info, s, kind);
    const title = try c.format("#{d}  {s}    {s}", .{ s.index, s.name(), meta });
    const jump = rect(ui.right(b) - 35, b.y + 2, 26, 22);
    const code: ?usize = if (kind == .program or info.segments) info.programCode(s) else if (kind == .section and info.codeRange(s) != null) s.offset else null;
    const reserved: f32 = if (code != null) 80 else 52;
    try c.fittedTitle(rect(x, b.y + 1, b.width - reserved, 24), title, 12, .code, if (s.executable) p.sky else p.ink);
    if (code) |at| try c.flatTool(rect(jump.x - 28, jump.y, jump.width, jump.height), .{ .binary = .{ .code = at } }, .instructions, translate(.open_file_disassembly), false);
    try c.flatTool(jump, .{ .binary = .{ .record = s.header } }, .crosshair, try c.format("{s}  0x{X}", .{ translate(.go_to_table_record), s.header }), false);
    const disk = if (s.size != 0) try c.format("0x{X}   {d} B", .{ s.offset, s.size }) else "—";
    const mapped = try location(c, info, s);
    const flags = if (kind == .directory) try c.format("{s}  0x{X}", .{ translate(.header_offset), s.header }) else try c.format("{s}  0x{X}    {s}  {d}", .{ translate(.flags), s.flags, translate(.align_label), s.alignment });
    const extra = try mapNames(c, info, s, kind);
    const wide = b.width >= 425;
    const lines = [_][]const u8{
        if (wide) try c.format("{s}  {s}    ·    {s}   {d} B", .{ translate(.file), disk, mapped, s.virtual_size }) else try c.format("{s}  {s}", .{ translate(.file), disk }),
        if (wide) flags else try c.format("{s}   {d} B", .{ mapped, s.virtual_size }),
        if (!wide) flags else if (extra.len > 0) extra else if (s.physical) |addr|
            try c.format("PA 0x{X}    ·    {s}  0x{X}", .{ addr, translate(.header_offset), s.header })
        else if (s.stride != 0 or s.link != 0) try c.format("sh_link  {d}     sh_entsize  {d}", .{ s.link, s.stride }) else if (info.file_alignment != 0) try c.format("{s}  0x{X}     FileAlign  {d}", .{ translate(.header_offset), s.header, info.file_alignment }) else try c.format("{s}  0x{X}", .{ translate(.header_offset), s.header }),
        if (wide) "" else extra,
    };
    for (lines, 0..) |text, i| {
        const line = rect(x, b.y + 24 + 18 * ui.f(i), b.width - 20, 18);
        if (text.len == 0 or ui.bottom(line) > ui.bottom(b)) break;
        try c.fittedTitle(line, text, 11, .code, if (i == 0) p.sub else p.muted);
        _ = try c.hit(line, .block, text);
    }
}
