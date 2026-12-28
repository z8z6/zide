const std = @import("std");
pub const bitmap = @import("languages/bitmap.zig");

/// A small stroke set on a 24-unit grid. Masks use the same atlas as text.
pub const Icon = enum {
    mark,
    zig,
    layers,
    code,
    file,
    folder,
    folder_open,
    files,
    search,
    outline,
    bookmark,
    flag,
    terminal,
    application,
    server,
    database,
    tools,
    sliders,
    palette,
    eye,
    focus,
    sun,
    moon,
    left,
    right,
    down,
    up,
    back,
    forward,
    close,
    minimize,
    maximize,
    restore,
    plus,
    new_file,
    open,
    save,
    check,
    check_circle,
    warning,
    error_circle,
    collapse,
    refresh,
    more,
    pin,
    play,
    play_outline,
    stop,
    hammer,
    flask,
    sidebar,
    panel,
    map,
    command,
    crosshair,
    info,
    copy,
    undo,
    redo,
    settings,
    bell,
    rain,
    star,
    chevrons,
    function,
    cube,
    variable,
    hash,
    image,
    dots,
    lock,
    branch,
    volume,
    mute,
    grid,
    tree,
    browser,
    layout,
    split,
    split_rows,
    node_graph,
    popout,
    sliders_h,
    folder_back,
    folder_front,
    paper,
    grip,
    sort,
    funnel,
    menu,
    pulse,
    pause,
    debug,
    instructions,
    step_over,
    step_into,
    step_out,
    memory,
    diamond,
    dot,
    log,
    c,
    cpp,
    java,
    python,
    enter,
    toml,
    json,
    html,
    css,
    markdown,
    cmake,
    xml,
    yaml,
    assembly,
    go,
    rust,
    csharp,
    shell,
    powershell,
    csv,
    typescript,
    javascript,
    react,
    vue,
    nodejs,
    gradle,
    maven,
    mlir,
    mir,
    llvm_ir,

    // Document, analysis and editing paths live in icons/paths.zig.
    home,
    new_project,
    file_details,
    binary_file,
    executable_file,
    object_file,
    library,
    archive,
    machine_code,
    entry_point,
    file_start,
    visualization,
    inheritance,
    record_layout,
    flow_graph,
    section_layout,
    program_segments,
    data_directories,
    symbol_table,
    histogram,
    import_symbol,
    export_symbol,
    global_symbol,
    local_symbol,
    call_stack,
    registers,
    cut,
    paste,
    rename,
    trash,
    comment,
    format_document,
    word_wrap,
    save_as,
    multi_row_tabs,
    folder_add,
    file_list,
    workspace,
    tabs,
    clear_list,
    duplicate_line,
    select_all,
    definition,
    references,
    thread,
    type_symbol,
    class_type,
    interface_type,
    basic_block,
    flow_branch,
    return_flow,
    fold_all,
    unfold_all,

    pub fn artwork(kind: Icon) ?bitmap.Source {
        return switch (kind) {
            .c => @embedFile("languages/c.bgra"),
            .cpp => @embedFile("languages/cpp.bgra"),
            .python => @embedFile("languages/python.bgra"),
            .zig => @embedFile("languages/zig.bgra"),
            .java => @embedFile("languages/java.bgra"),
            .toml => @embedFile("languages/toml.bgra"),
            .json => @embedFile("languages/json.bgra"),
            .html => @embedFile("languages/html.bgra"),
            .css => @embedFile("languages/css.bgra"),
            .cmake => @embedFile("languages/cmake.bgra"),
            .xml => @embedFile("languages/xml.bgra"),
            .yaml => @embedFile("languages/yaml.bgra"),
            inline .go, .csharp, .powershell, .typescript, .gradle, .maven, .mlir, .mir, .llvm_ir => |id| @embedFile("languages/" ++ @tagName(id) ++ ".bgra"),
            else => null,
        };
    }
};

