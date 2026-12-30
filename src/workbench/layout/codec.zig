//! Layout file format and validation. The postorder stream represents a
//! dock tree without serializing live node IDs. Documents use open-tab order.
const std = @import("std");
const Panels = @import("panels.zig");
const Dock = Panels.Dock;
const Views = @import("views.zig");
const Browser = @import("zide_ui").FileBrowser;
const Id = Dock.Id;
const Item = Dock.Item;
const layout = @import("zide_ui").layout;
const Allocator = std.mem.Allocator;
const current_version: u16 = 16;

const Node = struct {
    split: ?layout.Axis = null,
    ratio: f32 = 0.5,
    trailing: bool = false,
    tabs: []const u16 = &.{},
    tab_position: Dock.TabPosition = .top,
    current: u16 = 0,
    floating: ?layout.Rect = null,
    pinned: bool = false,
    home: ?u16 = null,
    collapsed: bool = false,
};
// A slice accepts older views with fewer tools. New entries keep their
// default placement when the saved status bar predates them.
const Place = @import("status_layout.zig").Place;
const SavedStatus = struct { bottom: bool = true, left: bool = false, right: bool = true, items: []const Place = &.{} };
pub const State = struct {
    version: u16 = 2,
    preset: Panels.Preset,
    docs: usize,
    nodes: []const Node,
    hidden: []const u16,
    custom: bool,
    grid: bool = true,
    thumbnail_percent: u8 = 100,
    tree_width: f32 = 171,
    name: []const u8 = "",
    generated: ?bool = null,
    active_doc: usize = 0,
    selected_tab: ?u16 = null,
    zoom_tab: ?u16 = null,
    status: SavedStatus = .{},
    term_focus: bool = false,
    visited: bool = true,
    split_ratio: f32 = 0.5,
    rail_width: f32 = 175,
};
pub const Book = struct {
    version: u16 = current_version,
    current: usize,
    serial: usize,
    views: []const State,
};

pub const SavedLayout = union(enum) { legacy: State, book: Book };

/// The arena and input remain live until the decoded views own all data.
pub fn parse(arena: Allocator, bytes: []const u8) !SavedLayout {
    const Header = struct { version: u16 = 2 };
    const header = try parseValue(Header, arena, bytes);
    return switch (header.version) {
        1, 2 => .{ .legacy = try parseValue(State, arena, bytes) },
        3...current_version => .{ .book = try parseValue(Book, arena, bytes) },
        else => error.InvalidLayout,
    };
}

fn parseValue(comptime T: type, arena: Allocator, bytes: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidLayout,
    };
}

fn numbers(a: Allocator, items: []const Item) ![]const u16 {
    const out = try a.alloc(u16, items.len);
    for (out, items) |*id, it| id.* = @backingInt(it);
    return out;
}
fn emit(a: Allocator, m: *const Dock, id: Id, nodes: *std.ArrayList(Node)) Allocator.Error!void {
    const n = &m.nodes[id];
    switch (n.kind) {
        .empty => unreachable,
        .tabs => |*t| try nodes.append(a, .{
            .tabs = try numbers(a, t.slice()),
            .tab_position = t.position,
            .current = @backingInt(t.current),
            .floating = n.floating,
            .pinned = n.floating != null and n.pinned,
            .collapsed = n.collapsed,
            .home = if (n.return_to) |it| @backingInt(it) else null,
        }),
        .split => |s| {
            try emit(a, m, s.a, nodes);
            try emit(a, m, s.b, nodes);
            try nodes.append(a, .{ .split = s.axis, .ratio = s.ratio, .trailing = s.anchor == .trailing });
        },
    }
}
fn snapshot(a: Allocator, m: *const Dock, preset: Panels.Preset, n: usize) !State {
    var nodes: std.ArrayList(Node) = .empty;
    try emit(a, m, m.root, &nodes);
    for (m.floating[0..m.n_floating]) |id| try emit(a, m, id, &nodes);
    return .{ .version = current_version, .nodes = nodes.items, .hidden = try numbers(a, m.hidden[0..m.hidden_count]), .preset = preset, .docs = n, .custom = m.custom };
}
fn topTab(m: *const Dock, id: Id) ?u16 {
    if (id >= Dock.max_nodes or m.nodes[id].kind != .tabs or m.nodes[id].collapsed) return null;
    const it = m.nodes[id].kind.tabs.current;
    return if (m.visible(it)) @backingInt(it) else null;
}
fn savePage(a: Allocator, page: *const Views.Page, docs: usize) !State {
    var state = try snapshot(a, &page.dock, page.preset, docs);
    state.tree_width = page.browser.tree_width;
    state.grid = page.browser.grid;
    state.thumbnail_percent = page.browser.thumbnail_percent;
    state.name = page.name();
    state.generated = page.generated;
    state.active_doc = page.active;
    state.selected_tab = topTab(&page.dock, page.dock.selected);
    if (page.dock.zoom) |id| state.zoom_tab = topTab(&page.dock, id);
    state.status = .{ .bottom = page.status.bottom, .left = page.status.left, .right = page.status.right, .items = try a.dupe(Place, &page.status.items) };
    state.term_focus = page.terminal.focused;
    state.visited = page.visited;
    state.rail_width = page.terminal.rail_width;
    state.split_ratio = page.terminal.split_ratio;
    return state;
}

