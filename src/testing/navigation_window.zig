//! Exercise the actual checkout as a project. Only test state and caches
//! under .zig-cache are writable. Never copy the SDK into the workspace.
const std = @import("std");
const App = @import("../workbench/app.zig");
const events = @import("input.zig");
const api = @import("win").api;
const eql = std.mem.eql;
const Case = struct {
    source: ?[]const u8,
    anchor: []const u8,
    token: []const u8,
    file: []const u8,
    line: []const u8 = "",
    alternate_line: ?[]const u8 = null,
    suffix: ?[]const u8 = null,
    keyboard: bool = false,
    exact: bool = false,

    fn matches(self: Case, row: []const u8) bool {
        if (std.mem.find(u8, row, self.line) != null) return true;
        const alternate = self.alternate_line orelse return false;
        return std.mem.find(u8, row, alternate) != null;
    }
};
const index = "src/editor/file_index.zig";
const cases = [_]Case{
    // Neither destination should need to be open in the editor or language server.
    .{ .source = "src/main.zig", .anchor = "error.WindowFailed", .token = "WindowFailed", .file = "diagnostics.zig", .line = "error{WindowFailed}", .suffix = "ui/src/win/diagnostics.zig", .exact = true },
    .{ .source = "ui/src/win/window.zig", .anchor = "window_class: win.WNDCLASSEXW", .token = "WNDCLASSEXW", .file = "winuser.h", .line = "} WNDCLASSEXW,", .exact = true },
    .{ .source = index, .anchor = "std.hash_map.", .token = "hash_map", .file = "hash_map.zig" },
    .{ .source = null, .anchor = "return HashMap(K,", .token = "HashMap", .file = "hash_map.zig", .line = "pub fn HashMap(" },
    .{ .source = index, .anchor = "@import(\"std\")", .token = "std", .file = "std.zig" },
    .{ .source = null, .anchor = "@import(\"hash_map.zig\")", .token = "hash_map.zig", .file = "hash_map.zig" },
    .{ .source = index, .anchor = "std.hash_map.default_max_load_percentage", .token = "default_max_load_percentage", .file = "hash_map.zig", .line = "pub const default_max_load_percentage" },
    .{ .source = index, .anchor = "std.hash_map.", .token = "std", .file = "std.zig" },
    .{ .source = null, .anchor = "const hash_map =", .token = "hash_map", .file = "hash_map.zig" },
    .{ .source = "src/main.zig", .anchor = "Workbench.run(", .token = "run", .file = "app.zig", .line = "pub fn run(" },
    .{ .source = "src/main.zig", .anchor = "@import(\"win\")", .token = "win", .file = "root.zig", .suffix = "ui/src/win/root.zig" },
    .{ .source = "src/main.zig", .anchor = "Window.initWithIcon(", .token = "initWithIcon", .file = "window.zig", .line = "pub fn initWithIcon(" },
    .{ .source = "src/main.zig", .anchor = "Vulkan.Context.init(", .token = "init", .file = "context.zig", .line = "pub fn init(" },
    .{ .source = "src/lsp/session.zig", .anchor = "api.WaitForSingleObject(", .token = "WaitForSingleObject", .file = "synchapi.h", .line = "WaitForSingleObject (" },
    .{ .source = null, .anchor = "WaitForSingleObject (HANDLE hHandle, DWORD", .token = "DWORD", .file = "minwindef.h", .line = "DWORD;", .suffix = "any-windows-any/minwindef.h" },
    .{ .source = "ui/src/win/windows.h", .anchor = "#include <windows.h>", .token = "windows.h", .file = "windows.h", .suffix = "any-windows-any/windows.h" },
    .{ .source = null, .anchor = "#include <winuser.h>", .token = "winuser.h", .file = "winuser.h" },
    .{ .source = "ui/src/win/window.zig", .anchor = "win.CreateWindowExW(", .token = "CreateWindowExW", .file = "winuser.h", .line = "CreateWindowExW(" },
    .{ .source = null, .anchor = "CreateWindowExW(DWORD", .token = "DWORD", .file = "minwindef.h", .line = "DWORD;", .suffix = "any-windows-any/minwindef.h" },
    .{ .source = "ui/src/vulkan/vulkan.h", .anchor = "#include <vulkan/vulkan.h>", .token = "vulkan/vulkan.h", .file = "vulkan.h", .suffix = "include/vulkan/vulkan.h" },
    .{ .source = null, .anchor = "#include \"vulkan_core.h\"", .token = "vulkan_core.h", .file = "vulkan_core.h" },
    .{ .source = "ui/src/vulkan/context.zig", .anchor = "vk.vkCreateInstance,", .token = "vkCreateInstance", .file = "vulkan_core.h", .line = "vkCreateInstance(" },
    .{ .source = null, .anchor = "vkCreateInstance(\n    const VkInstanceCreateInfo*", .token = "VkInstanceCreateInfo", .file = "vulkan_core.h", .line = "struct VkInstanceCreateInfo", .alternate_line = "} VkInstanceCreateInfo;" },
    .{ .source = null, .anchor = "const VkInstanceCreateInfo*", .token = "VkInstanceCreateInfo", .file = "vulkan_core.h", .line = "struct VkInstanceCreateInfo", .alternate_line = "} VkInstanceCreateInfo;" },
    .{ .source = index, .anchor = "std.hash_map.", .token = "hash_map", .file = "hash_map.zig", .keyboard = true },
    .{ .source = null, .anchor = "return HashMap(K,", .token = "HashMap", .file = "hash_map.zig", .line = "pub fn HashMap(", .keyboard = true },
    .{ .source = "ui/src/win/window.zig", .anchor = "@sizeOf(win.WNDCLASSEXW)", .token = "WNDCLASSEXW", .file = "winuser.h", .line = "} WNDCLASSEXW,", .keyboard = true, .exact = true },
    .{ .source = "ui/src/win/dock_preview.zig", .anchor = "win.WNDCLASSEXW{", .token = "WNDCLASSEXW", .file = "winuser.h", .line = "} WNDCLASSEXW,", .exact = true },
    .{ .source = "src/main.zig", .anchor = "error.WindowFailed", .token = "WindowFailed", .file = "diagnostics.zig", .line = "error{WindowFailed}", .keyboard = true, .exact = true },
    .{ .source = "ui/src/win/failure.zig", .anchor = "error.WindowFailed", .token = "WindowFailed", .file = "diagnostics.zig", .line = "error{WindowFailed}", .exact = true },
    .{ .source = "ui/src/win/diagnostics.zig", .anchor = "return error.WindowFailed", .token = "WindowFailed", .file = "diagnostics.zig", .line = "error{WindowFailed}", .exact = true },
    .{ .source = "src/main.zig", .anchor = "error.VulkanFailed", .token = "VulkanFailed", .file = "support.zig", .line = "error{VulkanFailed}", .suffix = "ui/src/vulkan/support.zig", .exact = true },
};
var current: usize = 0;
var phase: enum { open, click, wait } = .open;
var original: u64 = 0;
var cursor: usize = 0;
var next: f32 = 0;
var started: f32 = 0;
var failed: usize = 0;
fn advance(app: *App, ok: bool) void {
    const doc = app.layer.ws.doc();
    std.debug.print("Navigation {d} {s} -> {s}:{d} {s} ({d:.0}ms) {s}\n", .{
        current,                                                       cases[current].token, doc.path, doc.location().row + 1, if (ok) "OK" else "FAIL", 1000 * (app.time() - started),
        if (ok) "" else app.overlay.notifications.latest() orelse "-",
    });
    if (!ok) {
        const row = doc.line(doc.location().row);
        std.debug.print("    at {s}\n", .{row[0..@min(row.len, 200)]});
        for (0..@min(doc.index.issues.items.len, 4)) |i| std.debug.print("    issue {s}\n", .{doc.index.issueMessage(i)});
    }
    current += 1;
    if (!ok) {
        failed += 1;
        while (current < cases.len and cases[current].source == null) current += 1;
        app.layer.language.cancel();
    }
    phase = .open;
    app.desk.invalidate();
}
pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    next = now + 0.02;
    const ws = &app.layer.ws;
    if (current == cases.len) {
        if (failed != 0) return error.NavigationFailed;
        if (ws.folders.paths.len != 1) return error.WorkspaceModified;
        return app.command(.quit);
    }
    const c = cases[current];
    const s = &app.desk.main;
    switch (phase) {
        .open => {
            app.sound.enabled = false;
            app.layer.view.reduced = true;
            if (c.source) |file| {
                const path = try std.Io.Dir.cwd().realPathFileAlloc(app.process.io, file, app.allocator);
                defer app.allocator.free(path);
                try app.openFile(path);
            }
            const doc = ws.doc();
            original = doc.uid;
            const anchor = std.mem.find(u8, doc.text(), c.anchor) orelse return error.MissingNavigationFixture;
            cursor = anchor + std.mem.find(u8, c.anchor, c.token).? + 1;
            doc.jump(cursor);
            phase = .click;
            started = now;
            app.desk.invalidate();
        },
        .click => {
            const doc = ws.doc();
            if (now - started > 4) return error.InvisibleNavigationFixture;
            if (!doc.wrapping.valid(doc) or doc.reveal) return;
            if (c.keyboard) {
                try events.key(s, api.VK_F12, .{});
            } else {
                const p = events.codePoint(app, cursor);
                const hit = app.layer.view.symbolAt(doc, p) orelse return;
                if (hit.offset != cursor) return;
                try events.mouseLeftWith(s, p, true, events.ctrl);
                try events.mouseLeftWith(s, p, false, events.ctrl);
            }
            phase = .wait;
            started = now;
        },
        .wait => {
            const doc = ws.doc();
            if (doc.uid == original and doc.caret.pos == cursor) {
                if (now - started < 8) return;
                return advance(app, false);
            }
            const row = doc.line(doc.location().row);
            const ok = eql(u8, doc.name(), c.file) and c.matches(row) and
                (!c.exact or std.mem.startsWith(u8, doc.text()[doc.caret.pos..], c.token)) and
                (if (c.suffix) |suffix| @import("../workspace/path.zig").hasSuffix(doc.path, suffix) else true);
            if (ok) {
                const dest = doc.uid;
                const pos = doc.caret.pos;
                try events.key(s, api.VK_LEFT, .{ .alt = true });
                if (ws.doc().uid != original or ws.doc().caret.pos != cursor) return error.BadNavigationOrigin;
                try events.key(s, api.VK_RIGHT, .{ .alt = true });
                if (ws.doc().uid != dest or ws.doc().caret.pos != pos) return error.BadNavigationDestination;
            }
            advance(app, ok);
        },
    }
}
