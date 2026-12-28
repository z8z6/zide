//! One workspace choice drives build, run and debug. Resolve names against
//! the latest catalog on every action. No row index escapes a discovery pass.
const std = @import("std");
const m = @import("model.zig");
const cmd = @import("commands.zig");
const launch = @import("launch.zig");
const A = m.Allocator;
const Map = std.process.Environ.Map;
const Str = m.Str;
const path = std.fs.path;
const Target = @This();

choice: m.Pin,
profile: m.Launch,
ctx: ?m.Context,
item: ?m.Target = null,

pub fn row(ctx: m.Context, mode: m.Mode, item: ?m.Target, generator: bool) m.Pin {
    const t = item orelse m.Target{ .name = "" };
    return .{
        .key = ctx.key,
        .target = t.name,
        .number = t.number,
        .mode = if (t.testing) .tests else mode,
        .generator = generator,
    };
}

pub fn resolve(book: *const m.Catalog, native: ?m.Targets) !Target {
    const pin = book.settings.active;
    if (pin.empty()) return error.NoBuildEntry;
    const config: m.Launch = if (pin.profile.len != 0)
        book.settings.currentProfile() orelse return error.ConfigurationChanged
    else
        .{ .key = pin.key, .target = pin.target, .name = if (pin.target.len != 0) pin.target else "Default", .number = pin.number };
    if (!m.eq(pin.key, config.key) or !m.eq(pin.target, config.target) or pin.number != config.number) return error.ConfigurationChanged;
    var result: Target = .{ .choice = pin, .profile = config, .ctx = null };
    if (pin.key.len == 0) return result;
    const ctx = book.entries.items[book.find(pin.key) orelse return error.MissingBuildEntry];
    result.ctx = ctx;
    if (ctx.kind == .cmake and !ctx.configured) return error.ConfigureProjectFirst;
    if (ctx.kind == .custom or pin.target.len == 0) return result;
    if (pin.mode == .tests) {
        const item = try launch.select(ctx, .tests, config) orelse return error.SelectTest;
        if (item.disabled) return error.TestDisabled;
        result.item = item;
    } else {
        const list = if (pin.generator) native orelse return error.NoGeneratorTargets else ctx.targets;
        for (list) |t| {
            if (!m.eq(t.name, pin.target)) continue;
            result.item = t;
            break;
        } else return error.TargetNotFound;
    }
    return result;
}

/// Building a single test means building its executable, not passing a
/// CTest name to cmake --build. Never silently substitute the whole tree.
pub fn buildItem(self: Target) !?m.Target {
    const ctx = self.ctx orelse return error.NoAssociatedBuild;
    if (ctx.kind == .custom) return null;
    var name = self.profile.build_target;
    if (name.len == 0) {
        // Zig's run step launches the executable itself. The hammer must
        // only build/install the application, never run it as a side effect.
        if (ctx.kind == .zig and self.choice.profile.len == 0) {
            if (self.item) |t| {
                if (t.runnable and ctx.installedProgram(t.name) == null) return null;
                if (t.testing) return t;
            }
        }
        if (self.choice.mode == .build) return self.item;
        if (ctx.kind == .cmake) {
            const t = self.item orelse return error.NoAssociatedBuild;
            const info = t.test_info orelse return error.NoAssociatedBuild;
            name = info.build_target;
        } else if (ctx.kind == .gradle) {
            const t = self.item orelse return error.NoAssociatedBuild;
            const cut = (std.mem.findScalarLast(u8, t.name, ':') orelse return error.NoAssociatedBuild) + 1;
            for (ctx.targets) |candidate| {
                if (std.mem.startsWith(u8, candidate.name, t.name[0..cut]) and m.eq(candidate.name[cut..], "testClasses")) return candidate;
            }
        }
        if (name.len == 0) return error.NoAssociatedBuild;
    }
    for (ctx.targets) |t| if (m.eq(t.name, name)) return t;
    return error.TargetNotFound;
}

pub fn build(self: Target, a: A, io: std.Io, env: *const Map, book: *const m.Catalog) !launch.Invocation {
    const ctx = self.ctx orelse return error.NoAssociatedBuild;
    const item = try self.buildItem();
    const command = try cmd.prepare(a, io, env, book, ctx, .build, item);
    return .{ .command = command, .context = ctx, .item = item };
}

