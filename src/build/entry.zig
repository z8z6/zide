//! The title strip and code gutter choose from the same catalog as the
//! target browser. Names are borrowed until Manager.activate copies a pin.
const std = @import("std");
const m = @import("model.zig");
const Target = @import("target.zig");
const Str = m.Str;

fn preference(ctx: m.Context, pin: m.Pin) u8 {
    if (m.eq(pin.key, ctx.key)) return 8;
    var weight: u8 = if (ctx.configured) 4 else 0;
    if (ctx.config.len == 0 or std.ascii.eqlIgnoreCase(ctx.config, "Debug")) weight += 1;
    if (ctx.kind == .zig and ctx.config.len == 0) weight += 1;
    return weight;
}

/// Nested projects take precedence over a previously selected parent.
pub fn context(book: *const m.Catalog, file: Str, kind: m.Kind) ?usize {
    var best: ?usize = null;
    for (book.entries.items, 0..) |ctx, i| {
        if (ctx.kind != kind or ctx.problem.len > 0 or !m.inside(ctx.root, file)) continue;
        if (best) |index| {
            const old = book.entries.items[index];
            if (old.root.len > ctx.root.len) continue;
            if (old.root.len == ctx.root.len and preference(old, book.settings.active) >= preference(ctx, book.settings.active)) continue;
        }
        best = i;
    }
    return best;
}

fn onlyProgram(list: m.Targets) ?m.Target {
    var found: ?m.Target = null;
    for (list) |item| {
        if (!item.runnable or item.disabled or item.testing) continue;
        if (found != null) return null;
        found = item;
    }
    return found;
}

/// Suggest a program in memory only. Never choose between two independent
/// projects or start a tool during discovery.
pub fn initial(book: *const m.Catalog) ?m.Pin {
    if (book.invalid_settings or !book.settings.active.empty() or book.entries.items.len == 0) return null;
    const first = book.entries.items[0];
    if (first.kind != .zig and first.kind != .cmake) return null;
    for (book.entries.items[1..]) |ctx| {
        if (ctx.kind != first.kind or !m.samePath(ctx.root, first.root)) return null;
    }
    const ctx = book.entries.items[context(book, first.root, first.kind) orelse return null];
    const item = onlyProgram(ctx.targets) orelse return null;
    return Target.row(ctx, .build, item, false);
}

/// CMake file ownership beats name guesses. In particular, a main.cpp from
/// one subproject must never launch the active executable of another.
pub fn program(ctx: m.Context, file: Str, owners: ?m.Targets) ?m.Target {
    if (!m.inside(ctx.root, file)) return null;
    const rel = std.mem.trimStart(u8, file[ctx.root.len..], "/\\");
    if (ctx.kind == .zig) {
        var match: ?m.Target = null;
        var known = false;
        for (ctx.zig_programs) |app| {
            if (app.source.len == 0) continue;
            known = true;
            const path = if (std.mem.startsWith(u8, app.source, "./")) app.source[2..] else app.source;
            if (!m.samePath(rel, path) and !m.samePath(file, path)) continue;
            for (ctx.targets) |item| {
                if (!m.eq(item.name, app.step) or !item.runnable or item.disabled or item.testing) continue;
                if (match != null) return null;
                match = item;
            }
        }
        if (known) return match;
        // Older scripts can hide their root module in a helper. Only accept
        // the conventional root and one run step in that case.
        if (m.samePath(rel, "src/main.zig") or m.samePath(rel, "main.zig")) return onlyProgram(ctx.targets);
        return null;
    }
    if (owners) |list| return onlyProgram(list);
    var found: ?m.Target = null;
    for (ctx.targets) |t| {
        if (!t.runnable or t.disabled) continue;
        for (t.sources) |src| {
            const name = if (std.mem.startsWith(u8, src, "./")) src[2..] else src;
            if (!m.samePath(name, rel) and !m.samePath(name, file)) continue;
            if (found != null) return null;
            found = t;
            break;
        }
    }
    return found;
}

pub fn testStep(ctx: m.Context) ?m.Target {
    if (ctx.tests.len == 1) return ctx.tests[0];
    for (ctx.tests) |t| if (m.eq(t.name, "test")) return t;
    return null;
}

test "entry selection respects nested roots, selected configurations and ambiguous CMake sources" {
    const t = std.testing;
    const app = m.Target{ .name = "viewer", .runnable = true, .sources = &.{"src/main.cpp"} };
    const tool = m.Target{ .name = "tool", .runnable = true, .sources = &.{"tools/main.cpp"} };
    var entries = [_]m.Context{
        .{ .root = "E:/p", .title = "root", .kind = .cmake, .key = "parent", .configured = true, .targets = &.{app} },
        .{ .root = "E:/p/lib", .title = "sub", .kind = .cmake, .key = "release", .config = "Release", .targets = &.{ app, tool } },
        .{ .root = "E:/p/lib", .title = "sub", .kind = .cmake, .key = "debug", .config = "Debug", .targets = &.{ app, tool } },
    };
    var book = m.Catalog{ .roots = &.{"E:/p"}, .base = "E:/p", .file = "", .entries = .fromOwnedSlice(&entries) };
    try t.expect(initial(&book) == null);
    const file = "e:\\p\\lib\\tools\\main.cpp";
    try t.expectEqual(2, context(&book, file, .cmake).?);
    book.settings.active.key = "release";
    try t.expectEqual(1, context(&book, file, .cmake).?);
    try t.expectEqualStrings("tool", program(entries[1], file, null).?.name);
    try t.expect(program(entries[1], file, &.{ app, tool }) == null);
    try t.expect(program(entries[1], "E:/p/src/main.cpp", null) == null);
    try t.expect(context(&book, "E:/p-other/main.cpp", .cmake) == null);
}

test "Zig main resolves through the executable and named run step, never an unrelated program" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const list = try @import("steps.zig").preview(arena.allocator(), .zig,
        \\const mod = b.createModule(.{.root_source_file = b.path("src/main.zig")});
        \\const viewer = b.addExecutable(.{.name="viewer", .root_module=mod});
        \\const tool = b.addExecutable(.{.name="pack", .root_module=b.createModule(.{.root_source_file=b.path("tools/main.zig")})});
        \\const run_viewer=b.addRunArtifact(viewer);
        \\const run_tool=b.addRunArtifact(tool);
        \\b.step("run", "viewer").dependOn(&run_viewer.step);
        \\const pack=b.step("run-pack","tool");
        \\pack.dependOn(&run_tool.step);
    );
    var ctx = m.Context{ .kind = .zig, .title = "test", .root = "E:/p", .targets = list.targets, .zig_programs = list.zig_programs };
    try t.expectEqualStrings("viewer", ctx.label("run"));
    try t.expectEqualStrings("pack", ctx.label("run-pack"));
    try t.expectEqualStrings("run", program(ctx, "E:/p/src/main.zig", null).?.name);
    try t.expectEqualStrings("run-pack", program(ctx, "E:\\p\\tools\\main.zig", null).?.name);
    try t.expect(program(ctx, "E:/p/other/main.zig", null) == null);
    ctx.zig_programs = &.{};
    try t.expect(program(ctx, "E:/p/src/main.zig", null) == null);
}