pub fn encodeBook(a: Allocator, views: *const Views, docs: usize) !Book {
    const states = try a.alloc(State, views.len);
    for (states, views.pages[0..views.len]) |*state, page| state.* = try savePage(a, page, docs);
    return .{ .views = states, .current = views.current, .serial = views.serial };
}

fn target(m: *const Dock, k: u16, state: State, docs: usize, active: usize) !Item {
    const count = try toolCount(state.version);
    if (k >= count + state.docs) return error.InvalidLayout;
    const it: Item = if (k >= count + docs) .doc(active) else savedItem(k, count, state.version);
    const id = m.find(it) orelse return error.InvalidLayout;
    if (!m.visible(it) or m.nodes[id].collapsed) return error.InvalidLayout;
    return it;
}
pub fn decodeBook(a: Allocator, data: Book, docs: usize) !Views {
    if (docs == 0 or docs > Panels.max_documents) return error.InvalidLayout;
    if ((data.version < 3 or data.version > current_version) or data.serial > std.math.maxInt(u32)) return error.InvalidLayout;
    if (data.views.len > Views.capacity or data.current >= data.views.len) return error.InvalidLayout;
    // Build every dock before replacing anything. A damaged second view
    // must leave an already open first view and its native panels intact.
    var fresh: Views = .{ .current = data.current, .serial = @max(data.serial, data.views.len) };
    errdefer fresh.deinit(a);
    for (data.views) |state| {
        const expected: u16 = if (data.version == 3) 2 else data.version;
        if (state.version != expected or state.active_doc >= state.docs) return error.InvalidLayout;
        if (!(state.split_ratio > 0 and state.split_ratio < 1)) return error.InvalidLayout;
        if (!(state.rail_width > 0 and state.rail_width <= 12000)) return error.InvalidLayout;
        const index = fresh.len;
        const page = try fresh.append(a, state.name);
        // Older layouts stored only the name. Recognize the factory views
        // only at their original positions. A later rename is always literal.
        page.generated = state.generated orelse
            (index < Views.defaults.len and std.mem.eql(u8, state.name, Views.defaults[index].label()));
        page.active = @min(state.active_doc, docs - 1);
        // The last edited document and the focused group are independent.
        // Selecting the document here would replace a tool in its tab strip.
        page.dock = try restoreTree(state, docs);
        page.dock.selected = page.dock.find(.doc(page.active)).?;
        if (state.selected_tab) |k| _ = page.dock.select(try target(&page.dock, k, state, docs, page.active));
        if (state.zoom_tab) |k| page.dock.zoom = page.dock.find(try target(&page.dock, k, state, docs, page.active));
        page.status = .{ .bottom = state.status.bottom, .left = state.status.left, .right = state.status.right };
        if (state.status.items.len > try toolCount(state.version)) return error.InvalidLayout;
        const shared = @min(if (state.version < 16) @as(usize, 19) else page.status.items.len, state.status.items.len);
        @memcpy(page.status.items[0..shared], state.status.items[0..shared]);
        if (state.status.items.len > shared) {
            // Prefer an explicit side over the previous version's default.
            const slot = &page.status.items[@backingInt(Item.targets)];
            const old_default: Place = if (state.version < 14) .bottom else .right;
            for (state.status.items[shared..]) |place| {
                if (slot.* == .none or (slot.* == old_default and place != .none)) slot.* = place;
            }
        }
        // Earlier releases put Debug in the footer by default. Keep explicit
        // side placements and all placements saved after this migration.
        if (state.version < 10 and page.status.position(.debugger) == .bottom) page.status.place(.debugger, .none);
        // Move the former defaults once. Changing a shortcut's edge on load
        // must not reopen a deliberately hidden bar.
        if (state.version < 14) {
            const place = &page.status.items[@backingInt(Item.targets)];
            if (place.* == .bottom or (state.version == 12 and place.* == .none)) place.* = .right;
            if (page.status.position(.output) == .none) page.status.items[@backingInt(Item.output)] = .bottom;
        }
        page.preset = state.preset;
        page.browser.grid = state.grid;
        page.browser.thumbnail_percent = state.thumbnail_percent;
        page.browser.tree_width = state.tree_width;
        page.browser.reveal = true;
        page.visited = state.visited;
        page.terminal.focused = state.term_focus and topTab(&page.dock, page.dock.selected) == @backingInt(Item.terminal);
        page.terminal.split_ratio = state.split_ratio;
        page.terminal.rail_width = state.rail_width;
    }
    return fresh;
}