const Point = [2]f32;
const Canvas = struct {
    pixels: []u8,
    width: usize,
    scale: f32,
    weight: f32 = 1.7,

    fn add(self: Canvas, x: usize, y: usize, coverage: f32) void {
        const idx = y * self.width + x;
        self.pixels[idx] = @max(self.pixels[idx], @as(u8, @intFromFloat(@min(1, @max(0, coverage)) * 255 + 0.5)));
    }

    pub fn stroke(self: Canvas, x: f32, y: f32, u: f32, v: f32) void {
        const dx = u - x;
        const dy = v - y;
        for (0..self.width) |j| {
            const py = (@as(f32, @floatFromInt(j)) + 0.5) / self.scale - y;
            for (0..self.width) |i| {
                const px = (@as(f32, @floatFromInt(i)) + 0.5) / self.scale - x;
                const t = @min(1, @max(0, (px * dx + py * dy) / @max(0.0001, dx * dx + dy * dy)));
                const a = px - t * dx;
                const b = py - t * dy;
                self.add(i, j, (self.weight * 0.5 - @sqrt(a * a + b * b)) * self.scale + 0.5);
            }
        }
    }

    pub fn path(self: Canvas, points: []const Point) void {
        for (points[1..], points[0 .. points.len - 1]) |q, p| self.stroke(p[0], p[1], q[0], q[1]);
    }

    // Arc angles in degrees, clockwise from the right. At toolbar sizes
    // the chord error stays below a tenth of a pixel.
    pub fn arc(self: Canvas, center: Point, radius: f32, comptime from: f32, comptime to: f32) void {
        const steps: usize = @intFromFloat(@ceil(@abs(to - from) / 15));
        var previous: Point = undefined;
        for (0..steps + 1) |i| {
            const angle = std.math.degreesToRadians(from + (to - from) * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps)));
            const next: Point = .{ center[0] + radius * @cos(angle), center[1] + radius * @sin(angle) };
            if (i > 0) self.stroke(previous[0], previous[1], next[0], next[1]);
            previous = next;
        }
    }

    pub fn ring(self: Canvas, x: f32, y: f32, r: f32) void {
        for (0..self.width) |j| {
            const py = (@as(f32, @floatFromInt(j)) + 0.5) / self.scale - y;
            for (0..self.width) |i| {
                const px = (@as(f32, @floatFromInt(i)) + 0.5) / self.scale - x;
                self.add(i, j, (self.weight * 0.5 - @abs(@sqrt(px * px + py * py) - r)) * self.scale + 0.5);
            }
        }
    }

    pub fn box(self: Canvas, x: f32, y: f32, w: f32, h: f32) void {
        self.path(&.{ .{ x, y }, .{ x + w, y }, .{ x + w, y + h }, .{ x, y + h }, .{ x, y } });
    }

    // Window and panel glyphs share the same outline and optical margins.
    pub fn frame(self: Canvas) void {
        self.roundedBox(2.5, 3.5, 19, 17, 2);
    }

    pub fn roundedBox(self: Canvas, x: f32, y: f32, w: f32, h: f32, r: f32) void {
        for (0..self.width) |j| {
            const dy = @abs((@as(f32, @floatFromInt(j)) + 0.5) / self.scale - y - h / 2) - h / 2 + r;
            for (0..self.width) |i| {
                const dx = @abs((@as(f32, @floatFromInt(i)) + 0.5) / self.scale - x - w / 2) - w / 2 + r;
                const distance = @sqrt(@max(0, dx) * @max(0, dx) + @max(0, dy) * @max(0, dy)) + @min(0, @max(dx, dy)) - r;
                self.add(i, j, (self.weight / 2 - @abs(distance)) * self.scale + 0.5);
            }
        }
    }

    pub fn dot(self: Canvas, x: f32, y: f32) void {
        var brush = self;
        brush.weight = 3;
        brush.ring(x, y, 0);
    }

    pub fn fill(self: Canvas, points: []const Point) void {
        const ss = 4;
        for (0..self.width) |j| for (0..self.width) |i| {
            var ink: f32 = 0;
            for (0..ss * ss) |s| {
                const px = (@as(f32, @floatFromInt(i * ss + s % ss)) + 0.5) / (ss * self.scale);
                const py = (@as(f32, @floatFromInt(j * ss + s / ss)) + 0.5) / (ss * self.scale);
                var last = points[points.len - 1];
                var inside = false;
                for (points) |p| {
                    if ((p[1] > py) != (last[1] > py) and px < (last[0] - p[0]) * (py - p[1]) / (last[1] - p[1]) + p[0]) inside = !inside;
                    last = p;
                }
                if (inside) ink += 1.0 / @as(f32, ss * ss);
            }
            self.add(i, j, ink);
        };
    }

    fn paint(c: Canvas, icon: Icon) void {
        switch (icon) {
            .grid => {
                for ([_]f32{ 3, 14 }) |x| for ([_]f32{ 3, 14 }) |y| {
                    c.roundedBox(x, y, 7, 7, 1.4);
                };
            },
            .tree => {
                for ([_]f32{ 5, 12, 19 }) |y| {
                    c.dot(4, y);
                    c.stroke(9, y, 21, y);
                }
            },
            .browser => {
                c.frame();
                c.stroke(2.5, 9, 21.5, 9);
                c.stroke(9, 9, 9, 20.5);
            },
            .layout => {
                c.frame();
                c.stroke(14, 3.5, 14, 20.5);
                c.stroke(2.5, 14, 14, 14);
                c.stroke(14, 10, 21.5, 10);
            },
            .split => {
                c.frame();
                c.stroke(12, 3.5, 12, 20.5);
            },
            .split_rows => {
                c.frame();
                c.stroke(2.5, 12, 21.5, 12);
            },
            .node_graph => {
                c.roundedBox(2.5, 9, 6, 6, 1.3);
                c.roundedBox(15.5, 3, 6, 6, 1.3);
                c.roundedBox(15.5, 15, 6, 6, 1.3);
                c.stroke(8.5, 12, 12, 12);
                c.path(&.{ .{ 15.5, 6 }, .{ 13, 6 }, .{ 12, 7 }, .{ 12, 17 }, .{ 13, 18 }, .{ 15.5, 18 } });
            },
            .popout => {
                c.path(&.{ .{ 10, 5 }, .{ 5, 5 }, .{ 3.6, 5.6 }, .{ 3, 7 }, .{ 3, 19 }, .{ 3.6, 20.4 }, .{ 5, 21 }, .{ 17, 21 }, .{ 18.4, 20.4 }, .{ 19, 19 }, .{ 19, 14 } });
                c.path(&.{ .{ 14, 3 }, .{ 21, 3 }, .{ 21, 10 } });
                c.stroke(10, 14, 21, 3);
            },
            .sliders_h => {
                c.stroke(3, 7, 6, 7);
                c.ring(8.5, 7, 2.5);
                c.stroke(11, 7, 21, 7);
                c.stroke(3, 17, 13, 17);
                c.ring(15.5, 17, 2.5);
                c.stroke(18, 17, 21, 17);
            },
            .folder_back => c.fill(&.{ .{ 1.3, 5 }, .{ 2.2, 4.1 }, .{ 9.2, 4.1 }, .{ 11.3, 6.3 }, .{ 21.6, 6.3 }, .{ 22.6, 7.5 }, .{ 22.6, 18.8 }, .{ 21.6, 20 }, .{ 2.4, 20 }, .{ 1.3, 18.9 } }),
            .folder_front => c.fill(&.{ .{ 1.2, 8.8 }, .{ 2, 8 }, .{ 21.8, 8 }, .{ 22.8, 9 }, .{ 22.8, 18.9 }, .{ 21.7, 20 }, .{ 2.2, 20 }, .{ 1.2, 19 } }),
            .paper => c.fill(&.{ .{ 4, 2.5 }, .{ 5, 1.5 }, .{ 14.4, 1.5 }, .{ 20, 7 }, .{ 20, 21.3 }, .{ 18.9, 22.5 }, .{ 5, 22.5 }, .{ 4, 21.5 } }),
            .grip => for (0..3) |i| {
                const y = 6 + @as(f32, @floatFromInt(i)) * 6;
                c.dot(9, y);
                c.dot(15, y);
            },
            .sort => {
                c.stroke(3, 5, 21, 5);
                c.stroke(3, 12, 16, 12);
                c.stroke(3, 19, 10, 19);
            },
            .funnel => c.path(&.{ .{ 2, 4 }, .{ 22, 4 }, .{ 14, 13 }, .{ 14, 19 }, .{ 10, 21 }, .{ 10, 13 }, .{ 2, 4 } }),
            .diamond => c.path(&.{ .{ 12, 2 }, .{ 22, 12 }, .{ 12, 22 }, .{ 2, 12 }, .{ 12, 2 } }),
            .dot => c.dot(12, 12),
            .volume, .mute => {
                c.path(&.{ .{ 3, 9 }, .{ 7, 9 }, .{ 12, 5 }, .{ 12, 19 }, .{ 7, 15 }, .{ 3, 15 }, .{ 3, 9 } });
                if (icon == .volume) {
                    c.path(&.{ .{ 15, 9 }, .{ 16.5, 12 }, .{ 15, 15 } });
                    c.path(&.{ .{ 18, 5.5 }, .{ 20.5, 9 }, .{ 21, 12 }, .{ 20.5, 15 }, .{ 18, 18.5 } });
                } else {
                    c.stroke(16, 9, 22, 15);
                    c.stroke(16, 15, 22, 9);
                }
            },
            .mark => {
                c.fill(&.{ .{ 0, 4 }, .{ 17.5, 4 }, .{ 13.7, 7.8 }, .{ 4, 7.8 } });
                c.fill(&.{ .{ 2, 21 }, .{ 20.4, 2.6 }, .{ 24, 2.6 }, .{ 20.9, 5.7 }, .{ 23.9, 5.7 }, .{ 6.1, 21 } });
                c.fill(&.{ .{ 8.2, 20 }, .{ 12.7, 16.2 }, .{ 23.7, 16.2 }, .{ 20, 20 } });
            },
            .zig, .c, .cpp, .python, .java, .toml, .json, .html, .css, .markdown, .cmake, .xml, .yaml => unreachable, // Embedded artwork.
            .go, .rust, .csharp, .powershell, .typescript, .gradle, .maven, .mlir, .mir, .llvm_ir => unreachable,
            .javascript => {
                // The two letters are knocked out of the badge so the same
                // atlas mask also works against a light row selection.
                var pen = c;
                pen.weight = 2.2;
                pen.path(&.{ .{ 11, 10 }, .{ 11, 17.5 }, .{ 9.5, 19 }, .{ 7, 19 }, .{ 5.7, 17.8 } });
                pen.path(&.{ .{ 19.5, 11 }, .{ 18, 10 }, .{ 15.5, 10 }, .{ 14.3, 11.5 }, .{ 14.6, 13 }, .{ 19.1, 15.5 }, .{ 19.5, 17.5 }, .{ 18, 19 }, .{ 15.4, 19 }, .{ 14, 18 } });
                for (c.pixels, 0..) |*v, i| {
                    const x = @as(f32, @floatFromInt(i % c.width)) + 0.5;
                    const y = @as(f32, @floatFromInt(i / c.width)) + 0.5;
                    const edge = @min(x, y, c.scale * 24 - x, c.scale * 24 - y) - c.scale;
                    const square: u8 = @intFromFloat(std.math.clamp(edge + 0.5, 0, 1) * 255);
                    v.* = square -| v.*;
                }
            },
            .react => {
                var pen = c;
                pen.weight = @max(1.45, 0.87 / c.scale);
                for ([_]f32{ 0, std.math.pi / 3.0, -std.math.pi / 3.0 }) |angle| {
                    var last: Point = undefined;
                    for (0..37) |i| {
                        const phase = @as(f32, @floatFromInt(i)) * (std.math.pi / 18.0);
                        const x = 10.8 * @cos(phase);
                        const y = 4.1 * @sin(phase);
                        const next: Point = .{ 12 + x * @cos(angle) - y * @sin(angle), 12 + x * @sin(angle) + y * @cos(angle) };
                        if (i > 0) pen.stroke(last[0], last[1], next[0], next[1]);
                        last = next;
                    }
                }
                c.dot(12, 12);
            },
            .vue => {
                c.fill(&.{ .{ 0, 2.5 }, .{ 4.8, 2.5 }, .{ 12, 15 }, .{ 19.2, 2.5 }, .{ 24, 2.5 }, .{ 12, 23.2 } });
                c.fill(&.{ .{ 6.6, 2.5 }, .{ 10, 2.5 }, .{ 12, 6.1 }, .{ 14, 2.5 }, .{ 17.4, 2.5 }, .{ 12, 11.9 } });
            },
            .nodejs => {
                c.path(&.{ .{ 12, 1.4 }, .{ 21.2, 6.7 }, .{ 21.2, 17.3 }, .{ 12, 22.6 }, .{ 2.8, 17.3 }, .{ 2.8, 6.7 }, .{ 12, 1.4 } });
                c.path(&.{ .{ 8.6, 16 }, .{ 8.6, 8 }, .{ 15.4, 16 }, .{ 15.4, 8 } });
            },
            .shell => {
                c.box(2, 4, 20, 16);
                c.path(&.{ .{ 6, 8 }, .{ 10, 12 }, .{ 6, 16 } });
                c.stroke(12, 16, 17, 16);
            },
            .csv => {
                c.box(3, 3, 18, 18);
                c.fill(&.{ .{ 3, 3 }, .{ 21, 3 }, .{ 21, 8 }, .{ 3, 8 } });
                c.stroke(3, 14, 21, 14);
                c.stroke(9, 8, 9, 21);
                c.stroke(15, 8, 15, 21);
            },
            .assembly => {
                c.box(5.5, 5.5, 13, 13);
                c.box(9.5, 9.5, 5, 5);
                for ([_]f32{ 8, 12, 16 }) |p| {
                    c.stroke(2, p, 5, p);
                    c.stroke(19, p, 22, p);
                    c.stroke(p, 2, p, 5);
                    c.stroke(p, 19, p, 22);
                }
            },
            .layers => {
                c.path(&.{ .{ 2, 8 }, .{ 12, 3 }, .{ 22, 8 }, .{ 12, 13 }, .{ 2, 8 } });
                c.path(&.{ .{ 2, 12 }, .{ 12, 17 }, .{ 22, 12 } });
                c.path(&.{ .{ 2, 16 }, .{ 12, 21 }, .{ 22, 16 } });
            },
            .cube => {
                c.path(&.{ .{ 3, 7 }, .{ 12, 2 }, .{ 21, 7 }, .{ 21, 17 }, .{ 12, 22 }, .{ 3, 17 }, .{ 3, 7 }, .{ 12, 12 }, .{ 21, 7 } });
                c.stroke(12, 12, 12, 22);
            },
            .code => {
                c.path(&.{ .{ 7, 7 }, .{ 2, 12 }, .{ 7, 17 } });
                c.path(&.{ .{ 17, 7 }, .{ 22, 12 }, .{ 17, 17 } });
                c.stroke(14, 4, 10, 20);
            },
            .files => {
                c.path(&.{ .{ 8, 17 }, .{ 8, 2 }, .{ 16, 2 }, .{ 21, 7 }, .{ 21, 17 }, .{ 8, 17 } });
                c.path(&.{ .{ 16, 2 }, .{ 16, 7 }, .{ 21, 7 } });
                c.path(&.{ .{ 4, 7 }, .{ 3, 7 }, .{ 3, 22 }, .{ 16, 22 }, .{ 16, 21 } });
            },
            .file, .new_file => {
                c.path(&.{ .{ 5, 5 }, .{ 5.5, 3.5 }, .{ 7, 3 }, .{ 14, 3 }, .{ 19, 8 }, .{ 19, 19 }, .{ 18.5, 20.5 }, .{ 17, 21 }, .{ 7, 21 }, .{ 5.5, 20.5 }, .{ 5, 19 }, .{ 5, 5 } });
                c.path(&.{ .{ 14, 3 }, .{ 14, 8 }, .{ 19, 8 } });
                if (icon == .new_file) {
                    c.stroke(9, 14, 15, 14);
                    c.stroke(12, 11, 12, 17);
                } else {
                    c.stroke(9, 12, 15, 12);
                    c.stroke(9, 16, 13, 16);
                }
            },
            .folder, .folder_open, .open => {
                c.path(&.{ .{ 4.5, 19.5 }, .{ 3, 19 }, .{ 2.5, 17.5 }, .{ 2.5, 6 }, .{ 3, 4.5 }, .{ 4.5, 4 }, .{ 9, 4 }, .{ 11.5, 6.5 } });
                if (icon == .folder) {
                    c.path(&.{ .{ 11.5, 6.5 }, .{ 19.5, 6.5 }, .{ 21, 7 }, .{ 21.5, 8.5 }, .{ 21.5, 17.5 }, .{ 21, 19 }, .{ 19.5, 19.5 }, .{ 4.5, 19.5 } });
                } else {
                    c.path(&.{ .{ 11.5, 6.5 }, .{ 17.5, 6.5 }, .{ 19, 7 }, .{ 19.5, 8.5 }, .{ 19.5, 11 } });
                    c.path(&.{ .{ 3.5, 19 }, .{ 6, 12 }, .{ 7, 11 }, .{ 22, 11 }, .{ 19.5, 18.5 }, .{ 18.5, 19.5 }, .{ 4.5, 19.5 } });
                }
            },
            .search => {
                c.ring(10, 10, 7.2);
                c.stroke(15.5, 15.5, 21, 21);
            },
            .log => {
                c.frame();
                c.stroke(7, 8, 17, 8);
                c.stroke(7, 12, 14, 12);
                c.stroke(7, 16, 11, 16);
            },
            .outline => {
                c.stroke(3.5, 2.5, 3.5, 21.5);
                for ([_]f32{ 6.3, 17.7 }) |y| {
                    c.stroke(3.5, y, 8, y);
                    c.roundedBox(8, y - 3.7, 12.5, 7.4, 1.4);
                }
            },
            .bookmark, .flag => {
                const p = [_]Point{ .{ 5.5, 21 }, .{ 5.5, 5 }, .{ 6, 3.5 }, .{ 7.5, 3 }, .{ 16.5, 3 }, .{ 18, 3.5 }, .{ 18.5, 5 }, .{ 18.5, 21 }, .{ 12, 16.5 }, .{ 5.5, 21 } };
                if (icon == .flag) c.fill(&p) else c.path(&p);
            },
            .bell => {
                c.stroke(12, 2, 12, 4);
                c.path(&.{ .{ 4, 17 }, .{ 5.7, 14 }, .{ 6, 10 }, .{ 6.5, 7.5 }, .{ 7.8, 5.6 }, .{ 9.7, 4.4 }, .{ 12, 4 }, .{ 14.3, 4.4 }, .{ 16.2, 5.6 }, .{ 17.5, 7.5 }, .{ 18, 10 }, .{ 18.3, 14 }, .{ 20, 17 }, .{ 4, 17 } });
                c.path(&.{ .{ 9.5, 20 }, .{ 10.5, 21.2 }, .{ 12, 21.6 }, .{ 13.5, 21.2 }, .{ 14.5, 20 } });
            },
            .database => {
                c.stroke(4, 6, 4, 18);
                c.stroke(20, 6, 20, 18);
                c.path(&.{ .{ 4, 6 }, .{ 5.5, 4.3 }, .{ 8.5, 3.3 }, .{ 12, 3 }, .{ 15.5, 3.3 }, .{ 18.5, 4.3 }, .{ 20, 6 } });
                for ([_]f32{ 6, 12, 18 }) |y| {
                    c.path(&.{ .{ 4, y }, .{ 5.5, y + 1.7 }, .{ 8.5, y + 2.7 }, .{ 12, y + 3 }, .{ 15.5, y + 2.7 }, .{ 18.5, y + 1.7 }, .{ 20, y } });
                }
            },
            .server => {
                for ([_]f32{ 6.5, 17.5 }) |y| {
                    c.roundedBox(2.5, y - 3.5, 19, 7, 1.6);
                    c.ring(7, y, 0.35);
                    c.stroke(13, y, 17.5, y);
                }
            },
            .application => {
                c.frame();
                for ([_]f32{ 7, 11, 15 }) |x| c.ring(x, 8, 0.3);
            },
            .terminal => {
                c.frame();
                c.path(&.{ .{ 7, 7.5 }, .{ 10.5, 11 }, .{ 7, 14.5 } });
                c.stroke(11.8, 16, 17, 16);
            },
            .tools => {
                c.path(&.{ .{ 10, 11 }, .{ 9.5, 8.5 }, .{ 10, 6 }, .{ 11.5, 4 }, .{ 13.5, 3 }, .{ 16, 2.5 }, .{ 13, 6.5 }, .{ 17.5, 11 }, .{ 21.5, 8 }, .{ 21, 10.5 }, .{ 20, 12.5 }, .{ 18, 14 }, .{ 15.5, 14.5 }, .{ 13, 14 }, .{ 6.5, 20.5 }, .{ 5, 21 }, .{ 3.5, 20.5 }, .{ 3, 19 }, .{ 3.5, 17.5 }, .{ 10, 11 } });
            },
            .hammer => {
                c.path(&.{ .{ 2.5, 9.5 }, .{ 3.5, 7 }, .{ 5.5, 5 }, .{ 8, 3.5 }, .{ 10.5, 3 }, .{ 15, 3 }, .{ 16.5, 4.5 }, .{ 18, 4.5 }, .{ 19, 3 }, .{ 21.5, 3 }, .{ 21.5, 9.5 }, .{ 19, 9.5 }, .{ 18, 8 }, .{ 16.5, 8 }, .{ 15, 9.5 }, .{ 9, 9.5 }, .{ 8, 8 }, .{ 5.5, 8 }, .{ 2.5, 9.5 } });
                c.path(&.{ .{ 10, 9.5 }, .{ 10, 20 }, .{ 11, 21 }, .{ 13, 21 }, .{ 14, 20 }, .{ 14, 9.5 } });
            },
            .flask => {
                c.stroke(8, 3, 16, 3);
                c.path(&.{ .{ 9.5, 3 }, .{ 9.5, 9 }, .{ 3.5, 18 }, .{ 3.4, 19.5 }, .{ 4, 20.5 }, .{ 5, 21 }, .{ 19, 21 }, .{ 20, 20.5 }, .{ 20.6, 19.5 }, .{ 20.5, 18 }, .{ 14.5, 9 }, .{ 14.5, 3 } });
                c.path(&.{ .{ 6, 14.5 }, .{ 9, 14 }, .{ 15, 15.5 }, .{ 18, 15 } });
            },
            .sliders => {
                c.stroke(7, 3, 7, 13);
                c.ring(7, 15.5, 2.5);
                c.stroke(7, 18, 7, 21);
                c.stroke(17, 3, 17, 6);
                c.ring(17, 8.5, 2.5);
                c.stroke(17, 11, 17, 21);
            },
            .settings => {
                c.ring(12, 12, 3.25);
                var p: [33]Point = undefined;
                for (&p, 0..) |*point, i| {
                    const a = (@as(f32, @floatFromInt(i)) - 0.5) * std.math.pi / 16;
                    const r: f32 = if (i % 4 < 2) 10 else 7.7;
                    point.* = .{ 12 + r * @cos(a), 12 + r * @sin(a) };
                }
                c.path(&p);
            },
            .eye => {
                c.path(&.{ .{ 2, 12 }, .{ 5, 8 }, .{ 9, 6 }, .{ 15, 6 }, .{ 19, 8 }, .{ 22, 12 }, .{ 19, 16 }, .{ 15, 18 }, .{ 9, 18 }, .{ 5, 16 }, .{ 2, 12 } });
                c.ring(12, 12, 3);
            },
            .focus => {
                c.path(&.{ .{ 3, 9 }, .{ 3, 3 }, .{ 9, 3 } });
                c.path(&.{ .{ 15, 3 }, .{ 21, 3 }, .{ 21, 9 } });
                c.path(&.{ .{ 21, 15 }, .{ 21, 21 }, .{ 15, 21 } });
                c.path(&.{ .{ 9, 21 }, .{ 3, 21 }, .{ 3, 15 } });
            },
            .image => {
                c.frame();
                c.path(&.{ .{ 3, 19 }, .{ 8, 14 }, .{ 11, 17 }, .{ 16, 11 }, .{ 21.5, 16.5 } });
                c.dot(8, 9);
            },
            .palette => {
                c.arc(.{ 12, 12 }, 9.5, 90, 360);
                c.arc(.{ 18, 12 }, 3.5, 0, 90);
                c.path(&.{ .{ 18, 15.5 }, .{ 15, 15.5 }, .{ 13.7, 16 }, .{ 13.2, 17.2 }, .{ 14, 19 }, .{ 13.8, 20.3 }, .{ 13, 21.2 }, .{ 12, 21.5 } });
                c.dot(7, 11);
                c.dot(11.5, 7);
                c.dot(16.5, 9);
            },
            .sun => {
                c.ring(12, 12, 4.4);
                for (0..8) |i| {
                    const a = @as(f32, @floatFromInt(i)) * std.math.pi / 4;
                    c.stroke(12 + 7.5 * @cos(a), 12 + 7.5 * @sin(a), 12 + 10 * @cos(a), 12 + 10 * @sin(a));
                }
            },
            .moon => c.path(&.{ .{ 20, 16 }, .{ 16, 16 }, .{ 12, 14 }, .{ 10, 11 }, .{ 9, 7 }, .{ 10, 3 }, .{ 6, 5 }, .{ 3, 9 }, .{ 3, 14 }, .{ 5, 18 }, .{ 9, 21 }, .{ 15, 21 }, .{ 18, 19 }, .{ 20, 16 } }),
            .rain => c.path(&.{ .{ 12, 2 }, .{ 6, 10 }, .{ 5, 14 }, .{ 6, 18 }, .{ 9, 21 }, .{ 15, 21 }, .{ 18, 18 }, .{ 19, 14 }, .{ 18, 10 }, .{ 12, 2 } }),
            .left => c.path(&.{ .{ 15, 5 }, .{ 8, 12 }, .{ 15, 19 } }),
            .right => c.path(&.{ .{ 9, 5 }, .{ 16, 12 }, .{ 9, 19 } }),
            .back => {
                c.path(&.{ .{ 11, 5 }, .{ 4, 12 }, .{ 11, 19 } });
                c.stroke(4, 12, 20, 12);
            },
            .forward => {
                c.path(&.{ .{ 13, 5 }, .{ 20, 12 }, .{ 13, 19 } });
                c.stroke(4, 12, 20, 12);
            },
            .enter => {
                c.path(&.{ .{ 9, 10 }, .{ 4, 15 }, .{ 9, 20 } });
                c.path(&.{ .{ 4, 15 }, .{ 17, 15 }, .{ 19, 14 }, .{ 20, 12 }, .{ 20, 5 } });
            },
            .down => c.path(&.{ .{ 5, 9 }, .{ 12, 16 }, .{ 19, 9 } }),
            .up => c.path(&.{ .{ 5, 15 }, .{ 12, 8 }, .{ 19, 15 } }),
            .close => {
                c.stroke(5, 5, 19, 19);
                c.stroke(19, 5, 5, 19);
            },
            .minimize => c.stroke(4, 12, 20, 12),
            .maximize => c.roundedBox(4, 4, 16, 16, 1.5),
            .restore => {
                c.roundedBox(4, 8, 12, 12, 1.5);
                c.path(&.{ .{ 8, 8 }, .{ 8, 5 }, .{ 9, 4 }, .{ 19, 4 }, .{ 20, 5 }, .{ 20, 15 }, .{ 19, 16 }, .{ 16, 16 } });
            },
            .plus => {
                c.stroke(4, 12, 20, 12);
                c.stroke(12, 4, 12, 20);
            },
            .save => {
                c.path(&.{ .{ 3, 5 }, .{ 3.5, 3.5 }, .{ 5, 3 }, .{ 17, 3 }, .{ 21, 7 }, .{ 21, 19 }, .{ 20.5, 20.5 }, .{ 19, 21 }, .{ 5, 21 }, .{ 3.5, 20.5 }, .{ 3, 19 }, .{ 3, 5 } });
                c.path(&.{ .{ 7, 3 }, .{ 7, 9 }, .{ 16, 9 }, .{ 16, 3 } });
                c.path(&.{ .{ 7, 21 }, .{ 7, 14 }, .{ 17, 14 }, .{ 17, 21 } });
            },
            .check => c.path(&.{ .{ 4, 12 }, .{ 9.5, 17.5 }, .{ 20, 6.5 } }),
            .check_circle => {
                c.ring(12, 12, 9.5);
                c.path(&.{ .{ 7.5, 12 }, .{ 11, 15.5 }, .{ 17, 9 } });
            },
            .info, .error_circle, .warning => {
                if (icon == .warning) c.path(&.{ .{ 12, 2 }, .{ 1.5, 21 }, .{ 22.5, 21 }, .{ 12, 2 } }) else c.ring(12, 12, 9.5);
                if (icon == .info) {
                    c.dot(12, 8);
                    c.stroke(12, 12, 12, 17);
                } else if (icon == .warning) {
                    c.stroke(12, 9, 12, 13);
                    c.dot(12, 17);
                } else {
                    c.stroke(8.5, 8.5, 15.5, 15.5);
                    c.stroke(15.5, 8.5, 8.5, 15.5);
                }
            },
            .collapse, .copy => {
                c.roundedBox(3, 8, 13, 13, 1.5);
                c.path(&.{ .{ 8, 8 }, .{ 8, 4 }, .{ 9, 3 }, .{ 20, 3 }, .{ 21, 4 }, .{ 21, 15 }, .{ 20, 16 }, .{ 16, 16 } });
                if (icon == .collapse) c.stroke(7, 14.5, 12, 14.5);
            },
            .refresh => {
                c.arc(.{ 12, 12 }, 8.5, 204, 342);
                c.arc(.{ 12, 12 }, 8.5, 24, 162);
                c.path(&.{ .{ 20, 3.5 }, .{ 20, 9.5 }, .{ 14, 9.5 } });
                c.path(&.{ .{ 4, 20.5 }, .{ 4, 14.5 }, .{ 10, 14.5 } });
            },
            .more => {
                c.dot(5, 12);
                c.dot(12, 12);
                c.dot(19, 12);
            },
            .dots => {
                c.dot(12, 5);
                c.dot(12, 12);
                c.dot(12, 19);
            },
            .pin => {
                c.path(&.{ .{ 8, 3 }, .{ 16, 3 }, .{ 16, 10 }, .{ 20, 14 }, .{ 4, 14 }, .{ 8, 10 }, .{ 8, 3 } });
                c.stroke(12, 14, 12, 21);
            },
            .play => c.fill(&.{ .{ 5, 2 }, .{ 21, 12 }, .{ 5, 22 } }),
            .play_outline => c.path(&.{ .{ 5.5, 3 }, .{ 20.5, 12 }, .{ 5.5, 21 }, .{ 5.5, 3 } }),
            .stop => c.fill(&.{ .{ 5, 5 }, .{ 19, 5 }, .{ 19, 19 }, .{ 5, 19 } }),
            .sidebar, .panel, .map => {
                c.frame();
                if (icon == .sidebar) c.stroke(8, 3.5, 8, 20.5) else if (icon == .panel) c.stroke(2.5, 15, 21.5, 15) else c.stroke(16, 3.5, 16, 20.5);
            },
            .command => {
                for ([_]f32{ 8, 16 }) |p| {
                    c.stroke(5, p, 19, p);
                    c.stroke(p, 5, p, 19);
                }
                // The four open loops flow into the crossbars.
                for ([_]f32{ -1, 1 }) |sx| for ([_]f32{ -1, 1 }) |sy| {
                    var last = Point{ 12 + 4 * sx, 12 + 7 * sy };
                    for (1..13) |i| {
                        const a = @as(f32, @floatFromInt(i)) * std.math.pi / 8;
                        const next = Point{ 12 + (7 - 3 * @cos(a)) * sx, 12 + (7 + 3 * @sin(a)) * sy };
                        c.stroke(last[0], last[1], next[0], next[1]);
                        last = next;
                    }
                };
            },
            .crosshair => {
                c.ring(12, 12, 7.5);
                c.stroke(12, 2, 12, 7);
                c.stroke(12, 17, 12, 22);
                c.stroke(2, 12, 7, 12);
                c.stroke(17, 12, 22, 12);
            },
            .undo => {
                c.path(&.{ .{ 9, 4 }, .{ 3, 10 }, .{ 9, 16 } });
                c.stroke(3, 10, 13, 10);
                c.arc(.{ 13, 18 }, 8, 270, 360);
            },
            .menu => {
                inline for (0..3) |i| c.stroke(3, 6 + i * 6, 21, 6 + i * 6);
            },
            .pulse => c.path(&.{ .{ 2, 13 }, .{ 6, 13 }, .{ 9, 4 }, .{ 14, 20 }, .{ 17, 10 }, .{ 19, 13 }, .{ 22, 13 } }),
            .pause => {
                c.roundedBox(6, 4, 3, 16, 1);
                c.roundedBox(15, 4, 3, 16, 1);
            },
            .debug => {
                c.stroke(7.5, 2.5, 10, 5);
                c.stroke(16.5, 2.5, 14, 5);
                c.arc(.{ 12, 8 }, 3.5, 180, 360);
                c.path(&.{ .{ 7, 16 }, .{ 7, 8.5 }, .{ 17, 8.5 }, .{ 17, 16 } });
                c.arc(.{ 12, 16 }, 5, 0, 180);
                c.stroke(12, 13, 12, 21);
                for ([_]f32{ -1, 1 }) |side| {
                    const x = 12 + side * 5;
                    c.stroke(x, 10, x + side * 3.5, 6.5);
                    c.stroke(x, 14, x + side * 4.5, 14);
                    c.stroke(x, 17.5, x + side * 3, 20.5);
                }
            },
            .instructions => {
                c.fill(&.{ .{ 2, 8 }, .{ 8, 12 }, .{ 2, 16 } });
                c.stroke(10, 5, 20, 5);
                c.stroke(10, 12, 18, 12);
                c.stroke(10, 19, 21, 19);
            },
            .step_over => {
                c.arc(.{ 12, 14 }, 9, 180, 350);
                c.path(&.{ .{ 15, 13 }, .{ 21, 13 }, .{ 21, 7 } });
                c.dot(12, 18);
            },
            .step_into => {
                c.stroke(12, 3, 12, 13.5);
                c.path(&.{ .{ 6, 8 }, .{ 12, 14 }, .{ 18, 8 } });
                c.dot(12, 19.5);
            },
            .step_out => {
                c.stroke(12, 3, 12, 14);
                c.path(&.{ .{ 6, 9 }, .{ 12, 3 }, .{ 18, 9 } });
                c.dot(12, 19.5);
            },
            .memory => {
                c.roundedBox(2.5, 5, 19, 12, 1.5);
                for ([_]f32{ 7, 12, 17 }) |x| c.stroke(x, 9, x, 13);
                for ([_]f32{ 5, 9.5, 14.5, 19 }) |x| c.stroke(x, 17, x, 20);
            },
            .redo => {
                c.path(&.{ .{ 15, 4 }, .{ 21, 10 }, .{ 15, 16 } });
                c.stroke(21, 10, 11, 10);
                c.arc(.{ 11, 18 }, 8, 180, 270);
            },
            .star => c.fill(&.{ .{ 12, 0 }, .{ 15, 9 }, .{ 23, 12 }, .{ 15, 15 }, .{ 12, 24 }, .{ 9, 15 }, .{ 1, 12 }, .{ 9, 9 } }),
            .chevrons => {
                c.path(&.{ .{ 6, 9 }, .{ 12, 3 }, .{ 18, 9 } });
                c.path(&.{ .{ 6, 15 }, .{ 12, 21 }, .{ 18, 15 } });
            },
            .function => {
                c.path(&.{ .{ 18, 4 }, .{ 15, 3 }, .{ 13, 4 }, .{ 11, 8 }, .{ 9, 18 }, .{ 7, 21 }, .{ 4, 20 } });
                c.stroke(6, 11, 16, 11);
            },
            .variable => {
                c.path(&.{ .{ 7, 8 }, .{ 10, 17 }, .{ 15, 8 } });
                c.stroke(5, 4, 3, 20);
                c.stroke(21, 4, 19, 20);
            },
            .hash => {
                c.stroke(9, 3, 6, 21);
                c.stroke(18, 3, 15, 21);
                c.stroke(3, 9, 21, 9);
                c.stroke(3, 15, 21, 15);
            },
            .lock => {
                c.roundedBox(5, 10, 14, 11, 2);
                c.stroke(8, 10, 8, 7);
                c.arc(.{ 12, 7 }, 4, 180, 360);
                c.stroke(16, 7, 16, 10);
            },
            .branch => {
                c.ring(6, 5, 2.5);
                c.ring(6, 19, 2.5);
                c.ring(18, 5, 2.5);
                c.stroke(6, 7.5, 6, 16.5);
                c.arc(.{ 10.5, 16.5 }, 4.5, 180, 270);
                c.stroke(10.5, 12, 13.5, 12);
                c.arc(.{ 13.5, 7.5 }, 4.5, 0, 90);
            },
            // New icons must provide their own path at compile time.
            inline else => |tag| @field(@import("icons/paths.zig"), @tagName(tag))(c),
        }
    }
};

