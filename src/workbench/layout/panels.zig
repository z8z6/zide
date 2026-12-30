const std = @import("std");
const Rect = @import("zide_ui").layout.Rect;
pub const Dock = @import("zide_ui").Dock(Item, max_documents + tools.len);
const Catalog = @import("panel_catalog.zig");
pub const max_documents = Catalog.max_documents;
pub const tools = Catalog.tools;
pub const Item = Catalog.Item;

pub const Preset = enum {
    studio,
    editing,
    terminal,
    // The saved "code" preset is the optional side-by-side editor layout.
    code,
    graph,
    pub fn label(p: Preset) []const u8 {
        return switch (p) {
            .studio => "工作台",
            .editing => "代码",
            .terminal => "终端",
            .code => "并排编辑",
            .graph => "代码可视化",
        };
    }
};
pub fn reset(self: *Dock, preset: Preset, n_docs: usize, active: usize) void {
    std.debug.assert(n_docs > 0 and n_docs <= max_documents);
    self.* = .{ .native_windows = true };
    const editor = self.group(&.{});
    const assets = self.group(&.{ .browser, .terminal, .output, .problems, .performance, .cache, .debugger, .git, .refactor });
    const graph = self.group(&.{ .graph, .details, .remote, .disassembly });
    const outline = self.group(&.{ .outline, .bookmarks, .search_panel });
    self.selected = editor;
    const other = if (preset == .code and n_docs > 1) (active + 1) % n_docs else n_docs;
    for (0..n_docs) |i| {
        if (i != other) self.nodes[editor].tabs().insert(.doc(i), null);
    }
    const editor_tools = [_]Item{ .settings, .code_colors, .language_paths, .targets };
    for (editor_tools) |it| self.nodes[editor].tabs().insert(it, null);
    self.nodes[editor].tabs().current = .doc(active);
    for (editor_tools) |it| self.hide(it);
    self.hide(.debugger);
    self.hide(.disassembly);
    self.hide(.git);
    self.hide(.search_panel);
    self.hide(.refactor);
    self.custom = false;
    switch (preset) {
        .studio, .editing, .terminal => {
            // Hidden groups retain their docking destinations and take up
            // no space. A user can reopen, resize or move any of them later.
            for (tools) |it| {
                const show = switch (it) {
                    .browser => preset == .studio,
                    .outline => preset != .terminal,
                    .terminal => preset == .terminal,
                    else => false,
                };
                if (!show) self.hide(it);
            }
            const left = self.branch(editor, assets, .vertical, 0.68);
            self.nodes[left].kind.split.anchor = .trailing;
            const right = self.branch(graph, outline, .vertical, 0.545);
            self.root = self.branch(left, right, .horizontal, 0.73);
            self.nodes[self.root].kind.split.anchor = .trailing;
            if (preset == .terminal) self.zoom = self.select(.terminal);
            self.custom = false;
        },
        .code => {
            const center = if (other < n_docs) self.branch(editor, self.group(&.{.doc(other)}), .horizontal, 0.5) else editor;
            const tools_right = self.branch(outline, graph, .vertical, 0.55);
            self.hide(.graph);
            self.hide(.details);
            self.hide(.remote);
            self.custom = false;
            self.nodes[assets].tabs().current = .output;
            self.root = self.branch(self.branch(center, tools_right, .horizontal, 0.81), assets, .vertical, 0.78);
        },
        .graph => {
            const right = self.branch(editor, outline, .vertical, 0.67);
            self.root = self.branch(self.branch(graph, assets, .vertical, 0.70), right, .horizontal, 0.60);
        },
    }
}

