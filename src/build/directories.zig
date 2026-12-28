//! Output directories belong to a CMake source and configuration, not to
//! the workspace root. Never move or remove an existing build tree.
const std = @import("std");
const m = @import("model.zig");
const cmake = @import("cmake.zig");
const A = m.Allocator;
const Str = m.Str;
const path = std.fs.path;

pub fn defaultName(config: Str) Str {
    return if (m.eq(config, "Release")) "build-release" else "build-debug";
}

pub fn value(settings: m.Settings, root: Str, config: Str) Str {
    for (settings.directories) |dir| {
        if (m.samePath(dir.root, root) and m.eq(dir.config, config)) return dir.path;
    }
    return defaultName(config);
}

/// A language session can start before build discovery. Read just the
/// saved paths, without walking the project or invoking a build tool.
pub fn searchOrder(a: A, io: std.Io, root: Str) ![2]Str {
    const Settings = struct { directories: []const m.BuildDirectory = &.{}, active: struct { key: Str = "" } = .{} };
    const saved: Settings = if (m.read(a, io, root, ".zide/build.json", 4 << 20)) |json|
        m.decode(Settings, a, json) catch .{}
    else |_|
        .{};
    var dirs: [2]Str = undefined;
    for ([_]Str{ "Debug", "Release" }, &dirs) |cfg, *dir| {
        const raw = value(.{ .directories = saved.directories }, root, cfg);
        dir.* = resolve(a, root, raw) catch try path.join(a, &.{ root, defaultName(cfg) });
    }
    const release = m.Context{ .kind = .cmake, .title = "", .root = root, .profile = "Release", .binary = dirs[1] };
    if (saved.active.key.len != 0 and m.eq(saved.active.key, try release.identity(a))) std.mem.swap(Str, &dirs[0], &dirs[1]);
    return dirs;
}

pub fn resolve(a: A, root: Str, raw: Str) !Str {
    const out = try path.resolveAlloc(a, &.{ root, raw });
    if (m.samePath(root, out) or path.dirname(out) == null) return error.InvalidBuildDirectory;
    return out;
}

pub fn legacy(a: A, base: Str, root: Str, config: Str) !Str {
    const hash = std.hash.Wyhash.hash(0, try m.normalized(a, root));
    return path.join(a, &.{ base, ".zide/build", try std.fmt.allocPrint(a, "{x}-{s}", .{ hash, config }) });
}

/// A cache from another source or single-config variant is never reusable.
pub fn validate(a: A, io: std.Io, root: Str, config: Str, out: Str) !void {
    const stat = std.Io.Dir.cwd().statFile(io, out, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .directory) return error.NotDir;
    const bytes = m.read(a, io, out, "CMakeCache.txt", 16 << 20) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    const cache = cmake.Cache.parse(bytes);
    if (!m.samePath(cache.source, root) or (cache.config.len != 0 and !std.ascii.eqlIgnoreCase(cache.config, config))) return error.BuildDirectoryInUse;
}

pub fn change(a: A, io: std.Io, settings: *m.Settings, ctx: m.Context, input: Str) !Str {
    if (!ctx.managed_variant) return error.NotManagedBuild;
    const trimmed = std.mem.trim(u8, input, " \t\"");
    const raw = if (trimmed.len == 0) defaultName(ctx.config) else trimmed;
    const out = try resolve(a, ctx.root, raw);
    const other = if (m.eq(ctx.config, "Release")) "Debug" else "Release";
    if (m.samePath(out, try resolve(a, ctx.root, value(settings.*, ctx.root, other)))) return error.BuildDirectoryInUse;
    try validate(a, io, ctx.root, ctx.config, out);
    var dirs: std.ArrayList(m.BuildDirectory) = .empty;
    for (settings.directories) |dir| {
        if (m.samePath(dir.root, ctx.root) and m.eq(dir.config, ctx.config)) continue;
        if (m.samePath(out, try resolve(a, dir.root, dir.path))) return error.BuildDirectoryInUse;
        try dirs.append(a, dir);
    }
    if (!m.samePath(out, try resolve(a, ctx.root, defaultName(ctx.config))))
        try dirs.append(a, .{ .root = ctx.root, .config = ctx.config, .path = raw });
    settings.directories = dirs.items;
    var next = ctx;
    next.binary = out;
    const key = try next.identity(a);
    try settings.rekey(a, ctx.key, key);
    return key;
}