fn savedItem(k: u16, tool_count: usize, version: u16) Item {
    if (k >= tool_count) return .doc(k - tool_count);
    return if (k >= @backingInt(Item.targets) and version >= 12 and version <= 14) .targets else @fromBackingInt(k);
}

// Versions 12–14 had two or three task tabs. Keep the focused one, then
// prefer a visible front tab. Discarded groups collapse during postorder
// decoding so they cannot leave empty splits or orphan native windows.
fn taskSlot(state: State, tool_count: usize) u16 {
    const first = @backingInt(Item.targets);
    var best: u16 = first;
    var score: u8 = 0;
    if (state.version < 12 or state.version > 14) return best;
    for (state.nodes) |node| {
        for (node.tabs) |k| {
            if (k < first or k >= tool_count or std.mem.findScalar(u16, state.hidden, k) != null) continue;
            const rank: u8 = if (k == state.selected_tab) 5 else if (k == state.zoom_tab) 4 else if (node.collapsed) 1 else if (node.current == k) 3 else 2;
            if (rank > score) {
                score = rank;
                best = k;
            }
        }
    }
    return best;
}
/// Single-view layouts did not record the focused group.
pub fn decodeLegacy(state: State, n: usize, active: usize) !Dock {
    if (active >= n) return error.InvalidLayout;
    var dock = try restoreTree(state, n);
    _ = dock.select(.doc(active));
    return dock;
}

comptime {
    const count = toolCount(current_version) catch @compileError("missing panel count for the current layout format");
    if (count != Panels.tools.len) @compileError("bump the layout version before changing the panel count");
}

