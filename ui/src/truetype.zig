const std = @import("std");

const Font = @This();
const Allocator = std.mem.Allocator;
const Point = @Vector(2, f32);
const samples = 8;
pub const Style = packed struct(u2) {
    bold: bool = false,
    italic: bool = false,
};
const OutlineError = Allocator.Error || error{ InvalidFont, UnsupportedFont, OutlineTooComplex };

pub const Bitmap = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    origin: Point,
};

cmap: []const u8,
glyf: []const u8,
loca: []const u8,
hmtx: []const u8,
units_per_em: u16,
glyph_count: u16,
metric_count: u16,
long_loca: bool,

pub fn open(data: []const u8) !Font {
    // Collection records use the same table offsets, relative to the file.
    const directory = if (std.mem.eql(u8, try bytes(data, 0, 4), "ttcf")) blk: {
        if (try read(u32, data, 8) == 0) return error.InvalidFont;
        break :blk try read(u32, data, 12);
    } else 0;
    if (try read(u32, data, directory) != 0x00010000) return error.UnsupportedFont;

    const head = try table(data, directory, "head");
    const hhea = try table(data, directory, "hhea");
    const hmtx = try table(data, directory, "hmtx");
    const loca = try table(data, directory, "loca");
    const maxp = try table(data, directory, "maxp");
    const units_per_em = try read(u16, head, 18);
    const loca_format = try read(i16, head, 50);
    const glyph_count = try read(u16, maxp, 4);
    const metric_count = try read(u16, hhea, 34);
    if (units_per_em == 0 or glyph_count == 0 or metric_count == 0 or metric_count > glyph_count or
        (loca_format != 0 and loca_format != 1)) return error.InvalidFont;
    const loca_stride: usize = if (loca_format == 1) 4 else 2;
    _ = try bytes(loca, 0, (@as(usize, glyph_count) + 1) * loca_stride);
    _ = try bytes(hmtx, 0, @as(usize, metric_count) * 4);

    return .{
        .cmap = try selectCmap(try table(data, directory, "cmap")),
        .glyf = try table(data, directory, "glyf"),
        .loca = loca,
        .hmtx = hmtx,
        .units_per_em = units_per_em,
        .glyph_count = glyph_count,
        .metric_count = metric_count,
        .long_loca = loca_format == 1,
    };
}

fn selectCmap(cmap: []const u8) ![]const u8 {
    const count = try read(u16, cmap, 2);
    var bmp: ?[]const u8 = null;
    for (0..count) |index| {
        const record = 4 + index * 8;
        const platform = try read(u16, cmap, record);
        const encoding = try read(u16, cmap, record + 2);
        if (platform != 0 and (platform != 3 or (encoding != 1 and encoding != 10))) continue;
        const offset: usize = try read(u32, cmap, record + 4);
        const format = try read(u16, cmap, offset);
        switch (format) {
            4 => if (bmp == null) {
                bmp = try bytes(cmap, offset, try read(u16, cmap, offset + 2));
            },
            12 => return bytes(cmap, offset, try read(u32, cmap, offset + 4)),
            else => {},
        }
    }
    return bmp orelse error.UnsupportedFont;
}

fn glyphIndex(self: Font, codepoint: u21) !u16 {
    const glyph = if (try read(u16, self.cmap, 0) == 12)
        try lookup12(self.cmap, codepoint)
    else
        try lookup4(self.cmap, codepoint);
    if (glyph >= self.glyph_count) return error.InvalidFont;
    return @intCast(glyph);
}

fn lookup12(cmap: []const u8, codepoint: u21) !u32 {
    var lo: usize = 0;
    var hi: usize = try read(u32, cmap, 12);
    _ = try bytes(cmap, 16, hi * 12);
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const group = 16 + mid * 12;
        const start = try read(u32, cmap, group);
        const end = try read(u32, cmap, group + 4);
        if (codepoint < start) {
            hi = mid;
        } else if (codepoint > end) {
            lo = mid + 1;
        } else {
            const first = try read(u32, cmap, group + 8);
            return std.math.add(u32, first, codepoint - start) catch error.InvalidFont;
        }
    }
    return 0;
}

