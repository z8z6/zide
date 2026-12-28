//! Offline sources. Only ASCII identifiers enter code or build files.
//! The user's full display name is preserved in the directory and README.
const std = @import("std");
const project = @import("root.zig");
const Str = []const u8;
const A = std.mem.Allocator;

fn identifier(name: Str, buffer: *[48]u8) Str {
    var n: usize = 0;
    var gap = false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            gap = n > 0;
            continue;
        }
        if (n + @as(usize, @intFromBool(gap)) + 1 > buffer.len) break;
        if (gap) {
            buffer[n] = '_';
            n += 1;
            gap = false;
        }
        buffer[n] = std.ascii.toLower(c);
        n += 1;
    }
    // A legal directory such as "CON++" can normalize to a device name.
    project.validateName(buffer[0..n]) catch return "app";
    return buffer[0..n];
}

pub fn render(a: A, t: project.Template, file: project.File, name: Str) ![]u8 {
    var buffer: [48]u8 = undefined;
    const id = identifier(name, &buffer);
    const tags = [_]struct { key: Str, value: Str }{
        .{ .key = "@id@", .value = id },
        .{ .key = "@name@", .value = if (std.mem.eql(u8, file.path, "README.md")) name else id },
        .{ .key = "@main@", .value = t.mainFile() },
        .{ .key = "@command@", .value = t.command },
        .{ .key = "@script@", .value = if (t.selected == .typescript) "ts" else "js" },
    };

    // Expand only source tokens. Literal @ in package scopes and any tokens
    // inside the display name must survive unchanged.
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var rest = file.body;
    while (std.mem.findScalar(u8, rest, '@')) |i| {
        try out.appendSlice(a, rest[0..i]);
        rest = rest[i..];
        for (tags) |tag| {
            if (!std.mem.startsWith(u8, rest, tag.key)) continue;
            try out.appendSlice(a, tag.value);
            rest = rest[tag.key.len..];
            break;
        } else {
            try out.append(a, '@');
            rest = rest[1..];
        }
    }
    try out.appendSlice(a, rest);
    return out.toOwnedSlice(a);
}
