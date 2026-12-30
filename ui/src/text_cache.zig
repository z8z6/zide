const std = @import("std");
const Vulkan = @import("vulkan");
const vk = Vulkan.api;
const FontSet = @import("font_set.zig");
const Memory = @import("zide_ui").Memory;
const Draw = @import("zide_ui").Draw;
const Icons = @import("zide_ui").icons;
const Rect = @import("zide_ui").layout.Rect;
const columns = @import("zide_ui").columns;

const TextCache = @This();
const side = 2048;
const white_texel = @as(f32, 0.5) / side;
const white_uv = [4]f32{ white_texel, white_texel, 0, 0 };
// One white texel followed by a vertical coverage ramp for gradients.
const coverage = blk: {
    var values: [256]u8 = undefined;
    for (&values, 0..) |*value, i| value.* = @intCast(255 - i);
    break :blk values;
};
const ArtworkKey = struct { source: Draw.Artwork.Source, size: u32 };

const Glyph = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    dx: f32 = 0,
    dy: f32 = 0,
    advance: f32 = 0,
};

// Keys already pack font, style, size and codepoint into a single integer.
// Use the integer hash on this per-glyph path, for both measurement and paint.
const GlyphContext = struct {
    pub fn hash(_: @This(), key: u64) u64 {
        return std.hash.int(key);
    }
    pub fn eql(_: @This(), a: u64, b: u64) bool {
        return a == b;
    }
};

/// A shared instance stream. Glyphs carry atlas UVs and tint. Procedural
/// rectangles use the same two attributes for the prism axis and rotation.
pub const Quad = extern struct {
    bounds: [4]f32,
    uv: [4]f32,
    tint: [4]f32,
};
pub const binding = vk.VkVertexInputBindingDescription{ .binding = 0, .stride = @sizeOf(Quad), .inputRate = vk.VK_VERTEX_INPUT_RATE_INSTANCE };
pub const attributes = [_]vk.VkVertexInputAttributeDescription{
    .{ .binding = 0, .location = 0, .format = vk.VK_FORMAT_R32G32B32A32_SFLOAT, .offset = @offsetOf(Quad, "bounds") },
    .{ .binding = 0, .location = 1, .format = vk.VK_FORMAT_R32G32B32A32_SFLOAT, .offset = @offsetOf(Quad, "uv") },
    .{ .binding = 0, .location = 2, .format = vk.VK_FORMAT_R32G32B32A32_SFLOAT, .offset = @offsetOf(Quad, "tint") },
};

allocator: std.mem.Allocator,
frame_allocator: std.mem.Allocator,
scratch_allocator: std.mem.Allocator,
fonts: *FontSet,
owns_faces: bool = true,
updates: Vulkan.MaskTexture.Updates = .{},
glyphs: std.HashMapUnmanaged(u64, Glyph, GlyphContext, std.hash_map.default_max_load_percentage) = .empty,
// A single recent entry per ASCII character covers most editor text. Keep
// values, not pointers into the hash map, since inserting a glyph can move it.
ascii_keys: [128]u64 = @splat(0),
ascii: [128]Glyph = undefined,
raster_scratch: std.heap.ArenaAllocator.State = .{},
artwork: std.AutoHashMapUnmanaged(ArtworkKey, Glyph) = .empty,
cursor_x: u32 = 2,
cursor_y: u32 = 1,
shelf: u32 = 0,
scale: f32 = 0,
extent: vk.VkExtent2D = .{},
ndc_scale: [2]f32 = .{ 0, 0 },
atlas: ?Vulkan.MaskTexture = null,
quads: std.ArrayList(Quad) = .empty,
offsets: std.ArrayList(u32) = .empty,
stream: ?Vulkan.Buffer = null,

pub fn init(process: std.process.Init) !TextCache {
    var cache = process;
    cache.gpa = Memory.select(process.gpa, .cache);
    return .{
        .allocator = cache.gpa,
        .frame_allocator = Memory.select(process.gpa, .frame),
        .scratch_allocator = Memory.select(process.gpa, .scratch),
        .fonts = try FontSet.create(cache),
    };
}

