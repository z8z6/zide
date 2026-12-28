//! Results belong to the current test execution, never to a workspace
//! snapshot. Unknown or unreported cases stay neutral rather than passing
//! just because the process exited successfully.
const std = @import("std");
const m = @import("model.zig");
const Report = @This();
const Str = m.Str;
const A = m.Allocator;
pub const State = enum { idle, running, passed, failed, skipped };

context: ?u64 = null,
kind: m.Kind = .custom,
selected: ?u64 = null,
outcomes: std.AutoHashMapUnmanaged(u64, State) = .empty,
names: std.AutoHashMapUnmanaged(u64, usize) = .empty,
numbers: std.AutoHashMapUnmanaged(usize, usize) = .empty,
passed: usize = 0,
failed: usize = 0,
skipped: usize = 0,

fn id(t: m.Target) u64 {
    return if (t.number > 0) t.number else std.hash.Wyhash.hash(0, t.name);
}
pub fn reset(self: *Report, a: A) void {
    self.outcomes.deinit(a);
    self.names.deinit(a);
    self.numbers.deinit(a);
    self.* = .{};
}
pub fn begin(self: *Report, a: A, ctx: m.Context, selected: ?m.Target) !void {
    self.reset(a);
    self.context = std.hash.Wyhash.hash(0, ctx.key);
    self.kind = ctx.kind;
    // Gradle and Zig also print build prerequisites and dependencies.
    // Only tasks advertised in this test list belong to its result.
    if (ctx.kind == .gradle or ctx.kind == .zig) {
        for (ctx.tests) |t| try self.record(a, id(t), .idle);
    }
    // CTest presets may return a subset in JSON but use the full project's
    // numbering in console output. Correlate the Start event by exact name.
    if (ctx.kind == .cmake and ctx.test_preset.len > 0) {
        for (ctx.tests) |t| {
            const entry = try self.names.getOrPut(a, std.hash.Wyhash.hash(0, t.name));
            entry.value_ptr.* = if (entry.found_existing) 0 else t.number;
        }
    }
    if (selected) |t| {
        self.selected = id(t);
        try self.record(a, id(t), .running);
    } else if (ctx.kind == .custom and ctx.tests.len == 1) {
        self.selected = id(ctx.tests[0]);
        try self.record(a, self.selected.?, .running);
    }
}
pub fn matches(self: *const Report, ctx: m.Context) bool {
    return self.context == std.hash.Wyhash.hash(0, ctx.key);
}
pub fn state(self: *const Report, ctx: m.Context, t: m.Target) State {
    if (!self.matches(ctx)) return .idle;
    return self.outcomes.get(id(t)) orelse .idle;
}
fn record(self: *Report, a: A, key: u64, value: State) !void {
    const slot = try self.outcomes.getOrPut(a, key);
    if (slot.found_existing) switch (slot.value_ptr.*) {
        .passed => self.passed -= 1,
        .failed => self.failed -= 1,
        .skipped => self.skipped -= 1,
        else => {},
    };
    slot.value_ptr.* = value;
    switch (value) {
        .passed => self.passed += 1,
        .failed => self.failed += 1,
        .skipped => self.skipped += 1,
        else => {},
    }
}
fn ctest(self: *Report, a: A, line: Str) !void {
    const start = std.mem.startsWith(u8, line, "Start ");
    const prefix = if (start) 6 else (std.mem.find(u8, line, " Test #") orelse return) + 7;
    const part = std.mem.trimStart(u8, line[prefix..], " ");
    const colon = std.mem.findScalar(u8, part, ':') orelse return;
    const n = std.fmt.parseInt(usize, part[0..colon], 10) catch return;
    const detail = part[colon + 1 ..];
    if (start) {
        if (self.names.count() > 0) {
            const key = std.hash.Wyhash.hash(0, std.mem.trim(u8, detail, " \t"));
            if (self.names.get(key)) |index| if (index != 0) try self.numbers.put(a, n, index);
        }
        return self.record(a, self.numbers.get(n) orelse n, .running);
    }
    const value: State = if (std.mem.find(u8, detail, "(Disabled)") != null or std.mem.find(u8, detail, "***Skipped") != null)
        .skipped
    else if (std.mem.find(u8, detail, "***") != null)
        .failed
    else if (std.mem.find(u8, detail, " Passed ") != null)
        .passed
    else
        return;
    try self.record(a, self.numbers.get(n) orelse n, value);
}
pub fn lineAdded(self: *Report, a: A, bytes: Str) !void {
    if (self.context == null) return;
    const line = std.mem.trim(u8, bytes, " \t\r");
    switch (self.kind) {
        .cmake => try self.ctest(a, line),
        .gradle => {
            if (!std.mem.startsWith(u8, line, "> Task :")) return;
            const task = line[7..];
            const sep = std.mem.findScalar(u8, task, ' ') orelse task.len;
            const result = task[sep..];
            const status: State = if (m.eq(result, " FAILED")) .failed else if (m.eq(result, " NO-SOURCE") or m.eq(result, " SKIPPED")) .skipped else if (result.len == 0) .running else .passed;
            const key = std.hash.Wyhash.hash(0, task[0..sep]);
            if (self.outcomes.contains(key)) try self.record(a, key, status);
        },
        .zig => {
            var words = std.mem.tokenizeAny(u8, line, " \t");
            const task = words.next() orelse return;
            const status = words.next() orelse return;
            const value: State = if (m.eq(status, "success") or m.eq(status, "cached")) .passed else if (m.eq(status, "failure") or m.eq(status, "transitive")) .failed else return;
            const key = std.hash.Wyhash.hash(0, task);
            if (self.outcomes.contains(key)) try self.record(a, key, value);
        },
        .custom => {},
    }
}
pub fn finish(self: *Report, a: A, success: bool, cancelled: bool) !void {
    if (self.context == null) return;
    var it = self.outcomes.valueIterator();
    while (it.next()) |entry| {
        if (entry.* != .running) continue;
        if (cancelled or (self.kind == .gradle and !success)) {
            entry.* = .idle;
        } else if (success) {
            entry.* = .passed;
            self.passed += 1;
        } else {
            entry.* = .failed;
            self.failed += 1;
        }
    }
    if (!success and !cancelled and self.selected != null) try self.record(a, self.selected.?, .failed);
}

