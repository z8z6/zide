const std = @import("std");
const Renderer = @import("zide_renderer");

pub fn save(io: std.Io, a: std.mem.Allocator, renderer: *Renderer, name: []const u8) !void {
    const path = try std.fmt.allocPrint(a, ".zig-cache/proofs/{s}.bmp", .{name});
    defer a.free(path);
    try Renderer.saveFrame(io, a, renderer, path);
    const extent = renderer.post.target.?.extent;
    std.debug.print("{s}  {d}x{d}\n", .{ name, extent.width, extent.height });
}
