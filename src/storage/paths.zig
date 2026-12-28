//! The launch directory is irrelevant. Only the small location record stays
//! in the installation's default config folder after a change of data root.
const std = @import("std");
const Atomic = @import("atomic.zig");
const Storage = @This();
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const path = std.fs.path;

pub const Category = enum { config, cache, logs, temp, recovery };
pub const categories = [_]Category{ .config, .cache, .logs, .temp, .recovery };
pub const project_dir = ".zide";
const Record = struct { root: []const u8 };

/// Own all strings as one unit. A candidate can be validated independently
/// before any app state or settings from the previous location are replaced.
pub const Location = struct {
    arena: std.heap.ArenaAllocator.State,
    root: []const u8,
    paths: [categories.len][]const u8,

    fn init(a: Allocator, absolute: []const u8) !Location {
        if (!path.isAbsolute(absolute) or std.mem.findScalar(u8, absolute, 0) != null) return error.InvalidDataPath;
        var arena = std.heap.ArenaAllocator.init(a);
        errdefer arena.deinit();
        const tmp = arena.allocator();
        const root = try path.resolveAlloc(tmp, &.{absolute});
        var paths: [categories.len][]const u8 = undefined;
        for (categories) |kind| {
            paths[@backingInt(kind)] = try path.join(tmp, &.{ root, @tagName(kind) });
        }
        return .{ .arena = arena.state, .root = root, .paths = paths };
    }
    pub fn deinit(self: *Location, a: Allocator) void {
        self.arena.promote(a).deinit();
        self.* = undefined;
    }
    pub fn dir(self: *const Location, kind: Category) []const u8 {
        return self.paths[@backingInt(kind)];
    }
    fn ensure(self: *const Location, io: std.Io) !void {
        const cwd = Dir.cwd();
        for (self.paths) |folder| {
            try cwd.createDirPath(io, folder);
            const sub = try cwd.openDir(io, folder, .{});
            defer sub.close(io);
            // A directory can exist yet be read-only. An uncommitted atomic
            // file checks actual create access and leaves no probe behind.
            var probe = try sub.createFileAtomic(io, "zide-write-test", .{});
            probe.deinit(io);
        }
    }
};

// Anchor paths live in the launch arena, outside the swappable location.
default_root: []const u8,
record: []const u8,
legacy_dir: ?[]const u8 = null,
location: Location,
problem: ?anyerror = null,
temporary: bool = false,

pub fn init(process: std.process.Init) !Storage {
    const tmp = process.arena.allocator();
    const override = process.environ_map.get("ZIDE_STATE");
    const base = if (override) |value|
        try path.resolveAlloc(tmp, &.{ try std.process.currentPathAlloc(process.io, tmp), value })
    else
        try path.join(tmp, &.{ try std.process.executableDirPathAlloc(process.io, tmp), "data" });
    const legacy = if (override != null) base else if (process.environ_map.get("LOCALAPPDATA")) |old|
        try path.join(tmp, &.{ old, "Zide" })
    else
        null;
    var result = try open(process.gpa, process.io, tmp, base, override != null);
    result.legacy_dir = legacy;
    return result;
}

/// Upgrades may read the old installation's configuration. A newly chosen
/// data root must never silently import another location's SSH profiles.
pub fn legacyFor(self: *const Storage, root: []const u8) ?[]const u8 {
    return if (std.ascii.eqlIgnoreCase(root, self.default_root)) self.legacy_dir else null;
}

fn needsChoice(root: []const u8, explicit: bool) bool {
    return !explicit and std.ascii.startsWithIgnoreCase(root, "C:");
}