pub fn rasterize(allocator: std.mem.Allocator, kind: Icon, width: u32) ![]u8 {
    // Monochrome badges use the theme's foreground for contrast.
    if (kind == .markdown) return bitmap.render(allocator, @embedFile("languages/markdown.bgra"), width, false);
    if (kind == .rust) return bitmap.render(allocator, @embedFile("languages/rust.bgra"), width, false);
    if (kind.artwork()) |source| return bitmap.render(allocator, source, width, false);
    const pixels = try allocator.alloc(u8, width * width);
    @memset(pixels, 0);
    if (width == 0) return pixels;
    const scale = @as(f32, @floatFromInt(width)) / 24;
    // Give small monochrome controls a one-pixel minimum. Keep file-type
    // badges at their original weight alongside the embedded artwork.
    const weight: f32 = switch (kind) {
        .shell, .assembly, .csv => 1.7,
        else => @max(1.8, 1 / scale),
    };
    const canvas: Canvas = .{ .pixels = pixels, .width = width, .scale = scale, .weight = weight };
    canvas.paint(kind);
    return pixels;
}

test "outlined run button stays hollow at small sizes, separate from the execution marker" {
    const t = std.testing;
    for ([_]u32{ 12, 14, 16, 20, 24, 32 }) |width| {
        const outline = try rasterize(t.allocator, .play_outline, width);
        defer t.allocator.free(outline);
        const marker = try rasterize(t.allocator, .play, width);
        defer t.allocator.free(marker);
        const middle = (width / 2) * width + width / 2;
        try t.expectEqual(0, outline[middle]);
        try t.expectEqual(255, marker[middle]);
        try t.expect(std.mem.max(u8, outline[middle - width / 2 .. middle]) > 100);
        try t.expect(std.mem.max(u8, outline[middle .. middle + width / 2]) > 100);
    }
}