pub fn openDoc(self: *Dock, i: usize, previous: usize) void {
    const it = Item.doc(i);
    if (self.find(it) == null) {
        const target = self.find(.doc(previous)) orelse self.find(.doc(0)) orelse self.selected;
        self.nodes[target].tabs().insert(it, null);
    }
    _ = self.select(it);
}
fn removeDoc(self: *Dock, i: usize, old_len: usize) void {
    if (old_len > 1) {
        const from = self.find(.doc(i)).?;
        self.extract(.doc(i));
        // A detached group remembers its neighbouring tab by identity. If
        // that tab closes, follow the group through document renumbering.
        const replacement = if (self.nodes[from].kind == .tabs) self.nodes[from].tabs().current else null;
        for (&self.nodes) |*n| {
            if (n.kind != .tabs) continue;
            if (n.return_to == Item.doc(i)) n.return_to = replacement;
            if (n.return_to) |home| if (home.document()) |d| if (d > i) {
                n.return_to = .doc(d - 1);
            };
            const t = n.tabs();
            for (t.items[0..t.len]) |*it| {
                if (it.document()) |d| if (d > i) {
                    it.* = .doc(d - 1);
                };
            }
            if (t.current.document()) |d| if (d > i) {
                t.current = .doc(d - 1);
            };
        }
    }
}
pub fn closeDoc(self: *Dock, i: usize, old_len: usize, active_doc: usize) void {
    const group = self.find(.doc(i)).?;
    const was_current = self.nodes[group].tabs().current == Item.doc(i);
    const had_focus = self.selected == group and was_current;
    removeDoc(self, i, old_len);
    // Selecting a tab also raises its window and resets another group's zoom.
    // Keep the user's focus when a document closes in the background.
    if (had_focus or self.selected >= Dock.max_nodes or self.nodes[self.selected].kind != .tabs) {
        _ = self.select(.doc(active_doc));
    } else if (was_current) {
        const target = self.find(.doc(active_doc)).?;
        const tabs = self.nodes[target].tabs();
        if (tabs.current.document() != null) tabs.current = .doc(active_doc);
    }
}
pub fn fraction(it: Item, global: bool) f32 {
    return if (it.document() != null) 0.5 else if (global) 0.26 else 0.34;
}

test "moving document and tool tabs preserves identity and reclaims empty groups" {
    var d: Dock = .{};
    reset(&d, .studio, 3, 0);
    const b: Rect = .{ .width = 1280, .height = 755 };
    d.arrange(b, .{}, .doc(0));
    const main = d.find(.doc(0)).?;
    try std.testing.expectEqual(main, d.find(.doc(1)).?);
    try std.testing.expect(d.move(.doc(1), .{ .target = main, .side = .right }));
    d.arrange(b, .{}, .doc(1));
    try std.testing.expect(d.isActive(.doc(1)) and d.isActive(.doc(0)));
    const second = d.find(.doc(1)).?;
    try std.testing.expect(d.nodes[second].bounds.x > d.nodes[main].bounds.x);
    try std.testing.expect(d.move(.graph, .{ .target = second, .side = .center, .before = .doc(1) }));
    try std.testing.expectEqual(Item.graph, d.nodes[second].kind.tabs.items[0]);
    try std.testing.expect(d.move(.graph, .{ .target = main, .side = .top }));
    closeDoc(&d, 1, 3, 0);
    d.arrange(b, .{}, .doc(0));
    try std.testing.expect(d.nodes[second].kind == .empty);
    try std.testing.expect(d.isActive(.graph) and d.isActive(.doc(0)));
    try std.testing.expectEqual(main, d.find(.doc(1)).?);
    try std.testing.expect(d.nodes[d.find(.graph).?].bounds.y < d.nodes[main].bounds.y);
}

test "hidden groups collapse, restore, float, redock globally and zoom without cloning tabs" {
    var d: Dock = .{};
    reset(&d, .studio, 1, 0);
    d.native_windows = false;
    const b: Rect = .{ .x = 5, .y = 90, .width = 1250, .height = 739 };
    d.arrange(b, .{}, .doc(0));
    const old = d.body(.doc(0), 33);
    for ([_]Item{ .browser, .terminal, .output, .problems, .performance, .cache }) |it| d.hide(it);
    d.arrange(b, .{}, .doc(0));
    try std.testing.expect(d.body(.doc(0), 33).height > old.height);
    _ = d.select(.browser);
    try std.testing.expect(d.move(.browser, .{ .target = Dock.invalid, .side = .floating, .preview = .{ .x = -52, .y = 400, .width = 400, .height = 700 } }));
    d.arrange(b, .{}, .doc(0));
    try std.testing.expectEqual(1, d.n_floating);
    const id = d.find(.browser).?;
    try std.testing.expectEqual(id, d.at(.{ .x = 100, .y = 543 }, null).?);
    try std.testing.expect(d.move(.browser, .{ .target = d.root, .global = true, .side = .left }));
    d.arrange(b, .{}, .doc(0));
    try std.testing.expectEqual(0, d.n_floating);
    try std.testing.expect(d.body(.browser, 33).x < d.body(.doc(0), 33).x);
    d.toggleZoom(d.select(.graph));
    d.arrange(b, .{}, .doc(0));
    try std.testing.expect(!d.isActive(.doc(0)) and d.isActive(.graph));
    _ = d.select(.doc(0));
    d.arrange(.{ .width = 455, .height = 180 }, .{}, .doc(0));
    try std.testing.expect(d.isActive(.doc(0)) and !d.isActive(.graph));
    d.arrange(b, .{}, .doc(0));
    try std.testing.expect(d.isActive(.graph) and d.isActive(.browser));
}

