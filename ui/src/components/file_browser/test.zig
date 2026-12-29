const std = @import("std");
const t = std.testing;
const Browser = @import("root.zig");
const data = @import("source.zig");
const controls = @import("../controls.zig");
const Draw = @import("../../draw_list.zig");

fn entries() [5]Browser.Entry {
    return .{
        .{ .path = "one", .folder = true },
        .{ .path = "one/src", .folder = true, .parent = 0, .depth = 1 },
        .{ .path = "one/src/main.zig", .parent = 1, .depth = 2 },
        .{ .path = "one/示例.md", .parent = 0, .depth = 1 },
        .{ .path = "two", .folder = true, .root_id = 1 },
    };
}

test "browser multi-selection toggles items and ranges include only visible entries" {
    var items = entries();
    var view: Browser = .{};
    var selection: Browser.Selection = .{};
    defer selection.deinit(t.allocator);
    view.enter(0);
    _ = view.activate(&items, .{ .select = 1 }, false);
    try selection.extend(t.allocator, &view, &items, 3, true);
    try t.expectEqualSlices(usize, &.{ 1, 3 }, selection.ids.items);
    try selection.extend(t.allocator, &view, &items, 1, false);
    try t.expectEqualSlices(usize, &.{3}, selection.ids.items);
    try t.expectEqual(3, view.selected.?);
    try selection.extend(t.allocator, &view, &items, 3, false);
    try t.expect(view.selected == null and !view.multi_select);
    try selection.extend(t.allocator, &view, &items, 3, false);
    try selection.extend(t.allocator, &view, &items, 1, true);
    try t.expectEqualSlices(usize, &.{ 1, 3 }, selection.ids.items);
    view.enter(1);
    try t.expect(!view.multi_select and view.selected == null);
}

test "browser navigation is copyable, opens files via the host and rejects stale row IDs" {
    var items = entries();
    var view: Browser = .{};
    try t.expect(!data.visible(&items, 2));
    view.locate(&items, 2);
    try t.expect(data.visible(&items, 2));
    try t.expectEqual(1, view.dir.?);
    try t.expectEqual(2, view.key(&items, .enter).?);
    var copy = view;
    copy.navigate(&items, .up);
    try t.expectEqual(0, copy.dir.?);
    try t.expectEqual(1, view.dir.?);
    copy.navigate(&items, .back);
    try t.expectEqual(1, copy.dir.?);
    copy.navigate(&items, .forward);
    try t.expectEqual(0, copy.dir.?);
    _ = copy.activate(&items, .{ .toggle = 0 }, false);
    try t.expect(!data.visible(&items, 2));
    _ = copy.activate(&items, .{ .folder = 0 }, false);
    try t.expect(data.visible(&items, 2));
    try t.expect(copy.activate(&items, .{ .select = 99 }, true) == null);
    try t.expect(copy.activate(&items, .{ .folder = 3 }, true) == null);
    try t.expectEqual(0, copy.dir.?);
    copy.navigate(&items, .filter);
    copy.append("示例");
    copy.backspace();
    try t.expectEqualStrings("示", copy.query[0..copy.len]);
    try t.expectEqual(3, copy.key(&items, .enter).?);
    copy.reset();
    try t.expect(copy.dir == null and copy.selected == null and copy.len == 0);
}

test "thumbnail zoom keeps the pointed row in view, clamps and survives refresh" {
    var browser: Browser = .{
        .view = controls.rect(200, 60, 510, 400),
        .tree = controls.rect(0, 60, 198, 400),
        .total = 100,
        .first = 4,
        .selected = 22,
    };
    const p = controls.Point{ .x = 330, .y = 230 };
    // At 100% this points at filtered item 26 in the second displayed row.
    try t.expectEqual(5, browser.cells(browser.view).cols);
    browser.wheelWithControl(p, -0.25, true);
    try t.expectEqual(100, browser.thumbnail_percent);
    try t.expectEqual(4, browser.first);
    browser.wheelWithControl(p, -0.75, true);
    try t.expectEqual(110, browser.thumbnail_percent);
    try t.expectEqual(4, browser.columns_per_row);
    try t.expectEqual(5, browser.first);
    try t.expectEqual(22, browser.selected.?);
    browser.wheelWithControl(p, -20, true);
    try t.expectEqual(Browser.max_thumbnail_percent, browser.thumbnail_percent);
    browser.wheelWithControl(p, 30, true);
    try t.expectEqual(Browser.min_thumbnail_percent, browser.thumbnail_percent);
    browser.wheelWithControl(.{ .x = 60, .y = 90 }, -1, true);
    try t.expectEqual(Browser.min_thumbnail_percent, browser.thumbnail_percent);
    browser.reset();
    try t.expectEqual(Browser.min_thumbnail_percent, browser.thumbnail_percent);
    browser.view = controls.rect(0, 0, 600, 320);
    browser.grid = false;
    browser.wheelWithControl(p, -1, true);
    try t.expectEqual(Browser.min_thumbnail_percent, browser.thumbnail_percent);
    try t.expectEqual(25, browser.cells(browser.view).height);
}