test "small toolbar silhouettes have distinct details independent of tint" {
    const t = std.testing;
    for ([_]u32{ 12, 16, 20 }) |width| {
        for ([_][2]Icon{
            .{ .clear_list, .collapse },         .{ .file_list, .outline },               .{ .folder_add, .new_project },
            .{ .fold_all, .unfold_all },         .{ .function, .definition },             .{ .class_type, .interface_type },
            .{ .basic_block, .flow_branch },     .{ .entry_point, .return_flow },         .{ .thread, .branch },
            .{ .binary_file, .memory },          .{ .record_layout, .memory },            .{ .symbol_table, .function },
            .{ .visualization, .node_graph },    .{ .library, .cube },                    .{ .executable_file, .application },
            .{ .import_symbol, .export_symbol }, .{ .section_layout, .program_segments }, .{ .data_directories, .section_layout },
            .{ .file_details, .sliders_h },      .{ .word_wrap, .code },                  .{ .file_start, .entry_point },
            .{ .outline, .tree },                .{ .terminal, .log },                    .{ .hammer, .tools },
            .{ .image, .palette },               .{ .application, .terminal },            .{ .sliders, .sliders_h },
        }) |pair| {
            const first = try rasterize(t.allocator, pair[0], width);
            defer t.allocator.free(first);
            const second = try rasterize(t.allocator, pair[1], width);
            defer t.allocator.free(second);
            var distinct: usize = 0;
            for (first, second) |a, b| {
                if (@max(a, b) - @min(a, b) >= 64) distinct += 1;
            }
            try t.expect(distinct >= width / 2);
        }
        // The build hammer's stem stays vertical and centered in its lower half.
        const hammer = try rasterize(t.allocator, .hammer, width);
        defer t.allocator.free(hammer);
        for (width / 2..width * 4 / 5) |y| {
            const row = hammer[y * width ..][0..width];
            try t.expect(std.mem.max(u8, row[0 .. width / 4]) == 0 and std.mem.max(u8, row[3 * width / 4 ..]) == 0);
            try t.expect(std.mem.max(u8, row[0 .. width / 2]) > 100 and std.mem.max(u8, row[width / 2 ..]) > 100);
        }
    }
}

