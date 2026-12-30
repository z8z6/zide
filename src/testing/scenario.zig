//! Shared by build.zig and the native test runner. Fixture creators and
//! launch steps must agree on the entry file and the isolated data root.
const std = @import("std");
const Str = []const u8;
pub const Id = enum {
    main,
    lsp,
    navigation,
    entries,
    debugger,
    git,
    visualization,
    markdown,
    assets,
    preferences,
    editor,
    reflection,
    chrome,
    memory,
    idle,
    frames,
    format,
    build,
    project,
    cache,
    dialogs,
    mica,
    dock,
    terminal,
    remote,
    llvm,
};

pub const Spec = struct {
    flag: ?Str = null,
    base: Str,
    state: Str,
    entry: ?Str = null,
    style: Str = "layouts/main.zss",

    fn fixture(comptime flag: Str, comptime dir: Str, comptime data: Str, comptime entry: ?Str) Spec {
        const base = ".zig-cache/" ++ dir;
        return .{
            .flag = flag,
            .base = base,
            .state = base ++ data,
            .entry = if (entry) |suffix| base ++ suffix else null,
        };
    }
};

pub const llvm_graph_state = spec(.llvm).base ++ "/graph-state";
pub const llvm_graph_mode = "graphs";

pub fn spec(id: Id) Spec {
    return switch (id) {
        .main => .{ .base = ".zig-cache", .state = ".zig-cache/smoke-state" },
        .navigation => .{ .flag = "ZIDE_NAVIGATION_TEST", .base = ".zig-cache/nav-window", .state = ".zig-cache/nav-window/state", .entry = "." },
        .lsp => .fixture("ZIDE_LSP_TEST", "lsp-window", "/state", "/project/audio.cpp"),
        .debugger => .fixture("ZIDE_DEBUG_TEST", "debug-window", "/state", null),
        .git => .fixture("ZIDE_GIT_TEST", "git-window", "/state", ""),
        .visualization => .fixture("ZIDE_VISUAL_TEST", "visual-window", "/state", "/project/normalize.ll"),
        .assets => .fixture("ZIDE_ASSETS_TEST", "asset-window", "/state", "/project/sample.cpp"),
        .markdown => .fixture("ZIDE_MARKDOWN_TEST", "markdown-window", "/state", "/project/filters.md"),
        .preferences => .fixture("ZIDE_PREFERENCES_TEST", "preferences-window", "/state", "/project/lighting.cpp"),
        .frames => .fixture("ZIDE_FRAME_BENCH", "frame-bench", "/state", "/project/small.zig"),
        .reflection => .fixture("ZIDE_REFLECTION_TEST", "reflection-window", "/state", "/project/i18n.zig"),
        .chrome => .fixture("ZIDE_CHROME_TEST", "chrome-window", "/state", "/project/catalog.zig"),
        .memory => .fixture("ZIDE_MEMORY_TEST", "memory-window", "/state", "/project/sample.zig"),
        .idle => .fixture("ZIDE_IDLE_TEST", "idle-window", "/state", "/project/sample.zig"),
        .editor => blk: {
            const editor = comptime Spec.fixture("ZIDE_EDITOR_TEST", "editor-window", "/state", "/project/spectrum.zig");
            var conf = editor;
            conf.style = editor.base ++ "/main.zss";
            break :blk conf;
        },
        .format => .fixture("ZIDE_FORMAT_TEST", "format-window", "/state", "/project/demo.zig"),
        .entries => .fixture("ZIDE_ENTRY_TEST", "entry-window", "/state", "/start"),
        .build => .fixture("ZIDE_BUILD_TEST", "build-window", "/data", "/studio/demo.txt"),
        .project => .fixture("ZIDE_PROJECT_TEST", "project-window", "/data", "/parent/original"),
        .cache => .fixture("ZIDE_CACHE_TEST", "cache-window", "/data", "/test.zide-workspace"),
        .dialogs => .fixture("ZIDE_DIALOG_TEST", "dialog-window", "/data", "/project"),
        .mica => .fixture("ZIDE_MICA_TEST", "mica-test-state", "", null),
        .dock => .fixture("ZIDE_DOCK_TEST", "dock-test-state", "", "/project/shortcuts.txt"),
        .terminal => .fixture("ZIDE_TERMINAL_TEST", "terminal-test-state", "", null),
        .remote => .fixture("ZIDE_REMOTE_TEST", "remote-check", "/window", null),
        .llvm => .fixture("ZIDE_LLVM_TEST", "llvm-bench", "/test-state", null),
    };
}

pub fn select(env: *const std.process.Environ.Map) !Id {
    var chosen: Id = .main;
    for (std.meta.tags(Id)) |id| {
        const flag = spec(id).flag orelse continue;
        if (env.get(flag) == null) continue;
        if (chosen != .main) return error.AmbiguousTestScenario;
        chosen = id;
    }
    return chosen;
}

test "each test mode has one trigger and its own state directory" {
    const t = std.testing;
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try t.expectEqual(.main, try select(&env));
    const ids = std.meta.tags(Id);
    for (ids, 0..) |id, i| {
        const item = spec(id);
        try t.expect(std.mem.startsWith(u8, item.state, ".zig-cache/"));
        for (ids[0..i]) |previous| try t.expect(!std.mem.eql(u8, item.state, spec(previous).state));
        const flag = item.flag orelse continue;
        try env.put(flag, "1");
        try t.expectEqual(id, try select(&env));
        try t.expect(env.swapRemove(flag));
    }
    try env.put(spec(.lsp).flag.?, "1");
    try env.put(spec(.editor).flag.?, "1");
    try t.expectError(error.AmbiguousTestScenario, select(&env));
}
