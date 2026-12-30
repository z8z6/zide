//! Passive hints before the first configure. Never evaluate CMake expressions.
const std = @import("std");
const Reader = @import("../build/cmake_source.zig");
const Context = @import("../workspace/path.zig").Context;
const Str = []const u8;
const A = std.mem.Allocator;
const Flags = std.ArrayList(Str);
const Self = @This();
const eq = std.ascii.eqlIgnoreCase;

common: Flags = .empty,
cpp_standard: ?Str = null,
targets: std.StringHashMapUnmanaged(Flags) = .empty,
sources: std.HashMapUnmanaged(Str, Str, Context, 80) = .empty,

fn localPath(a: A, root: Str, raw: Str) !?Str {
    var value = raw;
    for ([_]Str{ "${PROJECT_SOURCE_DIR}", "${CMAKE_SOURCE_DIR}", "${CMAKE_CURRENT_SOURCE_DIR}" }) |prefix| {
        if (std.mem.eql(u8, raw, prefix)) return root;
        if (std.mem.startsWith(u8, raw, prefix) and raw[prefix.len] == '/') value = raw[prefix.len + 1 ..];
    }
    if (value.len == 0 or std.mem.findAny(u8, value, "$;\r\n\x00") != null) return null;
    return try std.fs.path.resolveAlloc(a, &.{ root, value });
}

pub fn read(a: A, io: std.Io, dir: std.Io.Dir, root: Str) !Self {
    const text = dir.readFileAlloc(io, "CMakeLists.txt", a, .limited(2 << 20)) catch return .{};
    var reader = Reader{ .text = text };
    var hints: Self = .{};
    var conditional: usize = 0;
    while (reader.nextCommand()) |cmd| {
        const name = cmd.name;
        if (eq(name, "if")) conditional += 1;
        if (eq(name, "endif")) conditional -|= 1;
        if (conditional != 0 or cmd.args.len == 0) continue;
        const target = cmd.args[0];
        if (target.len == 0) continue;
        if (eq(name, "set") and eq(target, "CMAKE_CXX_STANDARD") and cmd.args.len == 2) {
            hints.cpp_standard = standard(cmd.args[1]);
            continue;
        }
        const sources = eq(name, "add_executable") or eq(name, "add_library") or eq(name, "target_sources");
        const includes = eq(name, "target_include_directories") or eq(name, "include_directories");
        const defines = eq(name, "target_compile_definitions") or eq(name, "add_compile_definitions");
        const features = eq(name, "target_compile_features");
        if (!sources and !includes and !defines and !features) continue;
        const scoped = sources or std.ascii.startsWithIgnoreCase(name, "target_");
        if (scoped and std.mem.findScalar(u8, target, '$') != null) continue;
        const flags = if (scoped) blk: {
            const entry = try hints.targets.getOrPut(a, target);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            break :blk entry.value_ptr;
        } else &hints.common;
        var interface = false;
        for (cmd.args[@intFromBool(scoped)..]) |arg| {
            if (eq(arg, "INTERFACE") or eq(arg, "PUBLIC") or eq(arg, "PRIVATE")) {
                interface = eq(arg, "INTERFACE");
                continue;
            }
            if (interface or arg.len == 0) continue;
            if (sources) {
                if (std.fs.path.extension(arg).len == 0) continue;
                const file = try localPath(a, root, arg) orelse continue;
                try hints.sources.putContext(a, file, target, .{});
            } else if (includes) {
                if (eq(arg, "SYSTEM") or eq(arg, "BEFORE") or eq(arg, "AFTER")) continue;
                const path = try localPath(a, root, arg) orelse continue;
                try flags.append(a, try std.mem.concat(a, u8, &.{ "-I", path }));
            } else if (defines and std.mem.findAny(u8, arg, "$;\r\n\x00") == null) {
                try flags.append(a, if (std.mem.startsWith(u8, arg, "-D")) arg else try std.mem.concat(a, u8, &.{ "-D", arg }));
            } else if (features and std.mem.startsWith(u8, arg, "cxx_std_")) {
                try flags.append(a, standard(arg[8..]) orelse continue);
            }
        }
    }
    return hints;
}

fn standard(version: Str) ?Str {
    inline for (.{ "98", "11", "14", "17", "20", "23", "26" }) |v| {
        if (std.mem.eql(u8, version, v)) return "-std=c++" ++ v;
    }
    return null;
}

pub fn append(self: *const Self, a: A, file: Str, args: *Flags, c: bool, cl: bool) !void {
    try args.appendSlice(a, self.common.items);
    var mode = self.cpp_standard;
    if (self.sources.getContext(file, .{})) |target| for (self.targets.get(target).?.items) |flag| {
        if (std.mem.startsWith(u8, flag, "-std=c++")) {
            mode = flag;
        } else try args.append(a, flag);
    };
    if (c) return;
    const flag = mode orelse return;
    if (!cl) return args.append(a, flag);
    const version = flag["-std=c++".len..];
    if (eq(version, "98") or eq(version, "11")) return;
    if (eq(version, "23") or eq(version, "26")) return args.append(a, "-std:c++latest");
    try args.append(a, try std.mem.concat(a, u8, &.{ "-std:", flag[5..] }));
}
