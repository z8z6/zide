//! Windows Imaging Component. COM objects and the borrowed stream never
//! escape this call. Results are tightly packed, straight-alpha sRGB RGBA8.
const std = @import("std");
const wic = @import("imaging");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Pixels = struct {
    bytes: []u8,
    width: u32,
    height: u32,
    source_width: u32,
    source_height: u32,
    frame_count: u32,
};

fn release(p: anytype) void {
    if (p != null) _ = p.*.lpVtbl.*.Release.?(p);
}

fn check(hr: wic.HRESULT) !void {
    if (hr < 0) return error.InvalidImage;
}

fn orientation(frame: [*c]wic.IWICBitmapFrameDecode) wic.WICBitmapTransformOptions {
    var reader: [*c]wic.IWICMetadataQueryReader = null;
    if (frame.*.lpVtbl.*.GetMetadataQueryReader.?(frame, &reader) < 0) return 0;
    defer release(reader);
    const queries = [_][*:0]const u16{ wide("/app1/ifd/{ushort=274}"), wide("/ifd/{ushort=274}") };
    for (queries) |query| {
        var value: wic.PROPVARIANT = .{};
        defer _ = wic.PropVariantClear(&value);
        if (reader.*.lpVtbl.*.GetMetadataByName.?(reader, query, &value) < 0) continue;
        const variant = value.unnamed_0.unnamed_0;
        if (variant.vt != wic.VT_UI2) continue;
        return switch (variant.unnamed_0.uiVal) {
            2 => wic.WICBitmapTransformFlipHorizontal,
            3 => wic.WICBitmapTransformRotate180,
            4 => wic.WICBitmapTransformFlipVertical,
            5 => wic.WICBitmapTransformRotate90 | wic.WICBitmapTransformFlipHorizontal,
            6 => wic.WICBitmapTransformRotate90,
            7 => wic.WICBitmapTransformRotate270 | wic.WICBitmapTransformFlipHorizontal,
            8 => wic.WICBitmapTransformRotate270,
            else => 0,
        };
    }
    return 0;
}

// An ICO holds resolutions, not animation frames. Pick the largest variant
// from its directory without decompressing each of the smaller ones.
fn frameIndex(data: []const u8, count: u32) u32 {
    if (!std.mem.startsWith(u8, data, "\x00\x00\x01\x00") or data.len < 6 or
        count != std.mem.readInt(u16, data[4..6], .little) or count > (data.len - 6) / 16) return 0;
    var best: u32 = 0;
    var area: u32 = 0;
    for (0..count) |i| {
        const start = 6 + i * 16;
        const w: u32 = if (data[start] == 0) 256 else data[start];
        const h: u32 = if (data[start + 1] == 0) 256 else data[start + 1];
        if (w * h > area) {
            best = @intCast(i);
            area = w * h;
        }
    }
    return best;
}

pub fn decode(allocator: std.mem.Allocator, data: []const u8, max_side: u32, max_pixels: u32) !Pixels {
    if (data.len == 0 or data.len > std.math.maxInt(u32) or max_side == 0 or max_pixels == 0) return error.InvalidImage;
    const init = wic.CoInitializeEx(null, wic.COINIT_MULTITHREADED);
    // A host using an STA already has COM initialized on this thread.
    if (init < 0 and init != @as(i32, @bitCast(@as(u32, 0x80010106)))) return error.ImagingUnavailable;
    defer if (init >= 0) wic.CoUninitialize();
    var factory: [*c]wic.IWICImagingFactory = null;
    if (wic.CoCreateInstance(&wic.CLSID_WICImagingFactory, null, wic.CLSCTX_INPROC_SERVER, &wic.IID_IWICImagingFactory, @ptrCast(&factory)) < 0) return error.ImagingUnavailable;
    defer release(factory);
    const api = factory.*.lpVtbl.*;
    var stream: [*c]wic.IWICStream = null;
    try check(api.CreateStream.?(factory, &stream));
    defer release(stream);
    try check(stream.*.lpVtbl.*.InitializeFromMemory.?(stream, @constCast(data.ptr), @intCast(data.len)));
    var decoder: [*c]wic.IWICBitmapDecoder = null;
    try check(api.CreateDecoderFromStream.?(factory, @ptrCast(stream), null, wic.WICDecodeMetadataCacheOnDemand, &decoder));
    defer release(decoder);
    var count: u32 = 0;
    try check(decoder.*.lpVtbl.*.GetFrameCount.?(decoder, &count));
    if (count == 0) return error.InvalidImage;
    var frame: [*c]wic.IWICBitmapFrameDecode = null;
    try check(decoder.*.lpVtbl.*.GetFrame.?(decoder, frameIndex(data, count), &frame));
    defer release(frame);
    var w: u32 = 0;
    var h: u32 = 0;
    try check(frame.*.lpVtbl.*.GetSize.?(frame, &w, &h));
    if (w == 0 or h == 0) return error.InvalidImage;
    const area = @as(u64, w) * h;
    if (area > 128 * 1024 * 1024 or @max(w, h) > 131072) return error.ImageTooLarge;
    // After clamping the short side to one pixel, a panorama can exceed
    // the area budget unless the long edge is also bounded by max_pixels.
    const scale = @min(1.0, @as(f64, @floatFromInt(@min(max_side, max_pixels))) / @as(f64, @floatFromInt(@max(w, h))), @sqrt(@as(f64, @floatFromInt(max_pixels)) / @as(f64, @floatFromInt(area))));
    var width: u32 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(w)) * scale)));
    var height: u32 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(h)) * scale)));
    var source: [*c]wic.IWICBitmapSource = @ptrCast(frame);
    var scaler: [*c]wic.IWICBitmapScaler = null;
    defer release(scaler);
    if (width != w or height != h) {
        try check(api.CreateBitmapScaler.?(factory, &scaler));
        try check(scaler.*.lpVtbl.*.Initialize.?(scaler, source, width, height, wic.WICBitmapInterpolationModeFant));
        source = @ptrCast(scaler);
    }
    var rotator: [*c]wic.IWICBitmapFlipRotator = null;
    defer release(rotator);
    const transform = orientation(frame);
    if (transform != 0) {
        try check(api.CreateBitmapFlipRotator.?(factory, &rotator));
        try check(rotator.*.lpVtbl.*.Initialize.?(rotator, source, transform));
        source = @ptrCast(rotator);
        if (transform & 1 != 0) {
            std.mem.swap(u32, &w, &h);
            std.mem.swap(u32, &width, &height);
        }
    }
    var converter: [*c]wic.IWICFormatConverter = null;
    try check(api.CreateFormatConverter.?(factory, &converter));
    defer release(converter);
    try check(converter.*.lpVtbl.*.Initialize.?(converter, source, &wic.GUID_WICPixelFormat32bppRGBA, wic.WICBitmapDitherTypeNone, null, 0, wic.WICBitmapPaletteTypeCustom));
    const bytes = try allocator.alloc(u8, width * height * 4);
    errdefer allocator.free(bytes);
    try check(converter.*.lpVtbl.*.CopyPixels.?(converter, null, width * 4, @intCast(bytes.len), bytes.ptr));
    return .{ .bytes = bytes, .width = width, .height = height, .source_width = w, .source_height = h, .frame_count = count };
}

