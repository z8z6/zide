//! A page contains only source offsets and measured geometry. A document may
//! move or reallocate its UTF-8 buffer without leaving dangling slices here.
const std = @import("std");
const ui = @import("../interface.zig");
const kit = @import("zide_ui");
const Doc = @import("../../editor/document.zig");
const Scheme = @import("../../editor/colors.zig");
const syntax = @import("../../editor/syntax.zig");
const md = @import("../../editor/markdown.zig");
const Allocator = std.mem.Allocator;
const Page = @This();
const Images = @import("markdown_images.zig");

const Range = struct {
    start: u32 = 0,
    len: u32 = 0,

    fn of(doc: *const Doc, s: []const u8) Range {
        if (s.len == 0) return .{};
        const start = @intFromPtr(s.ptr) - @intFromPtr(doc.text().ptr);
        std.debug.assert(start + s.len <= doc.text().len);
        return .{ .start = @intCast(start), .len = @intCast(s.len) };
    }

    pub fn bytes(self: Range, doc: *const Doc) []const u8 {
        return doc.text()[self.start..][0..self.len];
    }
};

pub const Run = struct {
    text: Range,
    link: Range,
    x: f32,
    y: f32,
    width: f32,
    size: f32,
    style: md.Style,
    role: Scheme.Role,
    image: ?*const kit.Image = null,
    image_height: f32 = 0,
};

pub const Block = struct {
    row: usize,
    first: usize,
    count: usize = 0,
    y: f32,
    height: f32,
    leading: f32,
    inset: f32 = 0,
    continuation: f32 = 0,
    marker: Range = .{},
    kind: md.Kind,
    level: usize = 0,
    checked: bool = false,
    lang: syntax.Language = .plain,
    columns: usize = 1,
    header: bool = false,

    pub fn bottom(self: Block) f32 {
        return self.y + self.height;
    }
};

file: ?u64 = null,
revision: ?u64 = null,
width: f32 = 0,
height: f32 = 0,
zoom: f32 = 1,
dpi: f32 = 1,
blocks: std.ArrayList(Block) = .empty,
runs: std.ArrayList(Run) = .empty,
headings: std.ArrayList(usize) = .empty,
truncated: bool = false,

pub fn deinit(self: *Page, a: Allocator) void {
    self.blocks.deinit(a);
    self.runs.deinit(a);
    self.headings.deinit(a);
    self.* = .{};
}

pub fn matches(self: *const Page, doc: *const Doc, file: u64, width: f32, zoom: f32, dpi: f32) bool {
    return self.file == file and self.revision == doc.revision and self.width == width and self.zoom == zoom and self.dpi == dpi;
}

pub fn update(self: *Page, a: Allocator, doc: *const Doc, file: u64, c: ui.Canvas, width: f32, zoom: f32) !void {
    return self.layoutPage(a, doc, file, c, width, zoom, null);
}

pub fn layoutPage(self: *Page, a: Allocator, doc: *const Doc, file: u64, c: ui.Canvas, width: f32, zoom: f32, images: ?Images.Source) !void {
    if (self.matches(doc, file, width, zoom, c.scale)) return;
    if (images) |source| source.cache.begin(a, file);
    defer if (images) |source| source.cache.finish();
    self.blocks.clearRetainingCapacity();
    self.runs.clearRetainingCapacity();
    self.headings.clearRetainingCapacity();
    self.file = null;
    self.width = width;
    self.zoom = zoom;
    self.dpi = c.scale;
    self.height = 22 * zoom;
    self.truncated = false;
    var builder = Builder{ .images = images, .doc = doc, .a = a, .c = c, .page = self, .width = width, .z = zoom };
    defer builder.spans.deinit(a);
    builder.layout() catch |err| switch (err) {
        error.PreviewLimit => self.truncated = true,
        else => return err,
    };
    self.height += 36 * zoom;
    self.file = file;
    self.revision = doc.revision;
}

/// The enclosing block, or the preceding one in a whitespace gap.
pub fn at(self: *const Page, comptime key: enum { row, y }, value: anytype) usize {
    var lo: usize = 0;
    var hi = self.blocks.items.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (@field(self.blocks.items[mid], @tagName(key)) <= value) lo = mid else hi = mid;
    }
    return lo;
}

