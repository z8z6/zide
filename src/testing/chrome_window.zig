//! Pin the animation to reproducible frames, independently of the GPU frame rate.
const std = @import("std");
const App = @import("../workbench/app.zig");
const Paint = @import("../workbench/paint.zig");
const ui = @import("../workbench/interface.zig");
const capture = @import("frame_capture.zig");
const events = @import("input.zig");
const scenario = @import("scenario.zig").spec(.chrome);
const Mark = @import("../editor/git_lines.zig").Mark;

pub fn prepare(proc: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(proc.io, scenario.base ++ "/project");
    try cwd.createDirPath(proc.io, scenario.state ++ "/config");
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.state ++ "/config/preferences.json", .data = "{}" });
    try cwd.writeFile(proc.io, .{ .sub_path = scenario.entry.?, .data =
        \\const std = @import("std");
        \\
        \\pub const Language = enum { zh, en };
        \\const languages = std.enums.values(Language);
        \\
        \\comptime {
        \\    for (languages) |lang| {
        \\        const tag = @tagName(lang);
        \\        if (tag.len == 0) @compileError("Empty tag");
        \\    }
        \\}
        \\
        \\pub fn Catalog(comptime T: type) type {
        \\    return struct {
        \\        value: T,
        \\
        \\        pub fn get(self: @This()) T {
        \\            return self.value;
        \\        }
        \\    };
        \\}
        \\
        \\pub fn main() void {
        \\    const text = Catalog([]const u8){ .value = "Hello" };
        \\    std.debug.print("{s}\n", .{text.get()});
        \\}
    });
}

fn checkMidpoint(app: *App) !void {
    const s = &app.desk.main;
    const bar = app.layer.frame.bounds(.title);
    const strip = @import("../workbench/targets/strip.zig").bounds(bar);
    const code = app.layer.view.content();
    const edge = ui.right(app.layer.view.foldColumn());
    var turning: usize = 0;
    var changes: usize = 0;
    var deletions: usize = 0;
    var shaded: usize = 0;
    for (s.list.commands.items, 0..) |cmd, i| {
        if (cmd.paint != .rectangle) continue;
        const b = cmd.bounds;
        const r = cmd.paint.rectangle;
        if (r.material == .button_cap and b.y < ui.bottom(bar)) {
            const stream = &s.renderer.text;
            const at = stream.controlInstance(i) orelse return error.MissingCap;
            const instance = stream.quads.items[at];
            if (b.x >= ui.right(strip)) {
                if (instance.uv[2] <= 0 or instance.tint[1] >= 0) return error.StaticTitleBackground;
                turning += 1;
            } else if (instance.uv[2] != 0) return error.MovingPinnedTools;
        }
        if (b.y < code.y or b.y >= ui.bottom(code) or r.material != .flat) continue;
        if (b.x >= edge and ui.right(b) <= code.x) {
            if (b.width == 3 and b.height == app.layer.view.line_height) changes += 1;
            if (b.width == 7 and b.height == 3) deletions += 1;
        }
        if (b.x == code.x and b.width == code.width and b.height == app.layer.view.line_height)
            shaded += 1;
    }
    if (turning != 4) return error.IncompleteTitleFace;
    if (changes != 4 or deletions != 2) return error.MisplacedGitMarks;
    if (shaded < 6) return error.MissingComptimeBackground;
}

fn frame(app: *App, progress: f32, name: []const u8) !void {
    const s = &app.desk.main;
    const extent = s.renderer.post.target.?.extent;
    const now = app.time();
    app.chrome.roll = .{ .last = now, .progress = progress, .target = progress > 0 };
    try Paint.redraw(app, extent.width, extent.height, now);
    if (app.chrome.roll.progress != progress) return error.UnexpectedRoll;
    if ((events.findTarget(s, .cmd(.quit)) != null) != (progress == 1)) return error.MovingTitleHit;
    if (events.findTarget(s, .cmd(.build)) == null) return error.MissingPinnedTools;
    if (progress == 0.5 and app.render_style == .matte) try checkMidpoint(app);
    try capture.save(app.process.io, app.allocator, s.renderer, name);
}

pub fn exercise(app: *App) !void {
    const s = &app.desk.main;
    if (s.renderer.post.target == null) return;
    app.sound.enabled = false;
    app.setTheme(.dark);
    app.setRenderStyle(.matte);
    app.layer.view.reduced = false;
    app.controls.update(ui.none, app.time());
    try app.command(.layout_reset);
    app.selectItem(.doc(0));
    // Exercise the same mark locations regardless of local Git state.
    const doc = app.layer.ws.doc();
    if (doc.lineCount() < 10) return error.UnexpectedSample;
    doc.git_lines.deinit(doc.allocator);
    const marks = try doc.allocator.alloc(Mark, doc.lineCount());
    @memset(marks, .{});
    marks[2].kind = .modified;
    marks[3].kind = .added;
    marks[5].above = true;
    marks[7].kind = .modified;
    marks[8].kind = .added;
    marks[9].below = true;
    doc.git_lines.marks = marks;
    doc.git_lines.revision = doc.revision;
    try frame(app, 0, "chrome-rest");
    try frame(app, 0.25, "chrome-early");
    try frame(app, 0.5, "chrome-half");
    try frame(app, 0.75, "chrome-late");
    try frame(app, 1, "chrome-open");
    app.setTheme(.light);
    try frame(app, 0.5, "chrome-light");
    app.setRenderStyle(.mica);
    try frame(app, 0.5, "chrome-mica");
    app.setRenderStyle(.minimal);
    try frame(app, 0.5, "chrome-minimal");
    try app.command(.quit);
}
