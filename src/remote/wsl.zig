//! Enumerate distributions in the background, without booting one.
const std = @import("std");
const background = @import("../background.zig");
const Str = []const u8;
const Discovery = @This();
pub const Task = background.Worker(Discovery);
exe: Str,
names: []const Str = &.{},

pub fn valid(name: Str) bool {
    return name.len > 0 and name.len <= 128 and name[0] != '-' and
        @import("path.zig").component(name, false) and std.mem.findAny(u8, name, ":\"") == null;
}

pub fn run(self: *Discovery, ctx: background.Context) !void {
    if (ctx.canceled()) return;
    const out = try std.process.run(ctx.a, ctx.io, .{
        .argv = &.{ self.exe, "--list", "--quiet" },
        .create_no_window = true,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } },
    });
    if (!out.term.success() or ctx.canceled()) return;
    self.names = try parse(ctx.a, out.stdout);
}

fn parse(a: std.mem.Allocator, raw: Str) ![]const Str {
    // Redirected output defaults to UTF-16LE unless WSL_UTF8 is enabled.
    const bytes = if (std.mem.findScalar(u8, raw, 0) != null or std.mem.startsWith(u8, raw, "\xff\xfe")) blk: {
        if (raw.len % 2 != 0) return error.InvalidWslOutput;
        const units = try a.alloc(u16, raw.len / 2);
        @memcpy(std.mem.sliceAsBytes(units), raw);
        break :blk try std.unicode.utf16LeToUtf8Alloc(a, units);
    } else raw;
    var lines = std.mem.tokenizeAny(u8, if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes, "\r\n");
    var result: std.ArrayList(Str) = .empty;
    while (lines.next()) |name| if (valid(name)) {
        try result.append(a, name);
    };
    return result.items;
}

test "WSL accepts UTF-8 and UTF-16LE names, never options or paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "Ubuntu-24.04\r\nArch 试验\r\n--help\r\n../other\r\n";
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, input);
    for ([_]Str{ input, std.mem.sliceAsBytes(wide) }) |raw| {
        const names = try parse(a, raw);
        try std.testing.expectEqual(2, names.len);
        try std.testing.expectEqualStrings("Arch 试验", names[1]);
    }
}