pub fn run(self: Target, a: A, io: std.Io, env: *const Map, book: *const m.Catalog) !launch.Invocation {
    if (self.choice.generator) return error.SelectExecutable;
    if (self.choice.profile.len == 0) {
        const ctx = self.ctx orelse return error.NoBuildEntry;
        const op: cmd.Action = if (self.choice.mode == .tests)
            (if (self.item == null) .test_all else .test_one)
        else
            .run;
        if (op == .run and ctx.kind != .custom) {
            const item = self.item orelse return error.SelectExecutable;
            if (ctx.kind != .cmake and !item.runnable) return error.SelectExecutable;
        }
        var command = try cmd.prepare(a, io, env, book, ctx, op, self.item);
        if (self.choice.test_filter.len != 0) {
            if (ctx.kind != .zig or op != .test_one or !ctx.zig_test_filter) return error.ConfigurationChanged;
            const flag = try std.mem.concat(a, u8, &.{ "-Dtest-filter=", self.choice.test_filter });
            command.argv = try std.mem.concat(a, Str, &.{ command.argv, &.{flag} });
        }
        return .{ .command = command, .context = ctx, .item = self.item };
    }
    return launch.prepare(a, io, env, book, self.choice.kind(), self.profile);
}

/// Raw CMake targets need an up-to-date executable. Saved profiles retain
/// their explicit pre-launch policy. Zig and Gradle already build on run.
pub fn beforeRun(self: Target, a: A, io: std.Io, env: *const Map, book: *const m.Catalog) !?launch.Invocation {
    if (self.profile.before_build) return try self.build(a, io, env, book);
    const ctx = self.ctx orelse return null;
    if (self.choice.profile.len != 0 or self.choice.generator) return null;
    if (ctx.installedProgram(self.choice.target) != null) return try self.build(a, io, env, book);
    if (ctx.kind != .cmake) return null;
    if (self.choice.mode == .build) {
        const t = self.item orelse return null;
        if (!t.runnable) _ = try @import("cmake.zig").executable(a, io, ctx, t);
        return try self.build(a, io, env, book);
    }
    if (self.item) |t| {
        const info = t.test_info orelse return null;
        if (info.build_target.len == 0) return null;
        return try self.build(a, io, env, book);
    }
    // CTest suites can share one launcher. Build each known executable
    // once and leave unrelated targets out of the build.
    var names: std.ArrayList(Str) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(a);
    for (ctx.tests) |t| {
        if (t.disabled) continue;
        const info = t.test_info orelse continue;
        const name = info.build_target;
        if (name.len == 0 or (try seen.getOrPut(a, name)).found_existing) continue;
        try names.append(a, name);
    }
    if (names.items.len == 0) return null;
    var command = try cmd.prepare(a, io, env, book, ctx, .build, .{ .name = names.items[0] });
    command.argv = try std.mem.concat(a, Str, &.{ command.argv, names.items[1..] });
    return .{ .command = command, .context = ctx };
}

pub const Debug = struct {
    program: Str,
    arguments: m.Strings,
    cwd: Str,
    environment: m.Strings,
    native_main: bool = false,
};

fn executable(a: A, io: std.Io, env: *const Map, cwd: Str, name: Str) !Str {
    const exe = if (path.extension(name).len == 0) try std.mem.concat(a, u8, &.{ name, ".exe" }) else name;
    if (!std.ascii.endsWithIgnoreCase(exe, ".exe")) return error.NotDebuggable;
    const local = try path.resolveAlloc(a, &.{ cwd, exe });
    if (m.isFile(io, local)) return local;
    if (path.dirname(exe) == null) {
        var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
        while (dirs.next()) |dir| {
            if (!path.isAbsolute(dir)) continue;
            const full = try path.resolveAlloc(a, &.{ dir, exe });
            if (m.isFile(io, full)) return full;
        }
    }
    return error.BuildTargetFirst;
}