pub fn forWindow(primary: *const TextCache) !TextCache {
    return .{
        .allocator = primary.allocator,
        .frame_allocator = primary.frame_allocator,
        .scratch_allocator = primary.scratch_allocator,
        .fonts = primary.fonts,
        .owns_faces = false,
    };
}
pub fn deinit(self: *TextCache) void {
    if (self.stream) |stream| stream.deinit();
    self.offsets.deinit(self.frame_allocator);
    self.quads.deinit(self.frame_allocator);
    if (self.atlas) |atlas| atlas.deinit();
    self.glyphs.deinit(self.allocator);
    self.raster_scratch.promote(self.scratch_allocator).deinit();
    self.artwork.deinit(self.allocator);
    self.updates.deinit(self.allocator);
    if (self.owns_faces) self.fonts.destroy(self.allocator);
}

fn reset(self: *TextCache) !void {
    self.glyphs.clearRetainingCapacity();
    @memset(&self.ascii_keys, 0);
    self.artwork.clearRetainingCapacity();
    self.updates.reset();
    try self.updates.add(self.allocator, 0, 0, 1, coverage.len, &coverage);
    self.cursor_x = 2;
    self.cursor_y = 1;
    self.shelf = 0;
}

fn pack(self: *TextCache, width: u32, height: u32, pixels: []const u8) !Glyph {
    if (self.cursor_x + width >= side) {
        self.cursor_x = 2;
        self.cursor_y += self.shelf + 1;
        self.shelf = 0;
    }
    if (self.cursor_y + height >= side or width + 2 >= side) return error.AtlasFull;
    const x = self.cursor_x;
    const y = self.cursor_y;
    try self.updates.add(self.allocator, x, y, width, height, pixels);
    self.cursor_x += width + 1;
    self.shelf = @max(self.shelf, height);
    return .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(width), .h = @floatFromInt(height) };
}

// pack copies the pixels into the atlas. None of the outlines, scanline
// buffers or bitmaps need to survive a cache miss, including failed loads.
fn finishRaster(self: *TextCache, scratch: *std.heap.ArenaAllocator) void {
    if (!scratch.reset(.{ .retain_with_limit = 64 * 1024 })) _ = scratch.reset(.free_all);
    self.raster_scratch = scratch.state;
}

fn icon(self: *TextCache, kind: Draw.Icon, size: u32) !Glyph {
    const key = (@as(u64, size) << 32) | 0x200000 | @as(u64, @backingInt(kind));
    if (self.glyphs.get(key)) |g| return g;
    var scratch = self.raster_scratch.promote(self.scratch_allocator);
    defer self.finishRaster(&scratch);
    const pixels = try Icons.rasterize(scratch.allocator(), kind, size);
    const g = try self.pack(size, size, pixels);
    try self.glyphs.put(self.allocator, key, g);
    return g;
}

fn colorIcon(self: *TextCache, source: Draw.Artwork.Source, size: u32) !Glyph {
    const key = ArtworkKey{ .source = source, .size = size };
    if (self.artwork.get(key)) |g| return g;
    var scratch = self.raster_scratch.promote(self.scratch_allocator);
    defer self.finishRaster(&scratch);
    const pixels = try Icons.bitmap.render(scratch.allocator(), source, size, true);
    var g = try self.pack(4 * (size + 1), size, pixels);
    g.w = @floatFromInt(size);
    try self.artwork.put(self.allocator, key, g);
    return g;
}

fn glyphKey(index: u64, cp: u21, size: f32, style: Draw.FontStyle) u64 {
    // Bit 21 belongs to the icon cache. Bits 22 and 23 select the font variant.
    const bits: u2 = @bitCast(style);
    return (@as(u64, @as(u32, @bitCast(size))) << 32) | (index << 24) | (@as(u64, bits) << 22) | cp;
}

