//! Zig and Gradle are programs. On open, collect only obvious literal
//! declarations. On request replace this preview with the tool's own list.
const std = @import("std");
const m = @import("model.zig");
const A = m.Allocator;
const Str = m.Str;

pub const Lists = struct {
    targets: m.Targets,
    tests: m.Targets,
    zig_programs: []const m.ZigProgram = &.{},
    zig_test_filter: bool = false,
};

const Builder = struct {
    all: std.ArrayList(m.Target) = .empty,
    tests: std.ArrayList(m.Target) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    fn add(self: *Builder, a: A, name: Str, detail: Str, testing: bool, run: bool) !void {
        if (name.len == 0 or name[0] == '-' or std.mem.findAny(u8, name, "\r\n\x00") != null) return;
        const slot = try self.seen.getOrPut(a, name);
        if (slot.found_existing) return;
        const item: m.Target = .{ .name = try a.dupe(u8, name), .detail = try a.dupe(u8, detail), .runnable = run, .testing = testing };
        slot.key_ptr.* = item.name;
        try self.all.append(a, item);
        if (testing) try self.tests.append(a, item);
    }
    fn finish(self: *Builder) Lists {
        return .{ .targets = self.all.items, .tests = self.tests.items };
    }
};
pub fn looksLikeTest(name: Str) bool {
    if (m.eq(name, "test") or m.eq(name, "check") or m.eq(name, "tests") or m.eq(name, "smoke")) return true;
    for ([_]Str{ "test-", "test_", "smoke-", "check-" }) |s| if (std.mem.startsWith(u8, name, s)) return true;
    for ([_]Str{ "-test", "-tests", "_test", "_tests", "Test", "Tests" }) |s| if (std.mem.endsWith(u8, name, s)) return true;
    return false;
}
pub fn looksLikeRun(name: Str) bool {
    return m.eq(name, "run") or std.mem.startsWith(u8, name, "run-") or std.mem.endsWith(u8, name, "Run");
}
const Cursor = @import("../zig_tokens.zig").Cursor;

const Programs = @import("zig_programs.zig");
const Token = @import("../zig_tokens.zig").Token;

fn zigPreview(a: A, bytes: Str) !Lists {
    var b: Builder = .{};
    try b.add(a, "install", "", false, false);
    try b.add(a, "uninstall", "", false, false);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const text = try scratch.dupeSentinel(u8, bytes, 0);
    var s = Cursor.init(text);
    var programs: Programs = .{};
    var previous: [4]Token = @splat(.{});
    var filter = false;
    while (true) {
        const tok = s.next();
        if (tok.tag == .eof) break;
        defer previous = .{ previous[1], previous[2], previous[3], tok };
        if (tok.tag != .period) continue;
        var args = s;
        const method = args.next();
        try programs.inspect(scratch, previous, method, args);
        if (method.is("step")) {
            const name = Programs.stepName(args) orelse continue;
            try b.add(a, name, "", looksLikeTest(name), looksLikeRun(name));
        } else if (method.is("option")) {
            if (args.eat("(") and args.eat("[") and args.eat("]") and args.eat("const") and args.eat("u8") and args.eat(",") and
                m.eq(args.next().string() orelse continue, "test-filter") and args.eat(",")) filter = true;
        }
    }
    var result = b.finish();
    result.zig_programs = try programs.finish(a, b.all.items);
    result.zig_test_filter = filter;
    return result;
}

pub fn preview(a: A, kind: m.Kind, bytes: Str) !Lists {
    if (kind == .zig) return zigPreview(a, bytes);
    var b: Builder = .{};
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        const marks: m.Strings = &.{ "tasks.register(", "tasks.create(", "tasks.register<", "task " };
        for (marks) |mark| {
            const at = std.mem.find(u8, trimmed, mark) orelse continue;
            var tail = std.mem.trimStart(u8, trimmed[at + mark.len ..], " \t");
            if (mark[mark.len - 1] == '<') {
                const end = std.mem.find(u8, tail, ">(") orelse continue;
                tail = std.mem.trimStart(u8, tail[end + 2 ..], " \t");
            }
            if (tail.len == 0) continue;
            const name = if (tail[0] == '"' or tail[0] == '\'')
                tail[1 .. std.mem.findScalarPos(u8, tail, 1, tail[0]) orelse continue]
            else if (m.eq(mark, "task ")) tail[0 .. std.mem.findAny(u8, tail, " \t({") orelse tail.len] else continue;
            if (std.mem.findScalar(u8, name, '$') != null) continue;
            try b.add(a, name, "", looksLikeTest(name), looksLikeRun(name));
            break;
        }
    }
    return b.finish();
}