// Stored document numbers follow the tools that existed in that version.
fn toolCount(version: u16) !usize {
    return switch (version) {
        1 => 8,
        2 => 9,
        4 => 10,
        5 => 11,
        6 => 12,
        7 => 14,
        8 => 16,
        9, 10 => 17,
        11 => 18,
        12 => 20,
        13, 14 => 21,
        15 => 19,
        16 => 20,
        else => error.InvalidLayout,
    };
}
fn restoreTree(state: State, n: usize) !Dock {
    if (n == 0 or n > Panels.max_documents) return error.InvalidLayout;
    if (state.docs == 0 or state.docs > Panels.max_documents) return error.InvalidLayout;
    if (state.nodes.len > Dock.max_nodes or !(state.tree_width >= 50 and state.tree_width <= 12000)) return error.InvalidLayout;
    if (state.thumbnail_percent < Browser.min_thumbnail_percent or state.thumbnail_percent > Browser.max_thumbnail_percent) return error.InvalidLayout;
    const tool_count = try toolCount(state.version);
    const total = state.docs + tool_count;
    const slot = taskSlot(state, tool_count);
    var seen: [Dock.max_tabs + 2]bool = @splat(false);
    var stack: [Dock.max_nodes]Id = undefined;
    var count: usize = 0;
    var m: Dock = .{ .native_windows = true };
    for (state.nodes) |node| {
        if (node.split) |axis| {
            if (node.collapsed or node.tabs.len != 0 or node.floating != null or count < 2 or !(node.ratio > 0 and node.ratio < 1)) return error.InvalidLayout;
            const left = stack[count - 2];
            const right = stack[count - 1];
            if (left == Dock.invalid or right == Dock.invalid) {
                count -= 1;
                stack[count - 1] = if (left == Dock.invalid) right else left;
                continue;
            }
            const id = m.branch(left, right, axis, node.ratio);
            if (node.trailing) m.nodes[id].kind.split.anchor = .trailing;
            count -= 1;
            stack[count - 1] = id;
            continue;
        }
        if (node.tabs.len == 0 or node.tabs.len > total) return error.InvalidLayout;
        if (std.mem.findScalar(u16, node.tabs, node.current) == null) return error.InvalidLayout;
        var kept: [Dock.max_tabs]Item = undefined;
        var len: usize = 0;
        for (node.tabs) |k| {
            if ((node.collapsed and k >= tool_count) or k >= total or seen[k]) return error.InvalidLayout;
            seen[k] = true;
            const it = savedItem(k, tool_count, state.version);
            if (it == .targets and k != slot) continue;
            kept[len] = it;
            len += 1;
        }
        if (len == 0) {
            if (node.floating == null) {
                stack[count] = Dock.invalid;
                count += 1;
            }
            continue;
        }
        const id = m.group(kept[0..len]);
        const group = &m.nodes[id];
        const t = group.tabs();
        t.position = node.tab_position;
        group.collapsed = node.collapsed;
        const current = savedItem(node.current, tool_count, state.version);
        if (t.find(current) != null) t.current = current;
        if (node.floating) |b| {
            if (m.n_floating >= Dock.max_floats) return error.InvalidLayout;
            if (!(@abs(b.x) <= 100000 and @abs(b.y) <= 100000)) return error.InvalidLayout;
            if (!(b.width >= 96 and b.width <= 32768 and b.height >= 96 and b.height <= 32768)) return error.InvalidLayout;
            group.floating = b;
            group.pinned = node.pinned;
            if (node.home) |home| if (home < total) {
                const to = savedItem(home, tool_count, state.version);
                if (t.find(to) == null) group.return_to = to;
            };
            m.floating[m.n_floating] = id;
            m.n_floating += 1;
        } else {
            stack[count] = id;
            count += 1;
        }
    }
    if (count != 1 or stack[0] == Dock.invalid or std.mem.findScalar(bool, seen[0..total], false) != null) return error.InvalidLayout;
    m.root = stack[0];
    if (state.version == 1) {
        const t = m.nodes[m.find(.output).?].tabs();
        const prior = t.current;
        t.insert(.terminal, .output);
        t.current = prior;
    }
    if (tool_count <= @backingInt(Item.remote)) {
        const t = m.nodes[m.find(.graph).?].tabs();
        const prior = t.current;
        t.insert(.remote, null);
        t.current = prior;
        if (!m.visible(.graph) or std.mem.findScalar(u16, state.hidden, @backingInt(Item.graph)) != null) m.hide(.remote);
    }
    if (tool_count <= @backingInt(Item.cache)) {
        const t = m.nodes[m.find(.performance).?].tabs();
        const prior = t.current;
        t.insert(.cache, null);
        t.current = prior;
    }
    for ([_]Item{ .settings, .code_colors, .language_paths, .targets }) |item| {
        if (tool_count > @backingInt(item)) continue;
        const t = m.nodes[m.find(.doc(0)).?].tabs();
        const prior = t.current;
        t.insert(item, null);
        t.current = prior;
        m.hide(item);
    }
    // Translate the old document numbers before adding tools that reuse
    // those numbers. Never change the current tab in an existing group.
    for ([_]Item{ .debugger, .disassembly, .git, .search_panel }, [_]Item{ .terminal, .graph, .terminal, .outline }) |item, home| {
        if (tool_count > @backingInt(item)) continue;
        const tabs = m.nodes[m.find(home).?].tabs();
        const current = tabs.current;
        tabs.insert(item, null);
        tabs.current = current;
        m.hide(item);
    }
    if (state.version < 16) {
        const tabs = m.nodes[m.find(.output).?].tabs();
        const current = tabs.current;
        tabs.insert(.refactor, null);
        tabs.current = current;
        m.hide(.refactor);
    }
    for (state.hidden) |k| {
        if (k >= tool_count) return error.InvalidLayout;
        const item = savedItem(k, tool_count, state.version);
        if (item == .targets and k != slot) continue;
        if (!m.visible(item)) return error.InvalidLayout;
        m.hide(item);
    }
    reconcileDocuments(&m, state.docs, n);
    m.custom = state.custom;
    return m;
}

fn reconcileDocuments(dock: *Dock, saved: usize, current: usize) void {
    if (current < saved) {
        for (current..saved) |i| dock.extract(.doc(i));
        for (dock.floating[0..dock.n_floating]) |id| {
            const node = &dock.nodes[id];
            const home = node.return_to orelse continue;
            if (dock.find(home) == null) node.return_to = null;
        }
    } else if (current > saved) {
        const tabs = dock.nodes[dock.find(.doc(0)).?].tabs();
        const prior = tabs.current;
        for (saved..current) |i| tabs.insert(.doc(i), null);
        tabs.current = prior;
    }
}