/// Layout may run before the GPU has finished with the previous frame.
/// Read the atlas metadata or hmtx only, without allocating or packing glyphs.
pub fn glyphAdvance(ctx: *const anyopaque, face: Draw.Face, cp: u21, size: f32) f32 {
    const self: *const TextCache = @ptrCast(@alignCast(ctx));
    const index = self.fonts.index(face, cp);
    const key = glyphKey(index, cp, size, .{});
    if (cp < self.ascii.len and key != 0 and self.ascii_keys[cp] == key) return self.ascii[cp].advance;
    if (self.glyphs.get(key)) |g| return g.advance;
    const selected = self.fonts.get(index);
    return selected.glyphAdvance(cp, size) catch
        self.fonts.fallback().glyphAdvance(cp, size) catch
        if (cp == '?') size * 0.5 else glyphAdvance(ctx, face, '?', size);
}

fn lookup(self: *TextCache, face: Draw.Face, cp: u21, size: f32, style: Draw.FontStyle) !Glyph {
    const index = self.fonts.index(face, cp);
    const key = glyphKey(index, cp, size, style);
    if (cp < self.ascii.len and key != 0 and self.ascii_keys[cp] == key) return self.ascii[cp];
    const g = self.glyphs.get(key) orelse try self.loadGlyph(key, index, cp, size, style) orelse {
        if (cp == '?') return .{ .advance = size * 0.5 };
        return self.lookup(face, '?', size, style);
    };
    if (cp < self.ascii.len) {
        self.ascii_keys[cp] = key;
        self.ascii[cp] = g;
    }
    return g;
}

fn loadGlyph(self: *TextCache, key: u64, index: u8, cp: u21, size: f32, style: Draw.FontStyle) !?Glyph {
    var scratch = self.raster_scratch.promote(self.scratch_allocator);
    defer self.finishRaster(&scratch);
    const a = scratch.allocator();
    const selected = self.fonts.styled(index, style);
    const raster = selected.font.rasterizeStyledGlyph(a, cp, size, selected.synthetic) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        break :blk self.fonts.fallback().rasterizeStyledGlyph(a, cp, size, style) catch |fallback| {
            if (fallback == error.OutOfMemory) return fallback;
            return null;
        };
    };
    var g: Glyph = .{};
    if (raster.bitmap) |bitmap| {
        g = try self.pack(bitmap.width, bitmap.height, bitmap.pixels);
        g.dx = bitmap.origin[0];
        g.dy = bitmap.origin[1];
    }
    g.advance = raster.advance;
    try self.glyphs.put(self.allocator, key, g);
    return g;
}

const Box = struct { x: f32, y: f32, r: f32, b: f32 };
fn scaled(r: Rect, s: f32) Box {
    return .{ .x = @round(r.x * s), .y = @round(r.y * s), .r = @round((r.x + r.width) * s), .b = @round((r.y + r.height) * s) };
}
fn push(self: *TextCache, b: Box, x: f32, y: f32, glyph: ?Glyph, color: Draw.Color) !void {
    const l = @max(b.x, x);
    const t = @max(b.y, y);
    const r = if (glyph) |g| @min(b.r, x + g.w) else b.r;
    const bottom = if (glyph) |g| @min(b.b, y + g.h) else b.b;
    if (l >= r or t >= bottom) return;
    const uv: [4]f32 = if (glyph) |g| .{ (g.x + l - x) / side, (g.y + t - y) / side, (r - l) / side, (bottom - t) / side } else white_uv;
    try self.quads.append(self.frame_allocator, self.quad(l, t, r, bottom, uv, color));
}

/// Reuse the atlas sampler and the regular text batch for vertical gradients.
/// Interpolate before clipping so scrolling never changes the colors.
fn fillSpan(self: *TextCache, b: Box, from: f32, to: f32, fade: f32, color: Draw.Color) !void {
    const top = @max(b.y, @min(from, to));
    const bottom = @min(b.b, @max(from, to));
    if (bottom <= top) return;
    const delta = 255 * std.math.clamp(fade, 0, 1) / (to - from);
    const uv: [4]f32 = .{ @as(f32, 0.5) / side, (0.5 + (top - from) * delta) / side, 0, (bottom - top) * delta / side };
    try self.quads.append(self.frame_allocator, self.quad(b.x, top, b.r, bottom, uv, color));
}