/// Do not debug a test runner or a build tool in place of the user's binary.
pub fn debug(self: Target, a: A, io: std.Io, env: *const Map, book: *const m.Catalog) !Debug {
    var vars = Map.init(a);
    defer vars.deinit();
    // The LLDB target sees the same SDK variables as a regular run.
    try @import("tools.zig").applyWithPath(a, &vars, book.tools, env.get("PATH"));
    var argv: m.Strings = &.{};
    var cwd: Str = "";
    if (self.ctx != null and self.profile.program.len == 0 and ((self.ctx.?.kind == .zig and self.ctx.?.installedProgram(self.choice.target) == null) or self.ctx.?.kind == .gradle))
        return error.NotDebuggable;
    if (self.ctx != null and self.ctx.?.kind == .cmake and self.choice.mode == .tests and self.profile.program.len == 0) {
        const t = self.item orelse return error.SelectSingleTest;
        const details = t.test_info orelse return error.NotDebuggable;
        if (details.command.len == 0) return error.BuildTargetFirst;
        argv = details.command;
        cwd = if (details.cwd.len > 0) details.cwd else self.ctx.?.binary;
        if (self.profile.cwd.len > 0) cwd = try launch.directory(a, book, self.profile);
        for (details.environment) |v| {
            const sep = std.mem.findScalar(u8, v, '=') orelse continue;
            if (sep > 0) try vars.put(v[0..sep], v[sep + 1 ..]);
        }
    } else {
        const invocation = try self.run(a, io, env, book);
        argv = invocation.command.argv;
        cwd = invocation.command.cwd;
    }
    if (argv.len == 0) return error.NotDebuggable;
    try launch.environment(self.profile.environment, &vars);
    var pairs: std.ArrayList(Str) = .empty;
    var iter = vars.iterator();
    while (iter.next()) |entry| try pairs.append(a, try std.mem.concat(a, u8, &.{ entry.key_ptr.*, "=", entry.value_ptr.* }));
    return .{
        .program = try executable(a, io, env, cwd, argv[0]),
        .cwd = cwd,
        .arguments = argv[1..],
        .environment = pairs.items,
        .native_main = self.ctx != null and self.ctx.?.kind == .cmake and self.profile.program.len == 0,
    };
}

test "legacy selections migrate once and profiles are identified by group and name" {
    const t = std.testing;
    const program: m.Launch = .{ .name = "Local", .program = "example.exe" };
    const testcase: m.Launch = .{ .name = "Local", .program = "test.exe" };
    var settings: m.Settings = .{
        .active = .{ .key = "program", .target = "compile" },
        .tests = .{ .key = "cases", .target = "one", .number = 5 },
        .run_configs = .{ .items = &.{program} },
        .test_configs = .{ .items = &.{testcase} },
    };
    var tests_only = settings;
    tests_only.active = .{};
    tests_only.upgrade();
    try t.expectEqual(m.Mode.tests, tests_only.active.mode);
    try t.expectEqual(@as(usize, 5), tests_only.active.number);
    try t.expect(tests_only.tests.empty());
    settings.upgrade();
    try t.expectEqual(@as(u32, 2), settings.version);
    try t.expectEqualStrings("compile", settings.active.target);
    settings.active = .{};
    settings.upgrade();
    try t.expect(settings.active.empty());
    settings.active = .configured(.tests, testcase);
    var book: m.Catalog = .{ .roots = &.{}, .base = ".", .file = "", .settings = settings };
    try t.expectEqualStrings("test.exe", (try resolve(&book, null)).profile.program);
    book.settings.active = .configured(.run, program);
    try t.expectEqualStrings("example.exe", (try resolve(&book, null)).profile.program);
    book.settings.active.profile = "removed";
    try t.expectError(error.ConfigurationChanged, resolve(&book, null));
}

test "a CTest selection builds the executable and does not fall back to another case or the whole tree" {
    const t = std.testing;
    var info: m.TestInfo = .{ .build_target = "driver", .command = &.{"driver-cli.exe"} };
    var entries = [_]m.Context{.{
        .kind = .cmake,
        .configured = true,
        .root = ".",
        .title = "fixture",
        .key = "cmake/debug",
        .targets = &.{ .{ .name = "driver" }, .{ .name = "test-tools" } },
        .tests = &.{
            .{ .name = "same", .number = 2, .disabled = true, .testing = true },
            .{ .name = "same", .number = 4, .test_info = &info, .testing = true },
        },
    }};
    var book: m.Catalog = .{ .roots = &.{}, .base = ".", .file = "", .entries = .fromOwnedSlice(&entries) };
    const ctx = entries[0];
    book.settings.active = row(ctx, .build, ctx.tests[1], false);
    const selected = try resolve(&book, null);
    try t.expectEqual(m.Mode.tests, selected.choice.mode);
    try t.expectEqualStrings("driver", (try selected.buildItem()).?.name);
    book.settings.active.number = 0;
    try t.expectError(error.AmbiguousTest, resolve(&book, null));
    book.settings.active.number = 2;
    try t.expectError(error.TestDisabled, resolve(&book, null));
    book.settings.active = row(ctx, .tests, null, false);
    var suite = try resolve(&book, null);
    try t.expectError(error.NoAssociatedBuild, suite.buildItem());
    var env = Map.init(t.allocator);
    defer env.deinit();
    try t.expectError(error.SelectSingleTest, suite.debug(t.allocator, t.io, &env, &book));
    suite.profile.build_target = "test-tools";
    try t.expectEqualStrings("test-tools", (try suite.buildItem()).?.name);
    suite.profile.build_target = "gone";
    try t.expectError(error.TargetNotFound, suite.buildItem());
}