test "precision wheel detents do not leak across navigation or ordinary scrolling" {
    var browser: Browser = .{ .view = controls.rect(0, 0, 640, 480), .total = 200 };
    const p = controls.Point{ .x = 18, .y = 20 };
    for (0..119) |_| browser.wheelWithControl(p, -1.0 / 120.0, true);
    try t.expectEqual(100, browser.thumbnail_percent);
    browser.wheelWithControl(p, -1.0 / 120.0, true);
    try t.expectEqual(110, browser.thumbnail_percent);
    browser.wheelWithControl(p, 0.5, true);
    browser.enter(1);
    browser.wheelWithControl(p, 0.5, true);
    browser.wheelWithControl(p, 1, false);
    browser.wheelWithControl(p, 0.5, true);
    try t.expectEqual(110, browser.thumbnail_percent);
    try t.expectEqual(1, browser.first);
    browser.wheelWithControl(p, -0.5, true);
    browser.wheelWithControl(p, -0.5, true);
    try t.expectEqual(120, browser.thumbnail_percent);
    browser.view.width = 49;
    try t.expect(!browser.cells(browser.view).grid);
}

test "each zoom step changes the tile size even when the dock can only show one row" {
    var browser: Browser = .{ .view = controls.rect(0, 0, 603, 120), .thumbnail_percent = Browser.min_thumbnail_percent };
    var previous: f32 = 0;
    while (true) {
        const grid = browser.cells(browser.view);
        try t.expect(grid.width > previous);
        try t.expect(grid.width * controls.f(grid.cols) <= browser.view.width - 10);
        previous = grid.width;
        if (browser.thumbnail_percent == Browser.max_thumbnail_percent) break;
        browser.wheelWithControl(.{ .x = 15, .y = 15 }, -1, true);
    }
}

test "zoom reflows filtered rows before the next arrow key and preserves the chosen file" {
    var files: [80]Browser.Entry = @splat(.{ .path = "visible.md" });
    for (&files, 0..) |*entry, i| {
        if (i % 2 != 0) entry.path = "hidden.txt";
    }
    var browser: Browser = .{ .view = controls.rect(0, 0, 510, 400) };
    browser.append(".md");
    browser.total = 40;
    browser.selected = 12;
    browser.wheelWithControl(.{ .x = 160, .y = 168 }, -1, true);
    try t.expectEqual(4, browser.columns_per_row);
    try t.expectEqual(12, browser.selected.?);
    _ = browser.key(&files, .down);
    try t.expectEqual(20, browser.selected.?);
    browser.wheelWithControl(.{ .x = 160, .y = 168 }, 1, true);
    try t.expectEqual(5, browser.columns_per_row);
    _ = browser.key(&files, .up);
    try t.expectEqual(10, browser.selected.?);
    try t.expectEqual(10, browser.key(&files, .enter).?);
}

test "browser renders a borrowed multi-root tree and maps actions without editor state" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Kit = controls.Toolkit(Browser.Action);
    var hits: Kit.Controls = .{ .allocator = t.allocator };
    defer hits.deinit();
    var list: Draw.List = .{ .allocator = t.allocator };
    defer list.deinit();
    const box = controls.rect(10, 2, 623, 320);
    const c = Kit.Canvas{ .clip = box, .controls = &hits, .scratch = arena.allocator(), .time = 0, .scale = 1, .list = &list };
    var items = entries();
    const source = Browser.Source{ .items = &items, .roots = &.{ "one", "two" }, .labels = &.{ "One", "Two" } };
    var view: Browser = .{};
    try view.paint(c, box, source, .{ .map = Browser.identity });
    try t.expectEqual(2, view.total);
    try t.expectEqualStrings("One", source.label(0));
    try t.expectEqualStrings("one/src/main.zig", source.relative(2));
    var saw_toggle = false;
    for (hits.hits.items) |hit| {
        if (hit.action == .toggle and hit.action.toggle == 0) saw_toggle = true;
    }
    try t.expect(saw_toggle);
    _ = view.activate(&items, .{ .select = 0 }, true);
    view.navigate(&items, .view);
    const x = controls.right(view.tree) + 0.75;
    const begin = controls.Point{ .x = x - 5, .y = view.tree.y + 15 };
    try t.expect(hits.hit(begin).?.action == .divider);
    try t.expect(hits.hit(.{ .x = x + 5, .y = begin.y }).?.action == .divider);
    view.drag(.divider, view.press(.divider, begin), begin, .{ .x = begin.x + 19, .y = begin.y });
    try t.expectEqual(190, view.tree_width);
    try view.paint(c, controls.rect(0, 0, 238, 96), source, .{ .map = Browser.identity });
    try t.expect(view.tree.empty() and !view.grid);
    try t.expectEqual(2, view.total);
    view.wheel(begin, 1);
    try view.paint(c, controls.rect(0, 0, 238, 96), source, .{ .map = Browser.identity });
    try t.expectEqual(1, view.first);
    try t.expectEqual(1, view.maxScroll());
    try t.expect(list.commands.items.len > 0);
}