fn quad(self: *const TextCache, l: f32, t: f32, r: f32, bottom: f32, uv: [4]f32, color: Draw.Color) Quad {
    const sx, const sy = self.ndc_scale;
    return .{ .bounds = .{ l * sx - 1, t * sy - 1, (r - l) * sx, (bottom - t) * sy }, .uv = uv, .tint = color };
}

fn textRun(self: *TextCache, b: Box, bounds: Rect, text: Draw.Text) !void {
    if (text.value.len == 0) return;
    const s = self.scale;
    const size = @min(256, @max(1, text.size * s));
    const mono = text.face.monospace();
    const tracking = text.tracking * s;
    const view = std.unicode.Utf8View.init(text.value) catch return;
    const cell = columns.cellWidth(size);
    var pen = bounds.x * s;
    if (text.centered or text.right) {
        var total: f32 = 0;
        if (mono) {
            total = cell * @as(f32, @floatFromInt(columns.width(text.value, 0)));
        } else {
            var iter = view.iterator();
            while (iter.nextCodepoint()) |cp| total += (try self.lookup(text.face, cp, size, text.font_style)).advance + tracking;
            total -= tracking;
        }
        const spare = @max(0, bounds.width * s - total);
        pen += if (text.centered) spare * 0.5 else spare;
    }
    const origin = pen;
    const baseline = @round((bounds.y + bounds.height * 0.5) * s + size * (if (mono) @as(f32, 0.345) else 0.35));
    const tint = linearColor(text.color);
    var it = view.iterator();
    var col: usize = 0;
    while (it.nextCodepoint()) |cp| {
        if (pen >= b.r + size) break;
        const n = columns.advance(cp, col);
        const g: Glyph = if (cp == '\t') .{ .advance = cell * @as(f32, @floatFromInt(n)) } else try self.lookup(text.face, cp, size, text.font_style);
        if (g.w > 0) {
            const center = if (mono) (cell * @as(f32, @floatFromInt(n)) - g.advance) * 0.5 else 0;
            try self.push(b, @round(pen + center) + g.dx, baseline + g.dy, g, tint);
        }
        col += n;
        pen = if (mono) origin + cell * @as(f32, @floatFromInt(col)) else pen + g.advance + tracking;
    }
}

fn build(self: *TextCache, commands: []const Draw.Command, allow_overflow: bool) !void {
    // Reserve from the actual first view, once per window. Cap the estimate
    // for clipped text and unusually large plots. Later growth is demand driven.
    if (self.quads.capacity == 0 and commands.len != 0) {
        const limit = 16 * 1024;
        var count: usize = 0;
        for (commands) |*cmd| {
            count +|= switch (cmd.paint) {
                .text => |text| text.value.len,
                .rect_batch => |batch| batch.items.len,
                else => 1,
            };
            if (count >= limit) break;
        }
        // Text splitting and plots can add quads after the initial layout.
        // Keep the command-to-quad index aligned with the draw list's reserve.
        self.offsets.ensureTotalCapacityPrecise(self.frame_allocator, Draw.List.initialCapacity(commands.len) + 1) catch {};
        self.quads.ensureTotalCapacityPrecise(self.frame_allocator, @min(count *| 2, limit)) catch {};
        // A code window frequently uses four styles of the same ASCII set.
        try self.glyphs.ensureTotalCapacity(self.allocator, @intCast(@min(count, self.ascii.len * 4)));
    }
    self.quads.clearRetainingCapacity();
    try self.offsets.resize(self.frame_allocator, commands.len + 1);
    var face: FacePaint = .{};
    for (commands, 0..) |cmd, i| {
        self.offsets.items[i] = @intCast(self.quads.items.len);
        if (!cmd.batched()) {
            switch (cmd.paint) {
                .face => face = self.projection(cmd).paint,
                .rectangle => |r| {
                    // Clip the original surface, including its shadow, before
                    // projection. The fragment shader keeps the full SDF bounds.
                    const region = switch (r.material) {
                        .popup => cmd.bounds.inset(-40),
                        .button_cap => cmd.bounds.inset(-3),
                        .graph_node => cmd.bounds.inset(-16 * r.detail[1]),
                        else => cmd.bounds,
                    };
                    const b = scaled(region.intersect(cmd.clip), self.scale);
                    if (b.r > b.x and b.b > b.y)
                        try self.quads.append(self.frame_allocator, self.quad(b.x, b.y, b.r, b.b, face.axis, face.rotation));
                },
                else => {},
            }
            continue;
        }
        var ink = cmd.bounds;
        if (cmd.paint == .text and cmd.paint.text.font_style.italic) {
            const overhang = cmd.paint.text.size * 0.15;
            ink.x -= overhang;
            ink.width += 2 * overhang;
        }
        const b = scaled(ink.intersect(cmd.clip), self.scale);
        if (b.r <= b.x or b.b <= b.y) continue;
        self.emit(cmd, b) catch |err| {
            if (allow_overflow and err == error.AtlasFull) continue;
            return err;
        };
    }
    self.offsets.items[commands.len] = @intCast(self.quads.items.len);
}

