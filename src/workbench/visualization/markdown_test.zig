const std = @import("std");
const t = std.testing;
const ui = @import("../interface.zig");
const kit = @import("zide_ui");
const Doc = @import("../../editor/document.zig");
const md = @import("../../editor/markdown.zig");
const Graph = @import("panel.zig");
const Page = @import("markdown_layout.zig");

test "Markdown block boundaries, setext, list indentation and literal fences" {
    const input =
        \\# 标题 ###
        \\
        \\A section
        \\---------
        \\- [x] Checked
        \\  + [ ] Child
        \\21) Item
        \\> Quote
        \\* * *
        \\````zig
        \\# hidden
        \\```
        \\````
        \\~~~text
        \\unclosed
    ;
    var doc = try Doc.init(t.allocator, "readme.md", input);
    defer doc.deinit();
    var reader = md.Reader{ .doc = &doc };
    const title = reader.next().?;
    try t.expectEqual(.heading, title.kind);
    try t.expectEqualStrings("标题", title.content);
    try t.expectEqual(2, reader.next().?.level);
    try t.expect(reader.next().?.checked);
    const item = reader.next().?;
    try t.expect(item.kind == .task and !item.checked and item.level == 1);
    try t.expectEqualStrings("21)", reader.next().?.marker);
    try t.expectEqual(.quote, reader.next().?.kind);
    try t.expectEqual(.rule, reader.next().?.kind);
    const code = reader.next().?;
    try t.expectEqualStrings("zig", code.content);
    try t.expectEqual(12, code.end);
    try t.expectEqual(15, reader.next().?.end);
    try t.expectEqual(null, reader.next());
}

test "Markdown escaped delimiters, inline styles, nested links and Unicode table cells" {
    var spans: std.ArrayList(md.Span) = .empty;
    defer spans.deinit(t.allocator);
    try md.spans(t.allocator, &spans, .{ .value = "**one *two* three** ``a`b`` ~~test~~ [**文档**](https://e/a(b)) ![图](img) \\* a_b_c" }, 0);
    try t.expect(spans.items[1].style.bold and spans.items[1].style.italic);
    try t.expectEqualStrings("two", spans.items[1].value);
    try t.expect(spans.items[4].style.code);
    try t.expectEqualStrings("a`b", spans.items[4].value);
    try t.expect(spans.items[6].style.strike);
    try t.expectEqualStrings("文档", spans.items[8].value);
    try t.expect(spans.items[8].style.bold);
    try t.expectEqualStrings("https://e/a(b)", spans.items[8].link);
    try t.expect(spans.items[10].style.image);
    try t.expectEqualStrings("* a_b_c", spans.getLast().value);
    var cells = md.Cells.init(" | 编号 | a\\|b | `x|y` | ");
    try t.expectEqualStrings("编号", cells.next().?);
    try t.expectEqualStrings("a\\|b", cells.next().?);
    try t.expectEqualStrings("`x|y`", cells.next().?);
    try t.expectEqual(null, cells.next());
    try t.expectEqual(.center, md.Cells.alignment(":---:"));
    try t.expectEqual(.right, md.Cells.alignment("---:"));
}

test "Markdown page reflows by width, refreshes on unsaved edits and retains byte boundaries" {
    const input =
        \\# abc中文🌱
        \\This is a long English line with 你好，世界 that wraps to fit a very small screen.
        \\## Table
        \\键 | 值
        \\:--- | ---:
        \\名称 | `例子`
        \\
        \\```zig
        \\const answer = 42;
        \\```
    ;
    try t.expect(Graph.provider(.markdown) != null);
    var doc = try Doc.init(t.allocator, "readme.md", input);
    defer doc.deinit();
    var controls = ui.Controls{ .allocator = t.allocator };
    defer controls.deinit();
    var list = kit.Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const c = ui.Canvas{ .time = 0, .scale = 1.25, .controls = &controls, .list = &list, .scratch = t.allocator, .clip = ui.rect(0, 0, 720, 560) };
    var page: Page = .{};
    defer page.deinit(t.allocator);
    try page.update(t.allocator, &doc, 8, c, 626, 1);
    const height = page.height;
    try t.expectEqual(2, page.headings.items.len);
    try t.expectEqual(3, page.blocks.items[page.at(.row, 3)].row);
    try t.expectEqual(.table, page.blocks.items[page.at(.row, 5)].kind);
    const code = page.blocks.getLast();
    try t.expectEqual(.zig, code.lang);
    try t.expectEqual(.keyword, page.runs.items[code.first].role);
    try page.update(t.allocator, &doc, 8, c, 114, 1);
    try t.expect(page.height > height);
    for (page.runs.items) |run| {
        try t.expect(std.unicode.utf8ValidateSlice(run.text.bytes(&doc)));
        try t.expect(run.x + run.width <= 114.01);
    }
    try doc.insert("### New\n");
    try page.update(t.allocator, &doc, 8, c, 114, 1);
    try t.expectEqual(3, page.headings.items.len);
    try t.expectEqualStrings("New", page.runs.items[0].text.bytes(&doc));
    try doc.undo(false);
    try page.update(t.allocator, &doc, 8, c, 114, 1);
    try t.expectEqual(2, page.headings.items.len);
}