test "memory decode, downsampling and bad streams" {
    const a = std.testing.allocator;
    const bmp = "BM\x3e\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00" ++
        "\x28\x00\x00\x00\x02\x00\x00\x00\x01\x00\x00\x00\x01\x00\x18\x00" ++
        "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\xff\x00\xff\x00\x00\x00";
    const image = try decode(a, bmp, 32, 1024);
    defer a.free(image.bytes);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 255 }, image.bytes);
    const scaled = try decode(a, bmp, 1, 1);
    defer a.free(scaled.bytes);
    try std.testing.expectEqual(2, scaled.source_width);
    try std.testing.expectEqual(1, scaled.width);
    try std.testing.expectEqual(4, scaled.bytes.len);
    try std.testing.expectError(error.InvalidImage, decode(a, "no image here", 32, 1024));
    try std.testing.expectError(error.InvalidImage, decode(a, bmp[0..24], 32, 1024));
}

test "JPEG, GIF and TIFF decode into tightly packed straight-alpha RGBA" {
    const a = std.testing.allocator;
    const samples = [_][]const u8{
        @embedFile("test-data/solid.jpg"),
        @embedFile("test-data/solid.gif"),
        @embedFile("test-data/solid.tif"),
    };
    for (samples) |data| {
        const image = try decode(a, data, 2048, 4096);
        defer a.free(image.bytes);
        try std.testing.expectEqual(4, image.width);
        try std.testing.expectEqual(3, image.height);
        try std.testing.expectEqual(48, image.bytes.len);
        for (0..12) |i| {
            const p = image.bytes[i * 4 ..][0..4];
            try std.testing.expect(p[0] > 245 and p[1] < 10 and p[2] < 10 and p[3] == 255);
        }
    }
}

test "orientation is applied to both source and decoded dimensions" {
    const a = std.testing.allocator;
    const jpeg = @embedFile("test-data/solid.jpg");
    // EXIF: little-endian IFD with a single entry, Orientation = 6.
    const app1 = "\xff\xe1\x00\x22Exif\x00\x00II\x2a\x00\x08\x00\x00\x00" ++
        "\x01\x00\x12\x01\x03\x00\x01\x00\x00\x00\x06\x00\x00\x00\x00\x00\x00\x00";
    const image = try decode(a, jpeg[0..2] ++ app1 ++ jpeg[2..], 3, 12);
    defer a.free(image.bytes);
    try std.testing.expectEqual(3, image.source_width);
    try std.testing.expectEqual(4, image.source_height);
    try std.testing.expectEqual(2, image.width);
    try std.testing.expectEqual(3, image.height);
}

test "one pixel wide images obey the decoded pixel limit" {
    const a = std.testing.allocator;
    const bmp = "BM\x66\x00\x00\x00\x00\x00\x00\x00\x36\x00\x00\x00" ++
        "\x28\x00\x00\x00\x10\x00\x00\x00\x01\x00\x00\x00\x01\x00\x18\x00" ++
        @as([24 + 48]u8, @splat(0));
    const image = try decode(a, bmp, 64, 2);
    defer a.free(image.bytes);
    try std.testing.expectEqual(2, image.width);
    try std.testing.expectEqual(1, image.height);
}
