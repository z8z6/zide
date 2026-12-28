//! Terminal process specification. argv is passed directly to CreateProcessW.
//! No shell expansion or concatenation with a command interpreter.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Program = struct {
    title: []const u8,
    location: ?[]const u8 = null,
    argv: []const []const u8,

    pub fn copy(self: Program, arena: Allocator) !Program {
        if (self.argv.len == 0 or !std.fs.path.isAbsoluteWindows(self.argv[0]) or
            std.mem.findScalar(u8, self.argv[0], '"') != null) return error.TerminalShell;
        const args = try arena.alloc([]const u8, self.argv.len);
        for (args, self.argv) |*dest, arg| {
            if (std.mem.findScalar(u8, arg, 0) != null) return error.TerminalShell;
            dest.* = try arena.dupe(u8, arg);
        }
        return .{ .title = try arena.dupe(u8, self.title), .argv = args, .location = if (self.location) |dir| try arena.dupe(u8, dir) else null };
    }
};

pub const Kind = union(enum) {
    powershell,
    cmd,
    external: Program,

    pub fn location(self: Kind, cwd: []const u8) []const u8 {
        return switch (self) {
            .external => |spec| spec.location orelse cwd,
            else => cwd,
        };
    }

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .cmd => "CMD",
            .powershell => "PowerShell",
            .external => |spec| spec.title,
        };
    }

    pub fn copy(self: Kind, arena: Allocator) !Kind {
        return switch (self) {
            .external => |spec| .{ .external = try spec.copy(arena) },
            else => self,
        };
    }

    pub fn arguments(self: Kind, arena: Allocator, system: []const u8) ![]const []const u8 {
        if (self == .external) return self.external.argv;
        const args = try arena.alloc([]const u8, if (self == .cmd) 2 else 3);
        args[0] = try std.fs.path.join(arena, &.{ system, if (self == .cmd) "cmd.exe" else "WindowsPowerShell\\v1.0\\powershell.exe" });
        args[1] = if (self == .cmd) "/D" else "-NoLogo";
        if (self == .powershell) args[2] = "-NoProfile";
        return args;
    }
};

/// Windows command-line parsing doubles backslashes before each quote,
/// including trailing ones before the argument's closing delimiter.
pub fn commandLine(a: Allocator, args: []const []const u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    for (args, 0..) |arg, i| {
        if (i > 0) try bytes.append(a, ' ');
        try bytes.append(a, '"');
        var slashes: usize = 0;
        for (arg) |c| {
            if (c == '\\') {
                slashes += 1;
                continue;
            }
            try bytes.appendNTimes(a, '\\', if (c == '"') slashes * 2 + 1 else slashes);
            try bytes.append(a, c);
            slashes = 0;
        }
        try bytes.appendNTimes(a, '\\', slashes * 2);
        try bytes.append(a, '"');
    }
    return bytes.toOwnedSlice(a);
}

test "terminal command round trips through Windows argument parsing" {
    const t = std.testing;
    const args = [_][]const u8{ "C:\\Program Files\\app.exe", "", "a b\\", "代理", "ab\\\"cd", "-oProxyCommand=\"C:\\a b.exe\" %h %p" };
    const cmd = try commandLine(t.allocator, &args);
    defer t.allocator.free(cmd);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(t.allocator, cmd);
    defer t.allocator.free(wide);
    var it = try std.process.Args.Iterator.Windows.init(t.allocator, wide);
    defer it.deinit();
    for (args) |arg| try t.expectEqualStrings(arg, it.next().?);
    try t.expect(it.next() == null);
}