test "CTest status tracks individual numbers, ignores unrelated output and resets between runs" {
    const t = std.testing;
    const a = t.allocator;
    const ctx: m.Context = .{ .key = "p", .title = "Sample", .kind = .cmake, .root = "." };
    const first: m.Target = .{ .name = "a", .number = 1 };
    var report: Report = .{};
    defer report.reset(a);
    try report.begin(a, ctx, null);
    try report.lineAdded(a, "  Start 1: a");
    try t.expectEqual(.running, report.state(ctx, first));
    try report.lineAdded(a, " 1/3 Test #  1: a   .....   Passed    0.01 sec");
    try report.lineAdded(a, " 2/3 Test #2: b   .....***Failed 0.04 sec");
    try report.lineAdded(a, " 3/3 Test #3: c   .....***Not Run (Disabled) 0.00 sec");
    try report.finish(a, false, false);
    try t.expect(report.passed == 1 and report.failed == 1 and report.skipped == 1);
    try t.expectEqual(.passed, report.state(ctx, first));
    try report.begin(a, ctx, first);
    try t.expectEqual(0, report.failed);
    try report.finish(a, false, true);
    try t.expectEqual(.idle, report.state(ctx, first));
}

test "CTest filter retains project numbering in the console but not the JSON list" {
    const t = std.testing;
    const a = t.allocator;
    const ctx: m.Context = .{ .kind = .cmake, .key = "filtered", .title = "A", .root = ".", .test_preset = "subset", .tests = &.{.{ .number = 1, .name = "preset.second" }} };
    var report: Report = .{};
    defer report.reset(a);
    try report.begin(a, ctx, ctx.tests[0]);
    try report.lineAdded(a, "    Start 2: preset.second");
    try report.lineAdded(a, "1/1 Test #2: preset.second ...........   Passed    0.02 sec");
    try report.finish(a, true, false);
    try t.expectEqual(.passed, report.state(ctx, ctx.tests[0]));
    try t.expectEqual(1, report.passed);
}

test "running all Gradle and Zig tasks counts only listed tests" {
    const t = std.testing;
    const a = t.allocator;
    var report: Report = .{};
    defer report.reset(a);
    const gradle: m.Context = .{
        .key = "g",
        .title = "App",
        .kind = .gradle,
        .root = ".",
        .tests = &.{ .{ .name = ":test" }, .{ .name = ":sub:test" }, .{ .name = ":api:integrationTest" } },
    };
    try report.begin(a, gradle, null);
    try report.lineAdded(a, "> Task :sub:compileJava UP-TO-DATE");
    try report.lineAdded(a, "> Task :test NO-SOURCE");
    try report.lineAdded(a, "> Task :sub:test");
    try report.lineAdded(a, "> Task :api:integrationTest UP-TO-DATE");
    try report.finish(a, true, false);
    try t.expect(report.passed == 2 and report.skipped == 1);
    try t.expectEqual(.passed, report.state(gradle, gradle.tests[1]));
    const zig: m.Context = .{
        .key = "z",
        .title = "App",
        .kind = .zig,
        .root = ".",
        .tests = &.{ .{ .name = "test" }, .{ .name = "test-lib" }, .{ .name = "test-api" } },
    };
    try report.begin(a, zig, null);
    try report.lineAdded(a, "build success");
    try report.lineAdded(a, "test success");
    try report.lineAdded(a, "test-lib cached");
    try report.lineAdded(a, "test-api transitive failure");
    try report.finish(a, false, false);
    try t.expect(report.passed == 2 and report.failed == 1 and report.skipped == 0);
    try t.expectEqual(.idle, report.state(gradle, gradle.tests[1]));
    try t.expectEqual(.failed, report.state(zig, zig.tests[2]));
}