test "language artwork keeps its own colors, opacity and aspect at icon sizes" {
    const t = std.testing;
    for ([_]Icon{ .c, .cpp, .zig, .python, .java, .toml, .json, .html, .css, .cmake, .xml, .yaml, .go, .csharp, .powershell, .typescript, .gradle, .maven, .mlir, .mir, .llvm_ir }) |kind| {
        for ([_]u32{ 12, 17, 32, 96 }) |width| {
            const mask = try rasterize(t.allocator, kind, width);
            defer t.allocator.free(mask);
            const rgba = try bitmap.render(t.allocator, kind.artwork().?, width, true);
            defer t.allocator.free(rgba);
            var solid: usize = 0;
            var chroma = false;
            const step = width + 1;
            for (0..width) |y| {
                const row = rgba[y * 4 * step ..][0 .. 4 * step];
                try t.expectEqualSlices(u8, mask[y * width ..][0..width], row[0..width]);
                for (0..width) |x| {
                    if (row[x] > 120) solid += 1;
                    if (row[x] > 120 and row[x + step] != row[x + 3 * step]) chroma = true;
                }
                for (1..5) |plane| try t.expectEqual(0, row[plane * step - 1]);
            }
            if (kind != .json and kind != .toml) try t.expect(chroma);
            const divisor: usize = if (kind == .xml) 16 else 12;
            try t.expect(solid > width * width / divisor);
        }
    }
    for ([_]Icon{ .markdown, .assembly, .rust, .shell, .csv }) |kind| {
        const mask = try rasterize(t.allocator, kind, 16);
        defer t.allocator.free(mask);
        try t.expect(std.mem.max(u8, mask) > 120);
    }
}
