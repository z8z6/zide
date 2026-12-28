//! Resolve a saved launch against the live catalog. Only explicit launches
//! prepare processes. Executable paths are kept separate from arguments.
const std = @import("std");
const m = @import("model.zig");
const commands = @import("commands.zig");
const Str = m.Str;
const A = m.Allocator;
const path = std.fs.path;
const Map = std.process.Environ.Map;

pub const Invocation = struct {
    command: m.Command,
    context: ?m.Context = null,
    item: ?m.Target = null,
};

/// Separate variables with semicolons. Quoted values can include semicolons.
/// Validation and submission use the same parser. Never echo these values.
pub fn environment(text: Str, env: ?*Map) !void {
    if (std.mem.findAny(u8, text, "\x00\r\n") != null) return error.InvalidEnvironment;
    var rest = text;
    while (rest.len > 0) {
        var quoted = false;
        var n: usize = 0;
        while (n < rest.len) : (n += 1) {
            if (rest[n] == '"') quoted = !quoted;
            if (!quoted and rest[n] == ';') break;
        }
        if (quoted) return error.InvalidEnvironment;
        const pair = std.mem.trim(u8, rest[0..n], " \t");
        rest = rest[@min(n + 1, rest.len)..];
        if (pair.len == 0) continue;
        const split = std.mem.findScalar(u8, pair, '=') orelse return error.InvalidEnvironment;
        const key = std.mem.trim(u8, pair[0..split], " \t");
        if (key.len == 0 or std.mem.findAny(u8, key, "\" \t") != null) return error.InvalidEnvironment;
        var value = std.mem.trim(u8, pair[split + 1 ..], " \t");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];
        if (env) |map| try map.put(key, value);
    }
}

pub fn validate(profile: m.Launch) !void {
    if (profile.name.len == 0) return error.MissingConfigurationName;
    if (profile.key.len == 0 and profile.program.len == 0) return error.MissingProgram;
    if (profile.key.len == 0 and profile.before_build) return error.NoAssociatedBuild;
    for ([_]Str{ profile.name, profile.cwd, profile.arguments, profile.program, profile.target, profile.build_target }) |s| {
        if (std.mem.findAny(u8, s, "\x00\r\n") != null) return error.InvalidCommand;
    }
    try environment(profile.environment, null);
}

pub fn directory(a: A, book: *const m.Catalog, profile: m.Launch) !Str {
    const base = if (profile.key.len > 0) book.entries.items[book.find(profile.key) orelse return error.MissingBuildEntry].root else book.base;
    return if (profile.cwd.len == 0) base else try path.resolveAlloc(a, &.{ base, profile.cwd });
}

pub fn select(ctx: m.Context, kind: m.LaunchKind, profile: m.Launch) !?m.Target {
    if (ctx.kind == .custom) return null;
    if (profile.target.len == 0) {
        if (kind == .tests) return null;
        return error.SelectExecutable;
    }
    const list = if (kind == .tests) ctx.tests else ctx.targets;
    var match: ?m.Target = null;
    var count: usize = 0;
    for (list) |target| {
        if (!m.eq(profile.target, target.name)) continue;
        if (kind == .run and ctx.kind != .cmake and !target.runnable) return error.SelectExecutable;
        count += 1;
        if (match == null or target.number == profile.number) match = target;
    }
    if (count == 0) return error.TargetNotFound;
    if (count > 1 and (profile.number == 0 or match.?.number != profile.number)) return error.AmbiguousTest;
    return match;
}