pub fn nextHeading(self: *const Page, row: usize) usize {
    var lo: usize = 0;
    var hi = self.headings.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.blocks.items[self.headings.items[mid]].row <= row) lo = mid + 1 else hi = mid;
    }
    return lo;
}

// Adjacent source rows can share a visual line at a soft break.
pub fn firstVisible(self: *const Page, y: f32) usize {
    var lo: usize = 0;
    var hi = self.blocks.items.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.blocks.items[mid].bottom() <= y) lo = mid + 1 else hi = mid;
    }
    return lo;
}

fn language(info: []const u8) syntax.Language {
    if (info.len == 0) return .plain;
    for (std.meta.tags(syntax.Language)) |lang| {
        if (std.ascii.eqlIgnoreCase(info, @tagName(lang)) or std.ascii.eqlIgnoreCase(info, lang.label())) return lang;
    }
    if (std.ascii.eqlIgnoreCase(info, "bash")) return .shell;
    var buf: [48]u8 = undefined;
    return .detect(std.fmt.bufPrint(&buf, "code.{s}", .{info}) catch return .plain);
}

const Builder = struct {
    images: ?Images.Source,
    doc: *const Doc,
    a: Allocator,
    c: ui.Canvas,
    page: *Page,
    width: f32,
    z: f32,
    spans: std.ArrayList(md.Span) = .empty,
    paragraph_end: f32 = 0,

    fn layout(self: *Builder) !void {
        var reader = md.Reader{ .doc = self.doc };
        while (reader.next()) |b| {
            const prev = self.page.blocks.getLastOrNull();
            if (prev) |p| {
                const adjacent = p.row + 1 == b.row;
                if (!adjacent or p.kind != .paragraph or b.kind != .paragraph) self.paragraph_end = 0;
                const gap: f32 = if (b.kind == .heading) 19 else if (!adjacent) 12 else switch (b.kind) {
                    .paragraph => if (p.kind == .paragraph) 0 else 6,
                    .quote => if (p.kind == .quote) 0 else 7,
                    .bullet, .task, .ordered => 3,
                    else => 8,
                };
                self.page.height += gap * self.z;
            }
            switch (b.kind) {
                .code => try self.fence(b),
                .table => try self.table(b),
                else => try self.prose(b),
            }
        }
    }

    fn start(self: *Builder, kind: md.Kind, row: usize, leading: f32) !*Block {
        if (self.page.blocks.items.len >= 65536) return error.PreviewLimit;
        const block = try self.page.blocks.addOne(self.a);
        block.* = .{
            .kind = kind,
            .row = row,
            .first = self.page.runs.items.len,
            .y = self.page.height,
            .leading = leading,
            .height = leading,
        };
        if (kind == .heading) try self.page.headings.append(self.a, self.page.blocks.items.len - 1);
        return block;
    }

    fn finish(self: *Builder, block: *Block, height: f32) void {
        block.count = self.page.runs.items.len - block.first;
        block.height = height;
        self.page.height = block.bottom();
    }

    fn prose(self: *Builder, b: md.Block) !void {
        const sizes = [_]f32{ 0, if (self.width < 340) 24 else 28, 21, 18, 16, 15, 14 };
        const heading = b.kind == .heading;
        const size = (if (heading) sizes[b.level] else 14.5) * self.z;
        const leading = @ceil(size * (if (heading) @as(f32, 1.45) else 1.6));
        const block = try self.start(b.kind, b.row, leading);
        block.level = b.level;
        block.checked = b.checked;
        block.marker = Range.of(self.doc, b.marker);
        const indent = ui.f(@min(6, b.level)) * 17 * self.z;
        block.inset = @min(self.width * 0.48, switch (b.kind) {
            .ordered => indent + @max(23 * self.z, self.c.font(.ui, 13 * self.z).width(b.marker) + 7 * self.z),
            .bullet, .task => indent + 22 * self.z,
            .quote => (12 + 4 * ui.f(@min(4, b.level))) * self.z,
            else => 0,
        });
        if (b.kind == .rule) return self.finish(block, 10 * self.z);
        const pad: f32 = if (b.kind == .quote) 6 * self.z else 0;
        var line = Line.init(self, block, block.inset, pad, self.width - block.inset - pad, size);
        if (b.kind == .paragraph) {
            // Keep a separate hit target per source row, even when a soft
            // break places the start of this row on the previous baseline.
            const raw = self.doc.line(b.row);
            const slash = (raw.len - std.mem.trimEnd(u8, raw, "\\").len) % 2;
            const hard = slash == 1 or std.mem.endsWith(u8, raw, "  ");
            const offset = self.paragraph_end;
            line.x = offset;
            try line.rich(b.content[0 .. b.content.len - slash], false);
            if (offset > 0 and self.page.runs.items.len > block.first) {
                const runs = self.page.runs.items[block.first..];
                if (runs[0].y == 0) {
                    block.y -= leading;
                    block.continuation = offset;
                } else {
                    for (runs) |*r| r.y -= leading;
                    line.y -= leading;
                }
            }
            self.paragraph_end = if (hard or line.after_image) 0 else line.x + self.c.font(.ui, size).width(" ");
        } else try line.rich(b.content, heading);
        const underline: f32 = if (heading and b.level <= 2) 8 * self.z else 0;
        self.finish(block, line.y + leading + pad + underline);
    }

    fn fence(self: *Builder, b: md.Block) !void {
        const z = self.z;
        const lang = language(b.content);
        const header = try self.start(.code, b.row, 25 * z);
        header.lang = lang;
        header.header = true;
        header.marker = Range.of(self.doc, b.content);
        self.finish(header, if (b.content.len == 0) 9 * z else 28 * z);
        var state: syntax.Lexer.State = .normal;
        for (b.row + 1..b.end) |row| {
            const block = try self.start(.code, row, 20 * z);
            block.lang = lang;
            const pad = @min(13 * z, self.width / 6);
            var line = Line.init(self, block, pad, 0, self.width - pad * 2, 13 * z);
            const value = self.doc.line(row);
            if (lang == .plain or value.len > 32768) {
                try line.emit(.{ .value = value }, .normal);
            } else {
                var lexer = syntax.Lexer.forLine(lang, self.doc, row, state);
                var last: usize = 0;
                while (lexer.next()) |token| {
                    const role = Scheme.classify(lang, value, token);
                    try line.emit(.{ .value = value[last..token.end] }, role);
                    last = token.end;
                }
                state = lexer.state;
            }
            self.finish(block, line.y + block.leading);
        }
        const last = &self.page.blocks.items[self.page.blocks.items.len - 1];
        last.height += 9 * z;
        self.page.height = last.bottom();
    }

    fn table(self: *Builder, b: md.Block) !void {
        var divider = md.Cells.init(self.doc.line(b.row + 1));
        var columns: usize = 0;
        while (divider.next() != null) columns += 1;
        const z = self.z;
        // Very narrow panes can flow cells into additional lines.
        const across = @min(columns, @max(1, ui.index(self.width / (52 * z))));
        const w = self.width / ui.f(across);
        const pad = @min(9 * z, w * 0.12);
        for (b.row..b.end) |row| {
            if (row == b.row + 1) continue;
            const block = try self.start(.table, row, 20 * z);
            block.header = row == b.row;
            block.columns = across;
            var cells = md.Cells.init(self.doc.line(row));
            divider = md.Cells.init(self.doc.line(b.row + 1));
            var top: f32 = 5 * z;
            var height: f32 = 0;
            var col: usize = 0;
            while (cells.next()) |cell| : (col += 1) {
                const alignment = md.Cells.alignment(divider.next() orelse break);
                if (col != 0 and col % across == 0) top = height + 4 * z;
                var line = Line.init(self, block, ui.f(col % across) * w + pad, top, w - 2 * pad, 13.5 * z);
                line.alignment = alignment;
                try line.rich(cell, block.header);
                line.alignRuns();
                height = @max(height, line.y + block.leading);
            }
            self.finish(block, height + 5 * z);
        }
    }
};