test "restore a split, a hidden tool and a native window without reviving closed files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m: Dock = .{};
    Panels.reset(&m, .code, 4, 0);
    try std.testing.expect(m.move(.browser, .{ .side = .floating, .target = Dock.invalid, .preview = .{ .x = -910, .y = 80, .width = 614, .height = 445 } }));
    m.nodes[m.find(.browser).?].pinned = true;
    const a = arena.allocator();
    const state = try snapshot(a, &m, .code, 4);
    const bytes = try std.json.Stringify.valueAlloc(a, state, .{});
    const data = try std.json.parseFromSliceLeaky(State, a, bytes, .{});
    var loaded = try decodeLegacy(data, 2, 1);
    loaded.arrange(.{ .width = 1230, .height = 700 }, .{}, .doc(1));
    try std.testing.expect(loaded.isActive(.doc(0)) and loaded.isActive(.doc(1)));
    try std.testing.expect(loaded.find(.doc(2)) == null and !loaded.visible(.graph));
    try std.testing.expectEqual(1, loaded.n_floating);
    try std.testing.expect(loaded.nodes[loaded.find(.browser).?].pinned);
    try std.testing.expect(loaded.redock(loaded.find(.browser).?));
    try std.testing.expect(!loaded.nodes[loaded.find(.browser).?].pinned);
    const extra = try decodeLegacy(data, 8, 6);
    try std.testing.expect(extra.find(.doc(7)) != null);
}
test "reject duplicate tabs, impossible references and truncated splits" {
    var state: State = .{ .preset = .studio, .docs = 1, .custom = true, .nodes = &.{.{ .tabs = &.{ 0, 0 } }}, .hidden = &.{} };
    try std.testing.expectError(error.InvalidLayout, decodeLegacy(state, 1, 0));
    state.nodes = &.{.{ .tabs = &.{65000} }};
    try std.testing.expectError(error.InvalidLayout, decodeLegacy(state, 1, 0));
    state.nodes = &.{.{ .split = .horizontal }};
    try std.testing.expectError(error.InvalidLayout, decodeLegacy(state, 1, 0));
}

test "version one layouts keep document slot zero when adding the terminal" {
    const state: State = .{ .version = 1, .preset = .studio, .docs = 2, .custom = true, .nodes = &.{
        .{ .tabs = &.{ 8, 9 }, .current = 9 }, .{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, .current = 1 }, .{ .split = .vertical },
    }, .hidden = &.{2} };
    const restored = try decodeLegacy(state, 2, 1);
    try std.testing.expectEqual(restored.find(.output), restored.find(.terminal));
    try std.testing.expectEqual(restored.find(.doc(0)), restored.find(.doc(1)));
    try std.testing.expect(!restored.visible(.problems));
}

test "view collection preserves compact selection and rejects incomplete collections" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var views: Views = .{};
    defer views.deinit(a);
    const code = try views.append(a, "代码");
    code.generated = true;
    code.browser.thumbnail_percent = 150;
    const shell = try views.append(a, "终端");
    Panels.reset(&code.dock, .studio, 4, 3);
    code.active = 3;
    code.dock.zoom = code.dock.select(.doc(3));
    Panels.reset(&shell.dock, .code, 4, 0);
    shell.dock.zoom = shell.dock.select(.terminal);
    shell.terminal.focused = true;
    shell.terminal.rail_width = 137;
    var states = [_]State{ try savePage(temp, code, 4), try savePage(temp, shell, 4) };
    var book = Book{ .current = 1, .serial = 8, .views = &states };
    const json = try std.json.Stringify.valueAlloc(temp, book, .{});
    const data = try std.json.parseFromSliceLeaky(Book, temp, json, .{});
    var restored = try decodeBook(a, data, 2);
    defer restored.deinit(a);
    try std.testing.expectEqualStrings("终端", restored.active().name());
    try std.testing.expect(restored.pages[0].generated);
    try std.testing.expectEqual(150, restored.pages[0].browser.thumbnail_percent);
    try std.testing.expectEqual(100, restored.pages[1].browser.thumbnail_percent);
    try std.testing.expect(!restored.active().generated);
    try std.testing.expect(restored.active().terminal.focused);
    try std.testing.expectEqual(restored.active().dock.find(.terminal), restored.active().dock.zoom);
    try std.testing.expectEqual(137, restored.active().terminal.rail_width);
    try std.testing.expectEqual(1, restored.pages[0].active);
    try std.testing.expectEqual(restored.pages[0].dock.find(.doc(1)), restored.pages[0].dock.zoom);
    try std.testing.expectEqual(8, restored.serial);
    states[1].zoom_tab = 65535;
    try std.testing.expectError(error.InvalidLayout, decodeBook(a, book, 3));
    book.current = 2;
    try std.testing.expectError(error.InvalidLayout, decodeBook(a, book, 3));
}