fn lookup4(cmap: []const u8, codepoint: u21) !u16 {
    if (codepoint > 0xffff) return 0;
    const char: u16 = @intCast(codepoint);
    const count: usize = (try read(u16, cmap, 6)) / 2;
    const start_codes = 16 + count * 2;
    const deltas = start_codes + count * 2;
    const offsets = deltas + count * 2;
    _ = try bytes(cmap, offsets, count * 2);
    for (0..count) |i| {
        if (char > try read(u16, cmap, 14 + i * 2)) continue;
        const start = try read(u16, cmap, start_codes + i * 2);
        if (char < start) return 0;
        const delta = try read(u16, cmap, deltas + i * 2);
        const offset_pos = offsets + i * 2;
        const offset = try read(u16, cmap, offset_pos);
        if (offset == 0) return char +% delta;
        const glyph = try read(u16, cmap, offset_pos + offset + @as(usize, char - start) * 2);
        return if (glyph == 0) 0 else glyph +% delta;
    }
    return 0;
}

fn glyphOffset(self: Font, index: usize) !usize {
    if (self.long_loca) return try read(u32, self.loca, index * 4);
    return @as(usize, try read(u16, self.loca, index * 2)) * 2;
}

pub const Glyph = struct {
    advance: f32,
    bitmap: ?Bitmap,
};

fn advanceForGlyph(self: Font, glyph: u16, scale: f32) !f32 {
    const metric = @min(glyph, self.metric_count - 1);
    const units = try read(u16, self.hmtx, @as(usize, metric) * 4);
    return @as(f32, @floatFromInt(units)) * scale;
}

/// Query the same horizontal metric as rasterizeGlyph without building an outline.
pub fn glyphAdvance(self: Font, cp: u21, pixel_size: f32) !f32 {
    const glyph = try self.glyphIndex(cp);
    if (glyph == 0) return error.MissingGlyph;
    return self.advanceForGlyph(glyph, pixel_size / @as(f32, @floatFromInt(self.units_per_em)));
}

/// The bitmap offset is relative to the baseline, including its antialiasing margin.
pub fn rasterizeGlyph(self: Font, allocator: Allocator, codepoint: u21, pixel_size: f32) !Glyph {
    return self.rasterizeStyledGlyph(allocator, codepoint, pixel_size, .{});
}

/// Synthesize missing styles on the original outline. Keep the advance
/// unchanged, including for fallback fonts and East Asian full-width cells.
pub fn rasterizeStyledGlyph(self: Font, allocator: Allocator, codepoint: u21, pixel_size: f32, style: Style) !Glyph {
    if (!std.math.isFinite(pixel_size) or pixel_size <= 0 or pixel_size > 256) return error.InvalidSize;
    const scale = pixel_size / @as(f32, @floatFromInt(self.units_per_em));
    const glyph = try self.glyphIndex(codepoint);
    if (glyph == 0) return error.MissingGlyph;
    var edges: Edges = .{ .allocator = allocator };
    defer edges.items.deinit(allocator);
    const slant: f32 = if (style.italic) 0.19 else 0;
    try self.outline(&edges, glyph, .{
        .x = .{ scale, 0 },
        .y = .{ scale * slant, -scale },
        .offset = .{ -0.3 * pixel_size * slant, 0 },
    }, 0);
    const radius: usize = if (style.bold) @max(1, @as(usize, @intFromFloat(@round(pixel_size * samples * 0.019)))) else 0;
    return .{
        .advance = try self.advanceForGlyph(glyph, scale),
        .bitmap = if (edges.items.items.len == 0) null else try edges.rasterize(radius),
    };
}

pub fn rasterizeLine(self: Font, allocator: Allocator, text: []const u8, pixel_size: f32) !Bitmap {
    if (!std.math.isFinite(pixel_size) or pixel_size <= 0 or pixel_size > 256) return error.InvalidSize;
    const scale = pixel_size / @as(f32, @floatFromInt(self.units_per_em));
    var edges: Edges = .{ .allocator = allocator };
    defer edges.items.deinit(allocator);

    var pen: f32 = 0;
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |codepoint| {
        const glyph = try self.glyphIndex(codepoint);
        if (glyph == 0) return error.MissingGlyph;
        // Snap each origin while retaining the fractional pen for spacing.
        const transform: Transform = .{ .x = .{ scale, 0 }, .y = .{ 0, -scale }, .offset = .{ @round(pen), 0 } };
        try self.outline(&edges, glyph, transform, 0);
        pen += try self.advanceForGlyph(glyph, scale);
        if (pen > 4096) return error.BitmapTooLarge;
    }
    return edges.rasterize(0);
}