fn emit(self: *TextCache, cmd: Draw.Command, b: Box) !void {
    switch (cmd.paint) {
        .plane, .image, .face, .backdrop => unreachable,
        .plot => |plot| try self.series(cmd.bounds, b, plot),
        .rect_batch => |batch| try self.rectangles(cmd.bounds, b, batch),
        .rectangle => |fill| {
            const ink = linearColor(fill.color);
            if (fill.fade_y == 0) return self.push(b, b.x, b.y, null, ink);
            const r = scaled(cmd.bounds, self.scale);
            const down = fill.fade_y > 0;
            try self.fillSpan(b, if (down) r.y else r.b, if (down) r.b else r.y, @abs(fill.fade_y), ink);
        },
        .text => |text| try self.textRun(b, cmd.bounds, text),
        .artwork, .icon => {
            const px: u32 = @intFromFloat(@min(256, @max(1, @round(cmd.bounds.width * self.scale))));
            const x = @round(cmd.bounds.x * self.scale);
            const y = @round(cmd.bounds.y * self.scale);
            const art: Draw.Artwork = if (cmd.paint == .icon) blk: {
                const v = cmd.paint.icon;
                const source = v.kind.artwork() orelse
                    return self.push(b, x, y, try self.icon(v.kind, px), linearColor(v.color));
                break :blk .{ .source = source, .opacity = v.color[3] };
            } else cmd.paint.artwork;
            const g = try self.colorIcon(art.source, px);
            // Negative red carries the UV distance between artwork planes.
            // Only opacity and projection lighting apply to a full-color icon.
            try self.push(b, x, y, g, .{ -(g.w + 1) / side, 1, 1, art.opacity });
        },
    }
}

// Resolve colors once per palette, then stream all visible rectangles into
// the existing instanced text draw. Snap edges after applying the translation.
fn rectangles(self: *TextCache, origin: Rect, clip: Box, batch: Draw.RectBatch) !void {
    var colors: [256]Draw.Color = undefined;
    const n = @min(colors.len, batch.colors.len);
    const opacity = std.math.clamp(batch.opacity, 0, 1);
    for (colors[0..n], batch.colors[0..n]) |*dst, src| {
        dst.* = linearColor(src);
        dst[3] *= opacity;
    }
    try self.quads.ensureUnusedCapacity(self.frame_allocator, batch.items.len);
    for (batch.items) |*item| {
        if (item.color >= n) continue;
        const color = colors[item.color];
        if (color[3] <= 0.001) continue;
        const r = item.bounds;
        const x = origin.x + r.x;
        const y = origin.y + r.y;
        const left = @max(clip.x, @round(x * self.scale));
        const top = @max(clip.y, @round(y * self.scale));
        const right = @min(clip.r, @round((x + r.width) * self.scale));
        const bottom = @min(clip.b, @round((y + r.height) * self.scale));
        if (left >= right or top >= bottom) continue;
        self.quads.appendAssumeCapacity(self.quad(left, top, right, bottom, white_uv, color));
    }
}

