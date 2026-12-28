//! Discover literal aliases for the picker. OpenSSH itself resolves Include,
//! HostName, Match, identities, jump chains and all other SSH semantics.
const std = @import("std");
const proxy = @import("../net/proxy.zig");

pub fn aliases(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var items: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, text, "\xef\xbb\xbf"), "\r\n");
    while (lines.next()) |line| {
        var tokens = std.mem.tokenizeAny(u8, line[0 .. std.mem.findScalar(u8, line, '#') orelse line.len], " \t=");
        if (!std.ascii.eqlIgnoreCase(tokens.next() orelse continue, "host")) continue;
        next: while (tokens.next()) |raw| {
            const name = std.mem.trim(u8, raw, "\"");
            if (!proxy.validHost(name)) continue;
            for (items.items) |other| if (std.ascii.eqlIgnoreCase(other, name)) continue :next;
            try items.append(arena, name);
            if (items.items.len == 512) return items.items;
        }
    }
    return items.items;
}

test "only concrete SSH aliases are shown, config directives are never run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try aliases(arena.allocator(), "Host  foo bar !internal *.org # e\r\n HostName nope\nhOST=\"Foo\" baz\nHost *\nMatch exec xxx");
    try std.testing.expectEqual(3, names.len);
    try std.testing.expectEqualStrings("baz", names[2]);
}