const Transform = struct {
    x: Point = .{ 1, 0 },
    y: Point = .{ 0, 1 },
    offset: Point = .{ 0, 0 },

    fn linear(self: Transform, p: Point) Point {
        return self.x * splat(p[0]) + self.y * splat(p[1]);
    }

    fn apply(self: Transform, p: Point) Point {
        return self.linear(p) + self.offset;
    }

    fn compose(self: Transform, child: Transform) Transform {
        return .{ .x = self.linear(child.x), .y = self.linear(child.y), .offset = self.apply(child.offset) };
    }
};

fn outline(self: Font, edges: *Edges, glyph: u16, transform: Transform, depth: u8) OutlineError!void {
    if (glyph >= self.glyph_count or depth > 12) return error.InvalidFont;
    const start = try self.glyphOffset(glyph);
    const end = try self.glyphOffset(@as(usize, glyph) + 1);
    if (end < start) return error.InvalidFont;
    const data = try bytes(self.glyf, start, end - start);
    if (data.len == 0) return;
    const contours = try read(i16, data, 0);
    if (contours >= 0) {
        return simpleOutline(edges, data, @intCast(contours), transform);
    }
    if (contours != -1) return error.InvalidFont;

    var cursor: Cursor = .{ .data = data, .offset = 10 };
    while (true) {
        const flags = try cursor.next(u16);
        const component = try cursor.next(u16);
        // The small rasterizer supports components positioned by X/Y offsets.
        if (flags & 0x0002 == 0) return error.UnsupportedFont;
        const wide = flags & 0x0001 != 0;
        const dx: i16 = if (wide) try cursor.next(i16) else try cursor.next(i8);
        const dy: i16 = if (wide) try cursor.next(i16) else try cursor.next(i8);
        var child: Transform = .{ .offset = .{ @floatFromInt(dx), @floatFromInt(dy) } };
        if (flags & 0x0008 != 0) {
            const scale = try cursor.fixed();
            child.x[0] = scale;
            child.y[1] = scale;
        } else if (flags & 0x0040 != 0) {
            child.x[0] = try cursor.fixed();
            child.y[1] = try cursor.fixed();
        } else if (flags & 0x0080 != 0) {
            child.x = .{ try cursor.fixed(), try cursor.fixed() };
            child.y = .{ try cursor.fixed(), try cursor.fixed() };
        }
        if (flags & 0x0800 != 0) child.offset = child.linear(child.offset);
        try self.outline(edges, component, transform.compose(child), depth + 1);
        if (flags & 0x0020 == 0) break;
    }
}

const ControlPoint = struct {
    position: Point = .{ 0, 0 },
    flags: u8,

    fn onCurve(self: ControlPoint) bool {
        return self.flags & 1 != 0;
    }
};

fn simpleOutline(edges: *Edges, data: []const u8, contours: usize, transform: Transform) !void {
    if (contours == 0) return;
    const last_index = try read(u16, data, 10 + (contours - 1) * 2);
    const count = @as(usize, last_index) + 1;
    const points = try edges.allocator.alloc(ControlPoint, count);
    defer edges.allocator.free(points);
    var cursor: Cursor = .{ .data = data, .offset = 10 + contours * 2 };
    const instruction_len = try cursor.next(u16);
    _ = try bytes(data, cursor.offset, instruction_len);
    cursor.offset += instruction_len;

    var i: usize = 0;
    while (i < points.len) {
        const flags = try cursor.next(u8);
        const repeats: usize = if (flags & 8 != 0) try cursor.next(u8) else 0;
        if (repeats >= points.len - i) return error.InvalidFont;
        @memset(points[i..][0 .. repeats + 1], .{ .flags = flags });
        i += repeats + 1;
    }

    inline for (0..2) |axis| {
        const short_mask: u8 = @as(u8, 2) << @as(u3, @intCast(axis));
        const same_mask: u8 = @as(u8, 16) << @as(u3, @intCast(axis));
        var coordinate: i32 = 0;
        for (points) |*point| {
            const same = point.flags & same_mask != 0;
            if (point.flags & short_mask != 0) {
                const delta: i32 = try cursor.next(u8);
                coordinate += if (same) delta else -delta;
            } else if (!same) {
                coordinate += try cursor.next(i16);
            }
            point.position[axis] = @floatFromInt(coordinate);
        }
    }
    for (points) |*point| point.position = transform.apply(point.position);

    var first: usize = 0;
    for (0..contours) |contour| {
        const last: usize = try read(u16, data, 10 + contour * 2);
        if (last < first or last >= count) return error.InvalidFont;
        try edges.addContour(points[first .. last + 1]);
        first = last + 1;
    }
}