// One clipped vertical span per physical column. The line, its fractional
// coverage and the area below it all join the existing instanced UI batch.
fn series(self: *TextCache, bounds: Rect, b: Box, plot: Draw.Plot) !void {
    const r = scaled(bounds, self.scale);
    if (r.r <= r.x or r.b <= r.y or plot.data.len == 0) return;
    const ink = linearColor(plot.color);
    var area = ink;
    area[3] *= plot.area;
    const radius = @max(0.5, plot.thickness * self.scale * 0.5);
    const scale_x = @as(f32, @floatFromInt(plot.data.len - 1)) / (r.r - r.x);
    const scale_y = @max(0, r.b - r.y - 2 * radius);
    var x = b.x;
    while (x < b.r) : (x += 1) {
        const pos = @max(0, (x - r.x) * scale_x);
        const samples = plot.span(pos, (x + 1 - r.x) * scale_x) orelse continue;
        const upper = r.b - 2 * radius - samples.high * scale_y;
        const lower = r.b - samples.low * scale_y;
        const top = @max(b.y, upper);
        const bot = @min(b.b, lower);
        const col = Box{ .x = x, .r = x + 1, .y = b.y, .b = b.b };
        if (area[3] > 0 and std.math.isFinite(samples.base)) {
            const base = @round(r.b - std.math.clamp(samples.base, 0, 1) * (r.b - r.y));
            if (base > lower) try self.fillSpan(col, @ceil(lower), base, plot.fade, area);
            if (base < upper) try self.fillSpan(col, @floor(upper), base, plot.fade, area);
        }
        if (bot <= top) continue;
        var stripe = col;
        stripe.b = @floor(bot);
        try self.push(stripe, x, @ceil(top), null, ink);
        var edge = ink;
        edge[3] *= @ceil(top) - top;
        if (edge[3] > 0) {
            stripe.b = @ceil(top);
            try self.push(stripe, x, @floor(top), null, edge);
        }
        edge[3] = ink[3] * (bot - @floor(bot));
        if (edge[3] > 0) {
            stripe.b = @ceil(bot);
            try self.push(stripe, x, @floor(bot), null, edge);
        }
    }
}

/// Called after acquire, once the previous frame has finished using the stream and atlas.
pub fn prepare(self: *TextCache, gpu: *const Vulkan.Context, frame: vk.VkCommandBuffer, commands: []const Draw.Command, scale: f32, extent: vk.VkExtent2D) !void {
    const cache = Memory.probe(self.allocator, .cache);
    defer cache.end();
    if (self.atlas == null or self.scale != scale) {
        try self.reset();
        self.scale = scale;
    }
    self.extent = extent;
    self.ndc_scale = .{
        2.0 / @as(f32, @floatFromInt(extent.width)),
        2.0 / @as(f32, @floatFromInt(extent.height)),
    };
    self.build(commands, false) catch |err| {
        if (err != error.AtlasFull) return err;
        try self.reset();
        try self.build(commands, true);
    };
    if (self.atlas == null) self.atlas = try Vulkan.MaskTexture.initUndefined(gpu, side, side);
    const bytes = std.mem.sliceAsBytes(self.quads.items);
    const required = bytes.len + self.updates.pixels.items.len;
    if (required == 0) return;
    if (self.stream == null or self.stream.?.size < required) {
        const new = try Vulkan.Buffer.init(gpu, .{
            .size = @max(65536, bytes.len * 2, required),
            .usage = vk.VK_BUFFER_USAGE_VERTEX_BUFFER_BIT | vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT,
            .memory_properties = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT,
            .persistent_map = true,
        });
        if (self.stream) |old| old.deinit();
        self.stream = new;
    }
    try self.stream.?.write(0, bytes);
    try self.updates.record(self.allocator, self.atlas.?, frame, self.stream.?, bytes.len);
}