test "restore keeps the current tool in a mixed document group when another group has focus" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var source: Views = .{};
    defer source.deinit(t.allocator);
    const page = try source.append(t.allocator, "Mixed");
    Panels.reset(&page.dock, .studio, 2, 0);
    const group = page.dock.find(.doc(0)).?;
    try t.expect(page.dock.move(.graph, .{ .target = group, .side = .center }));
    _ = page.dock.select(.browser);
    const saved = try savePage(arena.allocator(), page, 2);
    const book: Book = .{ .current = 0, .serial = 1, .views = &.{saved} };
    for ([_]usize{ 1, 2, 3 }) |docs| {
        var loaded = try decodeBook(t.allocator, book, docs);
        defer loaded.deinit(t.allocator);
        const dock = &loaded.active().dock;
        try t.expectEqual(dock.find(.browser).?, dock.selected);
        try t.expectEqual(Item.graph, dock.nodes[dock.find(.doc(0)).?].tabs().current);
    }
}

test "choose a layout by version and reject truncated books without a legacy fallback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields = "\"preset\":\"studio\",\"docs\":1,\"nodes\":[],\"hidden\":[],\"custom\":false";
    const old = try parse(a, "{\"version\":1," ++ fields ++ "}");
    try t.expectEqual(1, old.legacy.version);
    try t.expectError(error.InvalidLayout, parse(a, "{\"version\":3," ++ fields ++ "}"));
    try t.expectError(error.InvalidLayout, parse(a, "{\"version\":99}"));
    try t.expectError(error.InvalidLayout, parse(a, "{\"version\":3,"));
}

test "v5 keeps document zero, v6 round trips a settings tab and per-group title placement" {
    const t = std.testing;
    const old = State{ .version = 5, .name = "窗口", .preset = .studio, .active_doc = 0, .docs = 1, .custom = true, .nodes = &.{
        .{ .tabs = &.{11}, .current = 11 }, .{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, .current = 10 }, .{ .split = .vertical },
    }, .selected_tab = 11, .zoom_tab = 11, .hidden = &.{9} };
    var views = try decodeBook(t.allocator, .{ .version = 5, .serial = 1, .current = 0, .views = &.{old} }, 1);
    defer views.deinit(t.allocator);
    const m = &views.active().dock;
    try t.expectEqual(Item.doc(0), m.nodes[m.selected].tabs().current);
    try t.expectEqual(m.selected, m.zoom.?);
    try t.expect(!m.visible(.settings) and !m.visible(.remote));
    try t.expectEqual(.top, m.nodes[m.selected].tabs().position);
    views.active().status.place(.performance, .right);
    views.active().status.place(.settings, .left);
    views.active().status.toggle(.bottom);
    m.setTabPosition(m.select(.settings), .left);
    m.setTabPosition(m.find(.cache).?, .right);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const book = try encodeBook(a, &views, 1);
    const bytes = try std.json.Stringify.valueAlloc(a, book, .{});
    const saved = try parse(a, bytes);
    var loaded = try decodeBook(t.allocator, saved.book, 1);
    defer loaded.deinit(t.allocator);
    const dock = &loaded.active().dock;
    try t.expectEqual(.settings, dock.nodes[dock.selected].tabs().current);
    try t.expectEqual(.left, dock.nodes[dock.selected].tabs().position);
    try t.expectEqual(.right, dock.nodes[dock.find(.cache).?].tabs().position);
    try t.expectEqualDeep(views.active().status, loaded.active().status);
}

test "v4 document zero stays selected when adding the cache panel" {
    const t = std.testing;
    const old = State{ .version = 4, .name = "编辑", .preset = .studio, .active_doc = 0, .docs = 1, .custom = true, .nodes = &.{
        .{ .tabs = &.{10}, .current = 10 }, .{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, .current = 7 }, .{ .split = .vertical },
    }, .selected_tab = 10, .zoom_tab = 10, .hidden = &.{9} };
    var views = try decodeBook(t.allocator, .{ .version = 4, .serial = 1, .current = 0, .views = &.{old} }, 1);
    defer views.deinit(t.allocator);
    const dock = &views.active().dock;
    try t.expectEqual(dock.find(.doc(0)), dock.zoom);
    try t.expectEqual(Item.doc(0), dock.nodes[dock.selected].tabs().current);
    try t.expectEqual(dock.find(.performance), dock.find(.cache));
    try t.expectEqual(Item.performance, dock.nodes[dock.find(.cache).?].tabs().current);
    try t.expect(!dock.visible(.remote));
}