pub fn prepare(a: A, io: std.Io, env: *const Map, book: *const m.Catalog, kind: m.LaunchKind, profile: m.Launch) !Invocation {
    try validate(profile);
    const cwd = try directory(a, book, profile);
    if ((try std.Io.Dir.cwd().statFile(io, cwd, .{})).kind != .directory) return error.NotDir;
    const args = try m.split(a, profile.arguments);
    if (profile.program.len > 0) {
        const raw = std.mem.trim(u8, profile.program, "\"");
        if (raw.len == 0 or std.mem.findScalar(u8, raw, '"') != null) return error.MissingProgram;
        const tools = @import("tools.zig");
        const resolved = try tools.program(a, book.tools, raw);
        try tools.requireProgram(io, raw, resolved);
        const exe = if (!m.eq(raw, resolved)) resolved else if (path.isAbsolute(raw) or path.dirname(raw) != null or m.isFile(io, try path.join(a, &.{ cwd, raw })))
            try path.resolveAlloc(a, &.{ cwd, raw })
        else
            raw;
        const argv = try std.mem.concat(a, Str, &.{ &.{exe}, args });
        return .{ .command = .{
            .cwd = cwd,
            .argv = argv,
            .purpose = if (kind == .run) .run else .tests,
            .title = profile.name,
            .environment = profile.environment,
        } };
    }
    const ctx = book.entries.items[book.find(profile.key) orelse return error.MissingBuildEntry];
    const item = try select(ctx, kind, profile);
    const action: commands.Action = if (kind == .run) .run else if (item != null) .test_one else .test_all;
    var cmd = try commands.prepare(a, io, env, book, ctx, action, item);
    var argv: std.ArrayList(Str) = .empty;
    try argv.appendSlice(a, cmd.argv);
    const installed = kind == .run and ctx.installedProgram(profile.target) != null;
    if (!installed and !m.samePath(cwd, ctx.root)) {
        // Preserve which project is launched when the process cwd changes.
        switch (ctx.kind) {
            .zig => try argv.appendSlice(a, &.{ "--build-file", try path.join(a, &.{ ctx.root, "build.zig" }) }),
            .gradle => try argv.appendSlice(a, &.{ "--project-dir", ctx.root }),
            .cmake => if (kind == .tests and ctx.test_preset.len != 0) return error.PresetRequiresSourceDirectory,
            .custom => {},
        }
    }
    if (args.len != 0) {
        if (!installed and kind == .run and ctx.kind == .zig) try argv.append(a, "--");
        if (kind == .run and ctx.kind == .gradle) {
            try argv.append(a, try std.mem.concat(a, u8, &.{ "--args=", profile.arguments }));
        } else try argv.appendSlice(a, args);
    }
    cmd.title = profile.name;
    cmd.cwd = cwd;
    cmd.environment = profile.environment;
    cmd.argv = argv.items;
    return .{ .command = cmd, .context = ctx, .item = item };
}

test "independent configuration sets, rename, duplicate protection and removal" {
    const t = std.testing;
    var tmp = std.heap.ArenaAllocator.init(t.allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    var settings: m.Settings = .{};
    settings.run_configs = try settings.run_configs.update(a, "", .{ .name = "Debug", .program = "run one" });
    settings.test_configs = try settings.test_configs.update(a, "", .{ .name = "Debug", .program = "test one" });
    settings.run_configs = try settings.run_configs.update(a, "", .{ .name = "Release", .program = "run two" });
    try t.expectError(error.DuplicateConfigurationName, settings.run_configs.update(a, "Release", .{ .name = "debug", .program = "x" }));
    settings.run_configs = try settings.run_configs.update(a, "Release", .{ .name = "CLI", .program = "run two" });
    try t.expectEqualStrings("CLI", settings.run_configs.active);
    settings.run_configs = try settings.run_configs.update(a, "CLI", null);
    try t.expectEqualStrings("run one", settings.run_configs.selected().?.program);
    try t.expectEqualStrings("test one", settings.test_configs.selected().?.program);
    try t.expectError(error.ConfigurationChanged, settings.run_configs.update(a, "Release", null));
}

test "environment values allow path lists, are validated, and do not appear in command output" {
    const t = std.testing;
    const a = t.allocator;
    var env = Map.init(a);
    defer env.deinit();
    const vars = "A=hi; VAR=\"D:/one;E:/two\"; EMPTY=;B=x=y";
    try environment(vars, &env);
    try t.expectEqualStrings("D:/one;E:/two", env.get("VAR").?);
    try t.expectEqualStrings("", env.get("EMPTY").?);
    try t.expectEqualStrings("x=y", env.get("B").?);
    try t.expectError(error.InvalidEnvironment, environment("BROKEN", null));
    try t.expectError(error.InvalidEnvironment, environment("X=\"oops", null));
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const book: m.Catalog = .{ .roots = &.{"."}, .base = ".", .file = "" };
    const invocation = try prepare(scratch.allocator(), t.io, &env, &book, .run, .{
        .name = "Sample",
        .program = "cmake",
        .arguments = "-E echo \"a b\"",
        .environment = vars,
    });
    try t.expectEqualStrings("cmake -E echo \"a b\"", try invocation.command.text(scratch.allocator()));
    try t.expectEqual(.run, invocation.command.purpose);
}