test "soft paragraph breaks preserve their source rows and explicit breaks force new baselines" {
    const input = "one\ntwo  \nthree\\\nfour\n\nfive\n\n*word* and other text";
    var doc = try Doc.init(t.allocator, "notes.md", input);
    defer doc.deinit();
    var controls = ui.Controls{ .allocator = t.allocator };
    defer controls.deinit();
    var list = kit.Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const c = ui.Canvas{ .time = 0, .scale = 1, .controls = &controls, .list = &list, .scratch = t.allocator, .clip = ui.rect(0, 0, 720, 560) };
    var page: Page = .{};
    defer page.deinit(t.allocator);
    try page.update(t.allocator, &doc, 10, c, 626, 1);
    const blocks = page.blocks.items;
    try t.expectEqual(blocks[0].y, blocks[1].y);
    try t.expect(blocks[1].continuation > 0);
    try t.expectEqual(0, page.firstVisible(blocks[1].y));
    try t.expectEqual(2, page.firstVisible(blocks[1].bottom()));
    try t.expectEqualStrings("three", page.runs.items[blocks[2].first].text.bytes(&doc));
    try t.expect(blocks[2].y < blocks[3].y and blocks[4].y > blocks[3].bottom());
    try page.update(t.allocator, &doc, 10, c, 53, 1);
    const last = page.blocks.getLast();
    const runs = page.runs.items[last.first..][0..last.count];
    var whole = false;
    for (runs) |run| {
        if (std.mem.find(u8, run.text.bytes(&doc), "and") != null) whole = true;
    }
    try t.expect(whole);
}

test "Markdown preview remains valid at each edit boundary, including incomplete fences and an empty file" {
    const sample = "# 中文\n[**参数**](a(b)c)\n\n量 | 值\n--- | :---:\n\\| | `π`\n~~~zig\nconst s = \"🌾\";\n~~~";
    var doc = try Doc.init(t.allocator, "draft.mdown", "");
    defer doc.deinit();
    var controls = ui.Controls{ .allocator = t.allocator };
    defer controls.deinit();
    var list = kit.Draw.List{ .allocator = t.allocator };
    defer list.deinit();
    const c = ui.Canvas{ .time = 0, .scale = 1, .controls = &controls, .list = &list, .scratch = t.allocator, .clip = ui.rect(0, 0, 110, 320) };
    var page: Page = .{};
    defer page.deinit(t.allocator);
    try page.update(t.allocator, &doc, 1, c, 80, 1);
    try t.expectEqual(0, page.blocks.items.len);
    var it = (try std.unicode.Utf8View.init(sample)).iterator();
    while (it.nextCodepointSlice()) |next| {
        try doc.insert(next);
        try page.update(t.allocator, &doc, 1, c, 80, 1);
        for (page.runs.items) |run| {
            try t.expect(std.unicode.utf8ValidateSlice(run.text.bytes(&doc)));
            try t.expect(std.unicode.utf8ValidateSlice(run.link.bytes(&doc)));
        }
        for (page.blocks.items, 0..) |block, i| {
            try t.expect(block.first + block.count <= page.runs.items.len);
            if (i != 0) try t.expect(page.blocks.items[i - 1].bottom() <= block.bottom());
        }
    }
    try t.expectEqualStrings(sample, doc.text());
}