const Edge = struct { a: Point, b: Point };
const Crossing = struct { x: f32, winding: i32 };

const Edges = struct {
    allocator: Allocator,
    items: std.ArrayList(Edge) = .empty,

    fn add(self: *Edges, a: Point, b: Point) !void {
        if (a[1] == b[1]) return;
        if (self.items.items.len >= 65536) return error.OutlineTooComplex;
        try self.items.append(self.allocator, .{ .a = a, .b = b });
    }

    fn curve(self: *Edges, a: Point, control: Point, b: Point, depth: u8) OutlineError!void {
        const midpoint = (a + b) * splat(0.5);
        const deviation = (control - midpoint) * splat(0.5);
        if (depth == 8 or @reduce(.Add, deviation * deviation) <= 0.125 * 0.125) return self.add(a, b);
        const left = (a + control) * splat(0.5);
        const right = (control + b) * splat(0.5);
        const split = (left + right) * splat(0.5);
        try self.curve(a, left, split, depth + 1);
        try self.curve(split, right, b, depth + 1);
    }

    fn addContour(self: *Edges, points: []const ControlPoint) !void {
        const first = points[0];
        const last = points[points.len - 1];
        var start: Point = undefined;
        var remaining = points;
        if (first.onCurve()) {
            start = first.position;
            remaining = remaining[1..];
        } else if (last.onCurve()) {
            start = last.position;
            remaining = remaining[0 .. remaining.len - 1];
        } else {
            start = (first.position + last.position) * splat(0.5);
        }

        var current = start;
        var control: ?Point = null;
        for (remaining) |point| {
            if (point.onCurve()) {
                if (control) |off| {
                    try self.curve(current, off, point.position, 0);
                } else {
                    try self.add(current, point.position);
                }
                current = point.position;
                control = null;
            } else {
                if (control) |off| {
                    // TrueType inserts an on-curve midpoint between adjacent off-curve points.
                    const midpoint = (off + point.position) * splat(0.5);
                    try self.curve(current, off, midpoint, 0);
                    current = midpoint;
                }
                control = point.position;
            }
        }
        if (control) |off| {
            try self.curve(current, off, start, 0);
        } else {
            try self.add(current, start);
        }
    }

    fn rasterize(self: Edges, radius: usize) !Bitmap {
        if (self.items.items.len == 0) return error.EmptyOutline;
        var low = self.items.items[0].a;
        var high = low;
        for (self.items.items) |edge| {
            low = @min(low, @min(edge.a, edge.b));
            high = @max(high, @max(edge.a, edge.b));
        }
        const padding = splat(1 + @ceil(@as(f32, @floatFromInt(radius)) / samples));
        const origin = @floor(low) - padding;
        const size = @ceil(high) + padding - origin;
        if (@reduce(.Or, size > splat(4096))) return error.BitmapTooLarge;
        const width: u32 = @intFromFloat(size[0]);
        const height: u32 = @intFromFloat(size[1]);
        const pixels = try self.allocator.alloc(u8, @as(usize, width) * height);
        errdefer self.allocator.free(pixels);
        @memset(pixels, 0);
        const crossings = try self.allocator.alloc(Crossing, self.items.items.len);
        defer self.allocator.free(crossings);

        // Expand the union of the ink spans before downsampling. Each
        // supersample contributes at most once, even where stems meet.
        const until = if (radius == 0) null else try self.allocator.alloc(usize, width * samples);
        defer if (until) |active| self.allocator.free(active);
        if (until) |active| @memset(active, 0);
        for (0..@as(usize, height) * samples) |sub_y| {
            const y = origin[1] + (@as(f32, @floatFromInt(sub_y + radius)) + 0.5) / samples;
            var count: usize = 0;
            for (self.items.items) |edge| {
                const down = edge.a[1] < edge.b[1];
                if (y < @min(edge.a[1], edge.b[1]) or y >= @max(edge.a[1], edge.b[1])) continue;
                const t = (y - edge.a[1]) / (edge.b[1] - edge.a[1]);
                crossings[count] = .{ .x = edge.a[0] + t * (edge.b[0] - edge.a[0]), .winding = if (down) 1 else -1 };
                count += 1;
            }
            std.mem.sort(Crossing, crossings[0..count], {}, crossingLessThan);
            const row = pixels[(sub_y / samples) * width ..][0..width];
            var winding: i32 = 0;
            var from: usize = 0;
            for (crossings[0..count]) |crossing| {
                const boundary = @ceil((crossing.x - origin[0]) * samples - 0.5);
                const to: usize = @intFromFloat(std.math.clamp(boundary, 0, @as(f32, @floatFromInt(width * samples))));
                if (winding != 0 and to > from) {
                    if (until) |active| {
                        @memset(active[from -| radius..@min(active.len, to + radius)], sub_y + radius * 2 + 1);
                    } else {
                        for (from..to) |sub_x| row[sub_x / samples] += 1;
                    }
                }
                winding += crossing.winding;
                from = to;
            }
            if (until) |active| {
                for (active, 0..) |end, x| row[x / samples] += @intFromBool(end > sub_y);
            }
        }
        const total = samples * samples;
        for (pixels) |*coverage| {
            coverage.* = @intCast((@as(u16, coverage.*) * 255 + total / 2) / total);
        }
        return .{ .width = width, .height = height, .pixels = pixels, .origin = origin };
    }
};