pub fn zig(a: A, bytes: Str) !Lists {
    return probedZig(a, bytes, false);
}

pub fn probedZig(a: A, bytes: Str, run_install: bool) !Lists {
    var b: Builder = .{};
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "  ") or std.mem.startsWith(u8, line, "    ")) continue;
        const row = std.mem.trim(u8, line, " \t");
        const sep = std.mem.find(u8, row, "  ") orelse row.len;
        const name = std.mem.trimEnd(u8, row[0..sep], " \t");
        const target = if (std.mem.endsWith(u8, name, " (default)")) name[0 .. name.len - " (default)".len] else name;
        try b.add(a, target, std.mem.trimStart(u8, row[sep..], " \t"), looksLikeTest(target), looksLikeRun(target) or (run_install and m.eq(target, "install")));
    }
    if (b.all.items.len == 0) return error.NoZigSteps;
    return b.finish();
}

// Use a fixed, application-owned init script. No task is executed, and no
// project source, task name or user argument is interpolated into Groovy.
pub const init_script =
    \\gradle.projectsEvaluated { g ->
    \\  g.rootProject.allprojects.each { p ->
    \\    def tests = p.tasks.withType(org.gradle.api.tasks.testing.Test).names
    \\    def runs = p.tasks.withType(org.gradle.api.tasks.JavaExec).names
    \\    p.tasks.names.toList().sort().each { n ->
    \\      def kind = tests.contains(n) ? 'T' : (runs.contains(n) ? 'R' : '-')
    \\      println("ZIDE_TASK\t" + kind + "\t" + (p.path == ':' ? '' : p.path) + ':' + n)
    \\    }
    \\  }
    \\}
;
pub fn gradle(a: A, bytes: Str) !Lists {
    var b: Builder = .{};
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    const mark = "ZIDE_TASK\t";
    while (lines.next()) |row| {
        if (!std.mem.startsWith(u8, row, mark) or row.len < mark.len + 4 or row[mark.len + 2] != ':') continue;
        const name = row[mark.len + 2 ..];
        const base = name[(std.mem.findScalarLast(u8, name, ':') orelse continue) + 1 ..];
        const testing = row[mark.len] == 'T' or m.eq(base, "test") or std.mem.endsWith(u8, base, "Test");
        try b.add(a, name, if (testing) "Test" else "Gradle", testing, row[mark.len] == 'R' or looksLikeRun(base));
    }
    if (b.all.items.len == 0) return error.NoGradleTasks;
    return b.finish();
}

test "step probes keep subproject paths and dynamic steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const z = try zig(a, "  install (default)    install\n  test-llvm      check all\n  run     launch\n");
    try std.testing.expectEqual(3, z.targets.len);
    try std.testing.expectEqualStrings("test-llvm", z.tests[0].name);
    const g = try gradle(a, "noise\nZIDE_TASK\tT\t:core:verify\nZIDE_TASK\tR\t:cli:run\nZIDE_TASK\tT\t:ui:verify\n");
    try std.testing.expectEqual(3, g.targets.len);
    try std.testing.expectEqual(2, g.tests.len);
    try std.testing.expect(g.targets[1].runnable);
}

test "Zig preview recognizes a literal executable and multiline steps without evaluating expressions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try preview(arena.allocator(), .zig,
        \\// b.step("run-fake", "ignored");
        \\const exe = b.addExecutable(.{ .name = "hello", .root_module = module });
        \\const filter = b.option([]const u8, "test-filter", "Filter tests");
        \\_ = b.step(
        \\    "run", "Start");
        \\_ = b.step("test", "Run tests");
        \\_ = b.step("test-" ++ var_name, "Dynamic");
    );
    try std.testing.expectEqualStrings("hello", list.zig_programs[0].name);
    try std.testing.expect(list.zig_test_filter);
    try std.testing.expectEqual(4, list.targets.len);
    try std.testing.expectEqual(1, list.tests.len);
}