test "a folded drawer retains siblings but does not resurrect individually closed tabs" {
    var d: Dock = .{};
    reset(&d, .studio, 1, 0);
    try std.testing.expect(!d.visible(.cache) and !d.visible(.remote) and !d.visible(.details) and !d.visible(.bookmarks));
    _ = d.select(.performance);
    _ = d.select(.problems);
    _ = d.select(.browser);
    d.hide(.problems);
    const id = d.find(.browser).?;
    const visible = d.visibleCount(id);
    d.collapse(id);
    d.arrange(.{ .width = 1150, .height = 770 }, .{}, .doc(0));
    try std.testing.expect(!d.isActive(.browser) and d.visibleCount(id) == 0);
    _ = d.select(.performance);
    d.arrange(.{ .width = 1150, .height = 770 }, .{}, .doc(0));
    try std.testing.expect(d.isActive(.performance) and !d.visible(.problems) and !d.visible(.cache) and d.visibleCount(id) == visible);
}
test "floating documents rejoin the surviving tabs after two unrelated document closes" {
    var d: Dock = .{};
    reset(&d, .code, 5, 0);
    const home = d.find(.doc(0)).?;
    try std.testing.expect(d.move(.doc(4), .{ .side = .floating, .target = Dock.invalid, .preview = .{ .width = 440, .height = 300 } }));
    const float = d.find(.doc(4)).?;
    closeDoc(&d, 0, 5, 0);
    closeDoc(&d, 0, 4, 0);
    try std.testing.expectEqual(Item.doc(0), d.nodes[float].return_to.?);
    try std.testing.expect(d.redock(float));
    try std.testing.expectEqual(home, d.find(.doc(2)).?);
}

test "closing a background document preserves a maximized terminal" {
    var dock: Dock = .{};
    reset(&dock, .studio, 3, 2);
    const terminal = dock.select(.terminal);
    dock.toggleZoom(terminal);
    closeDoc(&dock, 0, 3, 1);
    try std.testing.expectEqual(terminal, dock.selected);
    try std.testing.expectEqual(terminal, dock.zoom.?);
    try std.testing.expectEqual(Item.doc(1), dock.nodes[dock.find(.doc(1)).?].tabs().current);
}

test "closing a file behind a tool in the same group keeps the tool visible" {
    var dock: Dock = .{};
    reset(&dock, .studio, 2, 0);
    const group = dock.find(.doc(0)).?;
    try std.testing.expect(dock.move(.graph, .{ .target = group, .side = .center }));
    _ = dock.select(.graph);
    closeDoc(&dock, 0, 2, 0);
    try std.testing.expectEqual(Item.graph, dock.nodes[group].tabs().current);
}

test "factory views show only the requested panels while every dock destination remains reachable" {
    const t = std.testing;
    const bounds: Rect = .{ .width = 1240, .height = 725 };
    for ([_]Preset{ .studio, .editing, .terminal }) |preset| {
        var dock: Dock = .{};
        reset(&dock, preset, 3, 1);
        dock.arrange(bounds, .{}, .doc(1));
        try t.expect(!dock.custom);
        try t.expectEqual(preset != .terminal, dock.isActive(.doc(1)));
        for (tools) |item| {
            const wanted = switch (item) {
                .browser => preset == .studio,
                .outline => preset != .terminal,
                .terminal => preset == .terminal,
                else => false,
            };
            try t.expect(dock.find(item) != null);
            try t.expectEqual(wanted, dock.visible(item));
            try t.expectEqual(wanted, dock.isActive(item));
        }
        const editor = dock.nodes[dock.find(.doc(1)).?].bounds;
        const outline = dock.nodes[dock.find(.outline).?].bounds;
        if (preset == .terminal) {
            try t.expectEqualDeep(bounds, dock.nodes[dock.find(.terminal).?].bounds);
        } else {
            try t.expect(outline.x > editor.x and outline.height == bounds.height);
            try t.expectEqual(preset == .editing, editor.height == bounds.height);
            if (preset == .studio) try t.expect(dock.nodes[dock.find(.browser).?].bounds.y > editor.y);
        }
        _ = dock.select(.graph);
        dock.arrange(bounds, .{}, .doc(1));
        try t.expect(dock.isActive(.graph));
        dock.hide(.graph);
        try t.expect(!dock.visible(.graph));
    }
}