fn readRecord(io: std.Io, tmp: Allocator, file: []const u8, base: []const u8) !?[]const u8 {
    const bytes = Dir.cwd().readFileAlloc(io, file, tmp, .limited(256 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const record = std.json.parseFromSliceLeaky(Record, tmp, bytes, .{}) catch return error.InvalidDataPath;
    if (std.mem.eql(u8, record.root, ".")) return base;
    if (!path.isAbsolute(record.root) or std.mem.findScalar(u8, record.root, 0) != null) return error.InvalidDataPath;
    return record.root;
}

/// Startup can continue in memory if the saved drive is unavailable. Never
/// fall back to a different data directory without telling the user.
pub fn open(a: Allocator, io: std.Io, tmp: Allocator, base: []const u8, explicit: bool) !Storage {
    const file = try path.join(tmp, &.{ base, "config", "storage.json" });
    var failure: ?anyerror = null;
    const saved = readRecord(io, tmp, file, base) catch |err| blk: {
        failure = err;
        break :blk null;
    };
    const location = try Location.init(a, saved orelse base);
    if (failure == null) {
        if (needsChoice(location.root, explicit or saved != null)) {
            failure = error.ChooseDataPath;
        } else {
            location.ensure(io) catch |err| {
                failure = err;
            };
        }
    }
    return .{ .default_root = base, .record = file, .location = location, .problem = failure };
}
pub fn deinit(self: *Storage, a: Allocator) void {
    self.location.deinit(a);
}
pub fn dir(self: *const Storage, kind: Category) ?[]const u8 {
    return if (self.problem == null) self.location.dir(kind) else null;
}
pub fn isDefault(self: *const Storage) bool {
    return std.ascii.eqlIgnoreCase(self.default_root, self.location.root);
}

pub fn prepare(a: Allocator, io: std.Io, root: []const u8) !Location {
    var next = try Location.init(a, root);
    errdefer next.deinit(a);
    try next.ensure(io);
    return next;
}

fn remember(self: *const Storage, a: Allocator, io: std.Io, root: []const u8) !void {
    // Returning to the default must keep working after moving a portable copy.
    const selected = if (std.ascii.eqlIgnoreCase(self.default_root, root)) "." else root;
    const json = try std.json.Stringify.valueAlloc(a, Record{ .root = selected }, .{ .whitespace = .indent_2 });
    defer a.free(json);
    try Atomic.replace(io, self.record, json, .{ .create_parent = true });
}

/// Takes ownership of an already checked location. A read-only installation
/// can still use a user-selected directory for the current run.
pub fn activate(self: *Storage, a: Allocator, io: std.Io, next: Location) void {
    self.temporary = false;
    self.remember(a, io, next.root) catch {
        self.temporary = true;
    };
    self.location.deinit(a);
    self.location = next;
    self.problem = null;
}

/// Freeze the selected paths for an IDE-initiated local Zig task. Child
/// processes inherit these overrides without changing the user's environment.
pub fn buildEnvironment(self: *const Storage, a: Allocator, base: *const std.process.Environ.Map, project: []const u8) !std.process.Environ.Map {
    const cache = self.dir(.cache) orelse return error.MissingStateDirectory;
    const temp = self.dir(.temp) orelse return error.MissingStateDirectory;
    var env = try base.clone(a);
    errdefer env.deinit();
    const global = try path.join(a, &.{ cache, "zig" });
    defer a.free(global);
    const local = try path.join(a, &.{ project, project_dir, "cache", "zig" });
    defer a.free(local);
    try env.put("ZIG_GLOBAL_CACHE_DIR", global);
    try env.put("ZIG_LOCAL_CACHE_DIR", local);
    try env.put("TEMP", temp);
    try env.put("TMP", temp);
    return env;
}

test "data root round trips, preserves files and does not fall back when a drive becomes unusable" {
    const t = std.testing;
    var folder = t.tmpDir(.{});
    defer folder.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    const root = try folder.dir.realPathFileAlloc(t.io, ".", tmp);
    const base = try path.join(tmp, &.{ root, "data" });
    const other = try path.join(tmp, &.{ root, "其他 数据" });
    var data = try open(t.allocator, t.io, tmp, base, false);
    defer data.deinit(t.allocator);
    try t.expect(data.isDefault() and data.problem == null);
    for (categories) |kind| {
        const child = try Dir.cwd().openDir(t.io, data.dir(kind).?, .{ .iterate = true });
        defer child.close(t.io);
        var it = child.iterate();
        try t.expect(try it.next(t.io) == null);
    }
    try folder.dir.writeFile(t.io, .{ .sub_path = "data/recovery/keep.txt", .data = "draft" });
    try folder.dir.writeFile(t.io, .{ .sub_path = "occupied", .data = "keep" });
    const occupied = try path.join(tmp, &.{ root, "occupied" });
    if (prepare(t.allocator, t.io, occupied)) |loc| {
        var wrong = loc;
        wrong.deinit(t.allocator);
        return error.AcceptedFileAsFolder;
    } else |_| {}
    try t.expect(data.isDefault());
    try t.expectError(error.InvalidDataPath, prepare(t.allocator, t.io, "relative"));
    var inherited = std.process.Environ.Map.init(t.allocator);
    defer inherited.deinit();
    try inherited.put("TEMP", "user-temp");
    var build = try data.buildEnvironment(t.allocator, &inherited, root);
    defer build.deinit();
    data.activate(t.allocator, t.io, try prepare(t.allocator, t.io, other));
    try t.expectEqualStrings("user-temp", inherited.get("TEMP").?);
    try t.expectEqualStrings(try path.join(tmp, &.{ base, "temp" }), build.get("TEMP").?);
    try t.expectEqualStrings(try path.join(tmp, &.{ base, "cache", "zig" }), build.get("ZIG_GLOBAL_CACHE_DIR").?);
    try t.expectEqualStrings(try path.join(tmp, &.{ root, ".zide", "cache", "zig" }), build.get("ZIG_LOCAL_CACHE_DIR").?);
    try t.expect(!data.temporary and !data.isDefault());
    var again = try open(t.allocator, t.io, tmp, base, false);
    defer again.deinit(t.allocator);
    try t.expectEqualStrings(other, again.location.root);
    try t.expectEqualStrings("draft", try folder.dir.readFileAlloc(t.io, "data/recovery/keep.txt", tmp, .limited(20)));
    try folder.dir.writeFile(t.io, .{ .sub_path = "data/config/storage.json", .data = "invalid" });
    var broken = try open(t.allocator, t.io, tmp, base, false);
    defer broken.deinit(t.allocator);
    try t.expect(broken.dir(.config) == null);
    try t.expectEqual(error.InvalidDataPath, broken.problem.?);
    broken.activate(t.allocator, t.io, try prepare(t.allocator, t.io, base));
    try t.expect(broken.isDefault() and broken.problem == null and !broken.temporary);
    const relocated = try path.join(tmp, &.{ root, "portable", "data" });
    try t.expectEqualStrings(relocated, (try readRecord(t.io, tmp, broken.record, relocated)).?);
    broken.legacy_dir = root;
    try t.expectEqualStrings(root, broken.legacyFor(base).?);
    try t.expect(broken.legacyFor(other) == null);
}

test "C drive needs an explicit selection only for the implicit default" {
    const t = std.testing;
    try t.expect(needsChoice("c:\\Apps\\Zide\\data", false));
    try t.expect(!needsChoice("C:\\selected", true));
    try t.expect(!needsChoice("E:\\Apps\\Zide\\data", false));
}