const Line = struct {
    builder: *Builder,
    block: *Block,
    origin: f32,
    x: f32,
    y: f32,
    width: f32,
    size: f32,
    first: usize,
    alignment: md.Alignment = .left,
    after_image: bool = false,

    fn init(builder: *Builder, block: *Block, x: f32, y: f32, width: f32, size: f32) Line {
        return .{ .builder = builder, .block = block, .origin = x, .x = x, .y = y, .width = @max(1, width), .size = size, .first = builder.page.runs.items.len };
    }

    fn rich(self: *Line, s: []const u8, bold: bool) !void {
        const b = self.builder;
        const parent = md.Span{ .value = s, .style = .{ .bold = bold } };
        if (s.len > 32768) return self.emit(parent, .normal);
        b.spans.clearRetainingCapacity();
        try md.spans(b.a, &b.spans, parent, 0);
        for (b.spans.items) |span| try self.emit(span, .normal);
    }

    fn alignRuns(self: *Line) void {
        const room = @max(0, self.origin + self.width - self.x);
        const shift = switch (self.alignment) {
            .left => return,
            .center => room / 2,
            .right => room,
        };
        for (self.builder.page.runs.items[self.first..]) |*r| r.x += shift;
    }

    fn wrap(self: *Line) void {
        self.alignRuns();
        self.first = self.builder.page.runs.items.len;
        self.x = self.origin;
        self.y += self.block.leading;
        self.after_image = false;
    }

    fn placeImage(self: *Line, span: md.Span, picture: *const kit.Image) !void {
        const b = self.builder;
        if (b.page.runs.items.len >= 131072) return error.PreviewLimit;
        if (self.x > self.origin) self.wrap();
        const width = @min(self.width, ui.f(picture.source_width) * b.z);
        const height = width * ui.f(picture.source_height) / ui.f(picture.source_width);
        const pad = 4 * b.z;
        try b.page.runs.append(b.a, .{
            .text = Range.of(b.doc, span.value),
            .link = Range.of(b.doc, span.link),
            .style = span.style,
            .role = .normal,
            .x = self.x,
            .y = self.y + pad,
            .width = width,
            .size = self.size,
            .image = picture,
            .image_height = height,
        });
        self.x += width;
        self.y += @max(0, height + pad * 2 - self.block.leading);
        self.after_image = true;
    }

    fn emit(self: *Line, span: md.Span, role: Scheme.Role) !void {
        const b = self.builder;
        if (self.after_image) self.wrap();
        if (span.style.image) {
            if (b.images) |source| if (try source.get(b.doc, span.link)) |picture| {
                return self.placeImage(span, picture);
            };
        }
        const code = self.block.kind == .code;
        const size = if (span.style.code) self.size * 0.92 else self.size;
        const font = b.c.font(if (code or span.style.code) .code else .ui, size);
        const pad: f32 = if (span.style.code) 4 * b.z else 0;
        var s = span.value;
        var style = span.style;
        while (s.len != 0) {
            if (b.page.runs.items.len >= 131072) return error.PreviewLimit;
            const icon: f32 = if (style.image) size + 4 * b.z else 0;
            const room = self.origin + self.width - self.x - pad * 2 - icon;
            var n = font.lineEnd(s, room);
            // TextMeasure.lineEnd favors path separators in the latter part
            // of a line. Prose also wraps at an earlier whitespace boundary.
            if (n < s.len and n > 0 and std.ascii.isAlphanumeric(s[n - 1]) and std.ascii.isAlphanumeric(s[n])) {
                if (std.mem.findLastAny(u8, s[0..n], " \t")) |space| {
                    n = space + 1;
                } else if (self.x > self.origin) n = 0;
            }
            if (n < s.len and self.x > self.origin and (n == 0 or span.style.code)) {
                self.wrap();
                if (!code) s = std.mem.trimStart(u8, s, " \t");
                continue;
            }
            if (n == 0) n = kit.columns.next(s, 0);
            const width = font.width(s[0..n]);
            try b.page.runs.append(b.a, .{
                .text = Range.of(b.doc, s[0..n]),
                .link = Range.of(b.doc, span.link),
                .style = style,
                .role = role,
                .x = self.x + pad + icon,
                .y = self.y,
                .width = width,
                .size = size,
            });
            self.x += width + pad * 2 + icon;
            style.image = false;
            s = s[n..];
            if (s.len != 0) {
                self.wrap();
                if (!code) s = std.mem.trimStart(u8, s, " \t");
            }
        }
    }
};