pub const FacePaint = @import("shaders/parameters.zig").Face;

/// Non-batched rectangles have a single instance unless clipped away.
pub fn controlInstance(self: *const TextCache, index: usize) ?u32 {
    const first = self.offsets.items[index];
    if (first == self.offsets.items[index + 1]) return null;
    std.debug.assert(self.offsets.items[index + 1] == first + 1);
    return first;
}

pub fn projection(self: *const TextCache, cmd: Draw.Command) Projection {
    const flat = Projection{ .clip = .{ .extent = self.extent } };
    const turn = cmd.paint.face orelse return flat;
    const clip = pixelScissor(cmd.clip, self.scale, self.extent) orelse return flat;
    return .project(clip, self.extent, turn);
}

pub fn pixelScissor(r: Rect, scale: f32, extent: vk.VkExtent2D) ?vk.VkRect2D {
    const b = scaled(r, scale);
    const width: f32 = @floatFromInt(extent.width);
    const height: f32 = @floatFromInt(extent.height);
    const left: i32 = @intFromFloat(std.math.clamp(b.x, 0, width));
    const top: i32 = @intFromFloat(std.math.clamp(b.y, 0, height));
    const right: i32 = @intFromFloat(std.math.clamp(b.r, 0, width));
    const bottom: i32 = @intFromFloat(std.math.clamp(b.b, 0, height));
    if (left >= right or top >= bottom) return null;
    return .{ .offset = .{ .x = left, .y = top }, .extent = .{ .width = @intCast(right - left), .height = @intCast(bottom - top) } };
}

pub fn bindStream(self: *const TextCache, commands: vk.VkCommandBuffer) void {
    if (self.quads.items.len != 0)
        vk.vkCmdBindVertexBuffers(commands, 0, 1, &self.stream.?.handle, &@as(vk.VkDeviceSize, 0));
}

pub const face_range: vk.VkPushConstantRange = .{ .stageFlags = vk.VK_SHADER_STAGE_VERTEX_BIT, .size = @sizeOf(FacePaint) };
pub const Projection = struct {
    paint: FacePaint = .{},
    clip: vk.VkRect2D,
    pub fn project(clip: vk.VkRect2D, extent: vk.VkExtent2D, turn: @import("zide_ui").Roller.Face) Projection {
        const width: f32 = @floatFromInt(extent.width);
        const height: f32 = @floatFromInt(extent.height);
        const x: f32 = @floatFromInt(clip.offset.x);
        const y: f32 = @floatFromInt(clip.offset.y);
        const w: f32 = @floatFromInt(clip.extent.width);
        const h: f32 = @floatFromInt(clip.extent.height);
        return .{ .clip = clip, .paint = .{
            .axis = .{ (2 * x + w) / width - 1, (2 * y + h) / height - 1, h / height, turn.depth },
            .rotation = .{ turn.cosine, turn.sine, 0.20 + 0.80 * turn.cosine, turn.fit() },
        } };
    }
};
pub fn record(self: *const TextCache, commands: vk.VkCommandBuffer, pipeline: Vulkan.Pipeline, start: usize, end: usize, face: Projection) usize {
    const first = self.offsets.items[start];
    const count = self.offsets.items[end] - first;
    if (count == 0) return 0;
    Vulkan.Commands.setViewport(commands, 0, 0, self.extent.width, self.extent.height);
    vk.vkCmdSetScissor(commands, 0, 1, &face.clip);
    vk.vkCmdPushConstants(commands, pipeline.layout, face_range.stageFlags, 0, face_range.size, &face.paint);
    vk.vkCmdBindPipeline(commands, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.handle);
    vk.vkCmdBindDescriptorSets(commands, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline.layout, 0, 1, &self.atlas.?.descriptor, 0, null);
    vk.vkCmdDraw(commands, 6, count, 0, first);
    return 1;
}

pub const linearColor = Draw.linearColor;