fn crossingLessThan(_: void, a: Crossing, b: Crossing) bool {
    return a.x < b.x;
}

test "synthetic bold grows ink symmetrically before antialiasing" {
    const t = std.testing;
    var edges = Edges{ .allocator = t.allocator };
    defer edges.items.deinit(t.allocator);
    try edges.add(.{ 0, 0 }, .{ 0, 5 });
    try edges.add(.{ 2, 5 }, .{ 2, 0 });
    const regular = try edges.rasterize(0);
    defer t.allocator.free(regular.pixels);
    const bold = try edges.rasterize(samples / 2);
    defer t.allocator.free(bold.pixels);
    var ink: usize = 0;
    for (regular.pixels) |pixel| ink += pixel;
    try t.expectEqual(2 * 5 * 255, ink);
    ink = 0;
    for (bold.pixels) |pixel| ink += pixel;
    try t.expectApproxEqAbs(@as(f32, 3 * 6 * 255), @as(f32, @floatFromInt(ink)), 12);
}

fn splat(value: f32) Point {
    return @splat(value);
}

const Cursor = struct {
    data: []const u8,
    offset: usize,

    fn next(self: *Cursor, comptime T: type) !T {
        const value = try read(T, self.data, self.offset);
        self.offset += @sizeOf(T);
        return value;
    }

    fn fixed(self: *Cursor) !f32 {
        return @as(f32, @floatFromInt(try self.next(i16))) / 16384;
    }
};

fn table(data: []const u8, directory: usize, tag: *const [4]u8) ![]const u8 {
    const count = try read(u16, data, directory + 4);
    for (0..count) |i| {
        const entry = directory + 12 + i * 16;
        if (std.mem.eql(u8, try bytes(data, entry, 4), tag)) {
            return bytes(data, try read(u32, data, entry + 8), try read(u32, data, entry + 12));
        }
    }
    return error.UnsupportedFont;
}

fn read(comptime T: type, data: []const u8, offset: usize) !T {
    return std.mem.readInt(T, (try bytes(data, offset, @sizeOf(T)))[0..@sizeOf(T)], .big);
}

fn bytes(data: []const u8, offset: usize, len: usize) ![]const u8 {
    if (offset > data.len or len > data.len - offset) return error.InvalidFont;
    return data[offset..][0..len];
}