test "only browser chrome takes light in grid, list and two-row breadcrumb layouts" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Kit = controls.Toolkit(Browser.Action);
    var hits: Kit.Controls = .{ .allocator = t.allocator, .reduce_motion = true };
    defer hits.deinit();
    var list = Draw.List{ .allocator = t.allocator, .render_style = .matte };
    defer list.deinit();
    var items = entries();
    const source = Browser.Source{ .items = &items, .roots = &.{ "one", "two" }, .labels = &.{ "One", "Two" } };
    for ([_]f32{ 820, 314 }) |width| {
        const box = controls.rect(0, 0, width, 284);
        const c = Kit.Canvas{ .clip = box, .controls = &hits, .scratch = arena.allocator(), .time = 0, .scale = 1.25, .list = &list };
        for ([_]bool{ true, false }) |grid| {
            var view = Browser{ .dir = 0, .selected = 3, .grid = grid };
            hits.begin(0);
            hits.pointer = .{ .x = width - 110, .y = 81 };
            list.clear();
            try view.paint(c, box, source, .{ .map = Browser.identity });
            const body = controls.rect(0, view.view.y, width, box.height - view.view.y);
            var bars: usize = 0;
            var contents: usize = 0;
            for (list.commands.items) |cmd| {
                if (cmd.paint != .rectangle or cmd.paint.rectangle.material != .matte) continue;
                const paint = cmd.paint.rectangle;
                if (cmd.bounds.intersect(cmd.clip).intersect(body).empty()) {
                    if (paint.light_response == 1) bars += 1;
                } else {
                    try t.expectEqual(@as(f32, 0), paint.light_response);
                    contents += 1;
                }
            }
            try t.expectEqual(@as(usize, if (width < 400) 2 else 1), bars);
            try t.expect(contents >= 2); // Selected entry and the file count.
        }
    }
}

test "clickable path follows real parent ids, scrolls in a narrow panel and records history" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const Kit = controls.Toolkit(Browser.Action);
    var hits: Kit.Controls = .{ .allocator = t.allocator };
    defer hits.deinit();
    var list = Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const box = controls.rect(0, 0, 1100, 312);
    const c = Kit.Canvas{ .clip = box, .controls = &hits, .scratch = arena.allocator(), .time = 0, .scale = 1.25, .list = &list };
    var items = [_]Browser.Entry{
        .{ .path = "/workspace/audio", .folder = true },
        .{ .path = "/workspace/audio/notes", .folder = true, .depth = 1, .parent = 0 },
        .{ .path = "/workspace/audio/notes/notes", .folder = true, .depth = 2, .parent = 1 },
        .{ .path = "/workspace/audio/notes/notes/样本", .folder = true, .depth = 3, .parent = 2 },
        .{ .path = "/workspace/dsp", .folder = true, .root_id = 1 },
    };
    const source = Browser.Source{ .items = &items, .roots = &.{ "/workspace/audio", "/workspace/dsp" }, .labels = &.{ "音频", "DSP" } };
    var view: Browser = .{};
    view.enter(3);
    try view.paint(c, box, source, .{ .map = Browser.identity });
    var count: usize = 0;
    var clicked: ?Browser.Action = null;
    for (hits.hits.items) |hit| {
        if (hit.action != .crumb) continue;
        const p: controls.Point = .{ .x = controls.cx(hit.bounds), .y = controls.cy(hit.bounds) };
        try t.expect(view.path_bounds.contains(p));
        try t.expectEqual(hit.action, hits.hit(p).?.action);
        if (hit.action.crumb == 1) clicked = hit.action;
        count += 1;
    }
    try t.expectEqual(5, count);
    view.navigate(&items, .filter);
    view.append("notes");
    _ = view.activate(&items, clicked.?, false);
    try t.expect(view.dir == 1 and view.len == 0 and !view.filtering);
    try t.expect(data.visible(&items, 2));
    view.navigate(&items, .back);
    try t.expectEqual(3, view.dir.?);
    hits.begin(1);
    const small = controls.rect(0, 0, 158, 200);
    try view.paint(c, small, source, .{ .map = Browser.identity });
    try t.expect(view.path_bounds.y >= controls.bottom(view.filter_rect));
    try t.expect(view.path_max > 1);
    view.wheel(.{ .x = controls.cx(view.path_bounds), .y = controls.cy(view.path_bounds) }, -1);
    try t.expectEqual(1, view.path_offset);
    hits.begin(2);
    try view.paint(c, small, source, .{ .map = Browser.identity });
    for (hits.hits.items) |hit| {
        if (hit.action == .crumb and hit.action.crumb == 2) {
            _ = view.activate(&items, hit.action, false);
            break;
        }
    } else return error.HiddenAncestor;
    try t.expect(view.dir == 2 and view.path_offset == 0);
    _ = view.activate(&items, .{ .crumb = null }, false);
    try t.expect(view.dir == null);
}
