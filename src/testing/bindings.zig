//! Exercise the two real addTranslateC modules from this checkout. Both are
//! imported as "bindings"; their wrappers and included SDK headers differ.
const std = @import("std");
const Ref = @import("../lsp/zig_native.zig");
const Bridge = @import("../lsp/zig_c.zig");
const Headers = @import("../lsp/header_search.zig");
const sources = @import("../index/sources.zig");

pub fn verify(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig = init.environ_map.get(@import("scenario.zig").spec(.visualization).flag.?) orelse return error.MissingZig;
    const dirs = try Headers.directories(a, &.{ .zig_executable = &.{zig} }, init.environ_map);
    const examples = [_]struct { file: []const u8, ref: []const u8, header: []const u8 }{
        .{ .file = "ui/src/win/window.zig", .ref = "win.GetClientRect", .header = "winuser.h" },
        .{ .file = "ui/src/vulkan/context.zig", .ref = "vk.vkCreateInstance", .header = "vulkan_core.h" },
    };
    for (examples) |example| {
        const text = try a.dupeSentinel(u8, try (sources.File{ .path = example.file }).read(a, init.io), 0);
        const start = std.mem.find(u8, text, example.ref) orelse return error.MissingBindingCall;
        const reference = try Ref.at(a, text, start + example.ref.len - 1) orelse return error.MissingBinding;
        var job = Bridge{
            .ref = reference,
            .origin = example.file,
            .module_source = .{ .path = "ui/build.zig" },
            .files = &.{ .{ .path = "ui/src/win/windows.h" }, .{ .path = "ui/src/vulkan/vulkan.h" } },
            .dirs = dirs,
        };
        var flag = std.atomic.Value(bool).init(false);
        try job.run(.{ .a = a, .io = init.io, .stop = &flag });
        const loc = job.result orelse {
            std.debug.print("Failed to resolve {s} from {s}\n", .{ example.ref, example.file });
            for (job.ref.headers) |h| std.debug.print("  header {s}\n", .{h});
            for (dirs) |dir| std.debug.print("  include {s}\n", .{dir});
            return error.UnresolvedBinding;
        };
        if (!std.ascii.eqlIgnoreCase(std.fs.path.basename(loc.path), example.header)) return error.WrongBindingHeader;
        const header = try (sources.File{ .path = loc.path }).read(a, init.io);
        var lines = std.mem.splitScalar(u8, header, '\n');
        for (0..loc.position.line) |_| _ = lines.next() orelse return error.MissingHeaderLine;
        const line = lines.next() orelse return error.MissingHeaderLine;
        const at = std.mem.find(u8, line, reference.symbol) orelse return error.WrongBindingToken;
        if (try std.unicode.calcUtf16LeLen(line[0..at]) != loc.position.character) return error.WrongBindingColumn;
        std.debug.print("Zig binding {s} -> {s}:{d}\n", .{ example.ref, loc.path, loc.position.line + 1 });
    }
}