test "a v3 book moves document ids past Remote Hub including zoom and focus" {
    const t = std.testing;
    const legacy = State{ .name = "编辑", .preset = .studio, .active_doc = 1, .docs = 2, .custom = true, .nodes = &.{
        .{ .tabs = &.{ 9, 10 }, .current = 10 }, .{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8 }, .current = 3 }, .{ .split = .vertical },
    }, .selected_tab = 10, .zoom_tab = 10, .hidden = &.{} };
    var views = try decodeBook(t.allocator, .{ .version = 3, .serial = 1, .current = 0, .views = &.{legacy} }, 2);
    defer views.deinit(t.allocator);
    const dock = &views.active().dock;
    try t.expectEqual(dock.find(.doc(1)), dock.zoom);
    try t.expectEqual(Item.doc(1), dock.nodes[dock.selected].tabs().current);
    try t.expectEqual(dock.find(.graph), dock.find(.remote));
}

test "v6 status bars and document numbers migrate past the language panels" {
    const t = std.testing;
    const old = State{ .version = 6, .name = "Code", .preset = .studio, .docs = 1, .custom = true, .hidden = &.{11}, .status = .{ .left = true, .items = &.{ .left, .bottom, .none, .none, .none, .none, .right, .left, .bottom, .none, .none, .right } }, .nodes = &.{.{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, .current = 12 }}, .selected_tab = 12 };
    var views = try decodeBook(t.allocator, .{ .version = 6, .serial = 1, .current = 0, .views = &.{old} }, 1);
    defer views.deinit(t.allocator);
    const page = views.active();
    try t.expectEqual(Item.doc(0), page.dock.nodes[page.dock.selected].tabs().current);
    try t.expect(!page.dock.visible(.code_colors) and !page.dock.visible(.language_paths));
    try t.expectEqual(.left, page.status.position(.performance));
    try t.expectEqual(.none, page.status.position(.code_colors));
}

test "v7 and v8 preserve documents, zoom and tools when Git is added" {
    const t = std.testing;
    for ([_]u16{ 7, 8 }) |version| {
        const count = try toolCount(version);
        const current: u16 = @intCast(count + 1);
        var ids: [18]u16 = undefined;
        for (&ids, 0..) |*number, i| number.* = @intCast(i);
        const old = State{
            .version = version,
            .name = "Source",
            .preset = .studio,
            .docs = 2,
            .custom = true,
            .hidden = &.{1},
            .active_doc = 1,
            .selected_tab = current,
            .zoom_tab = current,
            .nodes = &.{.{ .tabs = ids[0 .. count + 2], .current = current }},
        };
        var views = try decodeBook(t.allocator, .{ .version = version, .serial = 1, .current = 0, .views = &.{old} }, 2);
        defer views.deinit(t.allocator);
        const page = views.active();
        try t.expectEqual(Item.doc(1), page.dock.nodes[page.dock.selected].tabs().current);
        try t.expectEqual(page.dock.find(.doc(1)), page.dock.zoom);
        try t.expect(page.dock.find(.git) != null and !page.dock.visible(.git));
        try t.expectEqual(.right, page.status.position(.git));
        try t.expectEqual(version == 8, page.dock.visible(.debugger));
        try t.expectEqual(version == 8, page.dock.visible(.disassembly));
        try t.expect(!page.dock.visible(.output));
    }
}

test "the old default Debug footer is removed once, user choices survive" {
    const t = std.testing;
    for ([_]u16{ 9, 9, 10 }, [_]Place{ .bottom, .left, .bottom }, [_]Place{ .none, .left, .bottom }) |version, placed, expected| {
        const count = 17;
        var places: [count]Place = @splat(.none);
        places[@backingInt(Item.debugger)] = placed;
        var ids: [count + 1]u16 = undefined;
        for (&ids, 0..) |*id, i| id.* = @intCast(i);
        const view = State{
            .version = version,
            .name = "Edit",
            .preset = .studio,
            .docs = 1,
            .custom = true,
            .status = .{ .items = &places },
            .hidden = &.{},
            .nodes = &.{.{ .tabs = &ids, .current = count }},
        };
        var views = try decodeBook(t.allocator, .{ .version = version, .serial = 1, .current = 0, .views = &.{view} }, 1);
        defer views.deinit(t.allocator);
        const page = views.active();
        try t.expectEqual(expected, page.status.position(.debugger));
        try t.expectEqual(.right, page.status.position(.search_panel));
        try t.expect(!page.dock.visible(.search_panel));
        try t.expectEqual(Item.doc(0), page.dock.nodes[page.dock.selected].tabs().current);
    }
}

