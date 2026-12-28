//! An immutable, owned image. Decode once, then borrow it from any number
//! of views or canvases. Keep the pixels alive through renderer.draw().
const std = @import("std");
const Image = @This();
const Allocator = std.mem.Allocator;
var next_id = std.atomic.Value(u64).init(1);

pub const max_file_bytes = 64 * 1024 * 1024;
pub const DecodeOptions = struct {
    max_side: u32 = 8192,
    max_pixels: u32 = 16 * 1024 * 1024,
};
pub const PaintOptions = struct {
    opacity: f32 = 1,
    checker: enum { none, dark, light } = .none,
};

id: u64,
pixels: []const u8,
width: u32,
height: u32,
source_width: u32,
source_height: u32,
frame_count: u32 = 1,

/// File associations, not a promise that optional Windows codecs are present.
/// Decode uses the bytes, so memory images do not need a filename.
pub fn supportsPath(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    for ([_][]const u8{ ".png", ".apng", ".jpg", ".jpeg", ".jpe", ".jfif", ".bmp", ".gif", ".tif", ".tiff", ".ico", ".webp", ".heic", ".heif", ".avif", ".jxr", ".wdp" }) |suffix| {
        if (std.ascii.eqlIgnoreCase(extension, suffix)) return true;
    }
    return false;
}

pub fn load(a: Allocator, io: std.Io, path: []const u8, options: DecodeOptions) !Image {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes + 1));
    defer a.free(bytes);
    return decode(a, bytes, options);
}

pub fn decode(a: Allocator, encoded: []const u8, options: DecodeOptions) !Image {
    if (encoded.len > max_file_bytes) return error.ImageTooLarge;
    const data = try @import("win").Imaging.decode(a, encoded, options.max_side, options.max_pixels);
    return .{
        .id = next_id.fetchAdd(1, .monotonic),
        .pixels = data.bytes,
        .width = data.width,
        .height = data.height,
        .source_width = data.source_width,
        .source_height = data.source_height,
        .frame_count = data.frame_count,
    };
}

/// Portable entry point for raw sRGB data in RGBA order, with straight alpha.
pub fn fromRgba(a: Allocator, width: u32, height: u32, pixels: []const u8) !Image {
    const area = @as(u64, width) * height;
    if (area == 0 or area > std.math.maxInt(usize) / 4 or area * 4 != pixels.len) return error.InvalidImage;
    return .{
        .id = next_id.fetchAdd(1, .monotonic),
        .pixels = try a.dupe(u8, pixels),
        .width = width,
        .height = height,
        .source_width = width,
        .source_height = height,
    };
}

pub fn deinit(self: *Image, a: Allocator) void {
    a.free(self.pixels);
    self.* = undefined;
}

test "image associations and immutable RGBA ownership" {
    const a = std.testing.allocator;
    try std.testing.expect(supportsPath("test/Photo.JPEG"));
    try std.testing.expect(supportsPath("目录/风景.WeBP"));
    try std.testing.expect(!supportsPath("photo.png.zig"));
    try std.testing.expectError(error.InvalidImage, fromRgba(a, 1, 1, "bad"));
    try std.testing.expectError(error.InvalidImage, fromRgba(a, 0xffffffff, 0xffffffff, ""));
    var src = [_]u8{ 14, 70, 23, 128 };
    var x = try fromRgba(a, 1, 1, &src);
    defer x.deinit(a);
    src[0] = 0;
    var y = try fromRgba(a, 1, 1, &src);
    defer y.deinit(a);
    try std.testing.expect(x.id != y.id and x.pixels[0] == 14 and y.pixels[0] == 0);
}
