//! Native Markdown checks run against a private project and settings directory.
const std = @import("std");
const App = @import("../workbench/app.zig");
const ui = @import("../workbench/interface.zig");
const Graph = @import("../workbench/visualization/panel.zig");
const Markdown = @import("../workbench/visualization/markdown.zig");
const events = @import("input.zig");
const capture = @import("frame_capture.zig");

const scenario = @import("scenario.zig").spec(.markdown);
const project = scenario.base ++ "/project";
const config = scenario.state ++ "/config";
const sample =
    \\# Designing a low-pass filter
    \\
    \\A **one-pole filter** smooths a signal with a single parameter, `alpha`.
    \\Follow the [filter notes](https://example.org/filter) for the *step response* and implementation details.
    \\
    \\> 提示  ·  系数越小，曲线越平滑，响应时间也越长。
    \\
    \\## Update the sample
    \\
    \\```zig
    \\// A small step towards the incoming sample.
    \\fn lowPass(prev: f32, input: f32, alpha: f32) f32 {
    \\    return prev + alpha * (input - prev);
    \\}
    \\```
    \\
    \\## Choose the response
    \\
    \\| Preset | Alpha | Response |
    \\| :--- | ---: | :--- |
    \\| Slow | `0.10` | 平滑抖动 |
    \\| Balanced | `0.45` | 音量包络 |
    \\| Fast | `0.90` | 瞬态响应 |
    \\
    \\### Listening checklist
    \\
    \\- [x] Normalize **both channels** before processing
    \\- [ ] Compare the dry signal with the *filtered* mix
    \\- [ ] Record the peak amplitude
    \\
    \\---
    \\
    \\## Playback
    \\
    \\1. Select a short recording.
    \\2. Loop the transition between two sections.
    \\3. Adjust the gain to avoid clipping.
    \\
    \\- Monitor in stereo
    \\  - Keep a dry reference
    \\  - Compare ~~loudness~~ tone
    \\
    \\![Filter response](art/示例%20图.png "Zide")
    \\
    \\~~~python
    \\def scale(sample, gain):
    \\    return sample * gain
    \\~~~
;
var stage: usize = 0;
var next: f32 = 0;
var wide: f32 = 0;

pub fn prepare(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(init.io, project ++ "/art");
    try cwd.copyFile("assets/icons/zide.png", cwd, project ++ "/art/示例 图.png", init.io, .{});
    try cwd.createDirPath(init.io, config);
    try cwd.writeFile(init.io, .{ .sub_path = config ++ "/preferences.json", .data = "{}" });
    try cwd.writeFile(init.io, .{ .sub_path = scenario.entry.?, .data = sample });
}

fn shot(app: *App, name: []const u8) !void {
    try capture.save(app.process.io, app.allocator, app.desk.main.renderer, name);
}

pub fn exercise(app: *App) !void {
    const now = app.time();
    if (now < next) return;
    const layer = app.layer;
    const doc = layer.ws.doc();
    const view = &layer.graph;
    const page = &layer.visuals.markdown.page;
    const s = &app.desk.main;
    const center = ui.Point{ .x = ui.cx(view.bounds), .y = ui.cy(view.bounds) };
    errdefer std.debug.print("Markdown stage {d}, {d} headings, {d} blocks, row {d}, zoom {d}, offset {d}, width {d}\n", .{
        stage, page.headings.items.len, page.blocks.items.len, doc.location().row, view.zoom, view.pan.y, page.width,
    });
    switch (stage) {
        0 => {
            app.sound.enabled = false;
            app.setLanguage(.zh);
            app.setRenderStyle(.matte);
            try app.command(.theme_dark);
            try app.command(.layout_graph);
            layer.view.reduced = true;
            app.selectItem(.doc(0));
        },
        1 => {
            if (!std.mem.eql(u8, doc.text(), sample) or page.headings.items.len != 5 or page.revision != doc.revision) return error.MissingPreview;
            var has_picture = false;
            for (page.runs.items) |r| if (r.image) |img| {
                if (r.width > page.width or @abs(r.image_height / r.width - ui.f(img.source_height) / ui.f(img.source_width)) > 0.001) return error.DistortedPreview;
                has_picture = true;
            };
            if (!has_picture) {
                if (now > 12) return error.MissingImage;
                return;
            }
            wide = page.width;
            try shot(app, "markdown-dark");
            for (s.controls.hits.items) |hit| {
                if (std.mem.startsWith(u8, hit.tip, "https://example.org/filter")) {
                    try events.click(s, .{ .x = ui.cx(hit.bounds), .y = ui.cy(hit.bounds) });
                    break;
                }
            } else return error.NoLink;
            if (doc.location().row != 3) return error.WrongLinkLine;
            try events.click(s, try events.target(s, .{ .graph_step = true }));
        },
        2 => {
            if (doc.location().row != 7) return error.WrongHeading;
            try events.click(s, try events.target(s, .{ .graph_node = page.at(.row, 12) }));
            if (doc.location().row != 12) return error.WrongCodeLine;
            try events.click(s, try events.target(s, .{ .graph_step = false }));
            if (doc.location().row != 0) return error.WrongPreviousHeading;
            try app.command(.graph_reset);
            app.setLanguage(.en);
            try app.command(.theme_light);
        },
        3 => {
            try shot(app, "markdown-light");
            try events.wheel(s, center, -120);
            if (view.pan.y >= 0 or view.zoom != 1) return error.NoScroll;
            const before = view.pan.y;
            try events.drag(s, center, .{ .x = center.x + 11, .y = center.y - 36 }, false);
            if (view.pan.y >= before or view.pan.x != 0 or doc.location().row != 0) return error.DragNavigated;
            try events.wheelWith(s, center, 120, events.ctrl);
            if (view.zoom <= 1) return error.NoMarkdownZoom;
        },
        4 => {
            if (page.zoom != view.zoom or view.pan.y >= 0) return error.ReflowLostPosition;
            const p = try events.target(s, .{ .graph_node = Markdown.scrollbar });
            try events.drag(s, p, .{ .x = p.x, .y = ui.bottom(view.bounds) - 5 }, false);
            if (view.pan.y > view.bounds.height - page.height + 1) return error.ScrollbarNotAtEnd;
        },
        5 => {
            var visible_image = false;
            for (s.controls.hits.items) |hit| if (std.mem.startsWith(u8, hit.tip, "Filter response")) {
                visible_image = true;
            };
            if (!visible_image) return error.ImageNotVisible;
            try shot(app, "markdown-bottom");
            try app.command(.graph_reset);
            try app.command(.layout_studio);
            app.selectItem(.graph);
            app.selectItem(.doc(layer.ws.active));
            app.setLanguage(.zh);
            try app.command(.theme_dark);
        },
        6 => {
            if (page.width >= wide or view.pan.y != 0 or view.zoom != 1) return error.NoNarrowReflow;
            try shot(app, "markdown-narrow");
            try doc.insert("## Live preview\n\n");
            if (Graph.locate(layer, .{ .node = 0 }, false) != null) return error.StaleSourcePosition;
        },
        7 => {
            if (!doc.dirty() or page.revision != doc.revision or page.headings.items.len != 6) return error.LiveEditMissing;
            try doc.undo(false);
            doc.jump(doc.startOf(doc.lineCount() - 2));
        },
        8 => {
            if (doc.dirty() or page.headings.items.len != 5 or view.pan.y >= 0) return error.UndoOrFollowFailed;
            try app.command(.close_tab);
        },
        9 => {
            if (!doc.start_page) return error.MissingStartPage;
            if (!events.drawnText(s, "双击新建文件")) return error.MissingStartPageHeading;
            try shot(app, "start-page");
            const pos = try events.target(s, .start_page);
            try events.click(s, pos);
            try events.click(s, pos);
            if (!layer.ws.doc().untitled or layer.ws.doc().start_page) return error.MissingDraft;
            try layer.ws.doc().insert("# Scratch");
        },
        10 => {
            if (doc.index.lang != .markdown or page.headings.items.len != 1 or page.revision != doc.revision) return error.DraftPreviewMissing;
            try shot(app, "markdown-draft");
            try doc.undo(false);
            if (doc.dirty()) return error.DraftUndoFailed;
            try app.command(.close_tab);
        },
        11 => {
            if (!doc.start_page) return error.MissingStartPage;
            std.debug.print("Markdown local image, aspect ratio, themes, navigation, live edits, double-click draft, preview and undo OK\n", .{});
            return app.command(.quit);
        },
        else => unreachable,
    }
    stage += 1;
    next = now + 0.28;
    app.desk.startAnimation(now, 0.4);
    app.desk.invalidate();
}