test "older layouts retain documents and keep refactor preview hidden" {
    const t = std.testing;
    inline for (.{ 11, 12, 14, 15 }) |version| {
        const tools = comptime toolCount(version) catch unreachable;
        var tabs: [tools + 2]u16 = undefined;
        for (&tabs, 0..) |*id, i| id.* = @intCast(i);
        const view = State{
            .version = version,
            .name = "Workspace",
            .preset = .studio,
            .docs = 2,
            .custom = true,
            .active_doc = 1,
            .selected_tab = tools + 1,
            .zoom_tab = tools + 1,
            .hidden = &.{@backingInt(Item.search_panel)},
            .nodes = &.{.{ .tabs = &tabs, .current = tools + 1 }},
        };
        var views = try decodeBook(t.allocator, .{ .version = version, .serial = 1, .current = 0, .views = &.{view} }, 2);
        defer views.deinit(t.allocator);
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        defer arena.deinit();
        const saved = try encodeBook(arena.allocator(), &views, 2);
        try t.expectEqual(current_version, saved.version);
        var again = try decodeBook(t.allocator, saved, 2);
        defer again.deinit(t.allocator);
        for ([_]*Views{ &views, &again }) |book| {
            const dock = &book.active().dock;
            try t.expect(dock.visible(.output) and !dock.visible(.search_panel));
            try t.expect(dock.find(.refactor) != null and !dock.visible(.refactor));
            try t.expect(dock.visible(.doc(0)) and dock.visible(.doc(1)));
            try t.expectEqual(Item.doc(1), dock.nodes[dock.selected].tabs().current);
            try t.expectEqual(dock.find(.doc(1)), dock.zoom);
            for ([_]Item{.targets}) |item| {
                try t.expect(dock.find(item) != null);
                try t.expectEqual(@backingInt(item) < tools, dock.visible(item));
            }
        }
    }
}

test "task buttons migrate from the old footer once without disturbing customized views" {
    const t = std.testing;
    const count = 21;
    var ids: [count + 1]u16 = undefined;
    for (&ids, 0..) |*id, i| id.* = @intCast(i);
    var places: [count]Place = @splat(.none);
    @memset(places[18..], .bottom);
    const original = State{
        .version = 13,
        .name = "Old view",
        .preset = .studio,
        .docs = 1,
        .custom = true,
        .status = .{ .right = false, .items = &places },
        .hidden = &.{},
        .nodes = &.{.{ .tabs = &ids, .current = count }},
    };
    var custom = original;
    var custom_items = places;
    custom_items[@backingInt(Item.targets)] = .left;
    custom_items[@backingInt(Item.output)] = .right;
    custom.status = .{ .left = true, .items = &custom_items };
    var views = try decodeBook(t.allocator, .{ .version = 13, .serial = 2, .current = 0, .views = &.{ original, custom } }, 1);
    defer views.deinit(t.allocator);
    const first = &views.active().status;
    try t.expectEqual(.right, first.position(.targets));
    try t.expectEqual(.bottom, first.position(.output));
    try t.expect(!first.right);
    try t.expectEqual(.left, views.pages[1].status.position(.targets));
    try t.expectEqual(.right, views.pages[1].status.position(.output));

    first.place(.targets, .bottom);
    first.place(.output, .none);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const saved = try encodeBook(arena.allocator(), &views, 1);
    var again = try decodeBook(t.allocator, saved, 1);
    defer again.deinit(t.allocator);
    try t.expectEqual(.bottom, again.active().status.position(.targets));
    try t.expectEqual(.none, again.active().status.position(.output));
}

test "v14 preserves the focused floating target and prunes obsolete split groups" {
    const t = std.testing;
    const state = State{
        .name = "Legacy",
        .version = 14,
        .preset = .studio,
        .docs = 2,
        .custom = true,
        .selected_tab = 20,
        .hidden = &.{18},
        .active_doc = 1,
        .nodes = &.{
            .{ .tabs = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 21, 22 }, .current = 22 },
            .{ .tabs = &.{18}, .current = 18 },
            .{ .split = .horizontal },
            .{ .tabs = &.{19}, .current = 19 },
            .{ .split = .vertical },
            .{ .tabs = &.{20}, .current = 20, .floating = .{ .x = 30, .y = 50, .width = 400, .height = 300 }, .home = 22 },
        },
    };
    var book = try decodeBook(t.allocator, .{ .version = 14, .serial = 1, .current = 0, .views = &.{state} }, 2);
    defer book.deinit(t.allocator);
    const dock = &book.active().dock;
    try t.expect(dock.visible(.targets));
    try t.expectEqual(@as(usize, 1), dock.n_floating);
    try t.expectEqual(dock.floating[0], dock.selected);
    try t.expectEqual(Item.doc(1), dock.nodes[dock.root].tabs().current);
    try t.expectEqual(Item.doc(1), dock.nodes[dock.selected].return_to.?);
}
