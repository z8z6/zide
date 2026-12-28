//! Gradle Kotlin and Groovy DSL support, without project evaluation.
const std = @import("std");
const m = @import("model.zig");
const Indent = @import("indent.zig");
const Allocator = std.mem.Allocator;
const Span = m.Span;
const eq = std.mem.eql;

const blocks = "plugins repositories dependencies dependencyManagement buildscript configurations tasks sourceSets subprojects allprojects java kotlin android publishing application pluginManagement dependencyResolutionManagement";
const commands = "id alias version group description api implementation testImplementation compileOnly runtimeOnly testRuntimeOnly annotationProcessor classpath platform project include includeBuild apply from mavenCentral google mavenLocal maven url files fileTree dependsOn doFirst doLast";
const tasks = "create register named withType configureEach getByName findByName matching whenTaskAdded";

const configurations = "api implementation testImplementation compileOnly compileOnlyApi runtimeOnly testRuntimeOnly annotationProcessor classpath kapt ksp";
const task_commands = "dependsOn finalizedBy mustRunAfter shouldRunAfter named getByName findByName";
const saved_task = "Task";
const user_variable = "Gradle variable";

fn member(names: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, names, ' ');
    while (it.next()) |name| if (eq(u8, name, word)) return true;
    return false;
}
fn skipSpace(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and std.ascii.isWhitespace(text[i])) i += 1;
    return i;
}

/// A static Gradle project path such as :lib:core becomes one candidate
/// under the workspace root. Dynamic names and filesystem paths are ignored.
pub fn projectFile(a: Allocator, value: []const u8, kts: bool) !?[]const u8 {
    const path = std.mem.trimStart(u8, value, ":");
    if (path.len > 1024) return null;
    const basename = if (kts) "build.gradle.kts" else "build.gradle";
    if (path.len == 0) return basename;
    var parts = std.mem.splitScalar(u8, path, ':');
    while (parts.next()) |part| {
        if (part.len == 0 or eq(u8, part, ".") or eq(u8, part, "..")) return null;
        for (part) |ch| if (!m.wordByte(ch, ".-")) return null;
    }
    const dirs = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, dirs, ':', '/');
    return try std.mem.concat(a, u8, &.{ dirs, "/", basename });
}

const Parser = struct {
    a: Allocator,
    text: []const u8,
    index: *m.Index,
    kotlin: bool,
    layout: ?*Indent = null,
    i: usize = 0,
    last: []const u8 = "",
    before: []const u8 = "",
    groups: [192]Group = undefined,
    depth: usize = 0,
    definitions: std.StringHashMapUnmanaged(void) = .empty,

    const Group = struct {
        start: usize,
        closer: u8,
        call: []const u8,
    };

    fn warn(p: *Parser, start: usize, message: []const u8) !void {
        if (p.layout) |layout| layout.discard = true;
        try p.index.diagnose(p.a, .{ .span = .{ .start = start, .end = @min(start + 1, p.text.len) }, .message = message });
    }
    fn id(p: *Parser, label: []const u8, task: bool) ![]const u8 {
        return if (task) std.mem.concat(p.a, u8, &.{ "task:", label }) else label;
    }
    fn symbol(p: *Parser, label: []const u8, task: bool, detail: []const u8, kind: u8) !void {
        if (label.len == 0 or label.len > 256) return;
        const key = try p.id(label, task);
        const span = Span.of(p.text, label);
        if ((try p.definitions.getOrPut(p.a, key)).found_existing) return p.index.refer(p.a, .{ .span = span, .key = key });
        try p.index.declare(p.a, .{ .span = span, .key = key, .name = label, .detail = detail, .kind = kind });
    }

    fn value(p: *Parser, s: []const u8) !void {
        if (s.len == 0 or s.len > 4096 or std.mem.findAny(u8, s, "\r\n") != null) return;
        const span = Span.of(p.text, s);
        const call = if (p.depth != 0 and p.groups[p.depth - 1].closer == ')') p.groups[p.depth - 1].call else p.last;
        if (eq(u8, call, "project") or eq(u8, call, "include")) {
            if (std.mem.findAny(u8, s, "$/\\") != null) return;
            const file = if (s[0] == ':') s else try std.mem.concat(p.a, u8, &.{ ":", s });
            try p.index.refer(p.a, .{ .span = span, .file = file, .key = "", .detail = "Gradle project" });
        } else if (eq(u8, call, "from") or eq(u8, p.last, "from")) {
            if (std.mem.endsWith(u8, s, ".gradle") or std.mem.endsWith(u8, s, ".gradle.kts"))
                try p.index.refer(p.a, .{ .span = span, .file = s, .key = "", .detail = "Applied build script" });
        } else if (member("register create task", call)) {
            try p.symbol(s, true, saved_task, 12);
        } else if (member(task_commands, call) or eq(u8, p.last, "tasks")) {
            try p.index.refer(p.a, .{ .span = span, .key = try p.id(s, true), .detail = "Task reference" });
        } else if (eq(u8, call, "id")) {
            try p.symbol(s, false, "Gradle plugin", 2);
        } else if (member(configurations, call)) {
            const first = std.mem.findScalar(u8, s, ':') orelse return;
            const second = std.mem.findScalarPos(u8, s, first + 1, ':') orelse s.len;
            if (first == 0 or second <= first + 1) return;
            const label = s[0..second];
            try p.symbol(label, false, call, 4);
        }
    }
    fn string(p: *Parser) !void {
        const start = p.i;
        const quote = p.text[p.i];
        const width: usize = if (p.i + 2 < p.text.len and p.text[p.i + 1] == quote and p.text[p.i + 2] == quote) 3 else 1;
        const delimiter = p.text[p.i..][0..width];
        p.i += width;
        const left = p.i;
        while (p.i < p.text.len) {
            if (std.mem.startsWith(u8, p.text[p.i..], delimiter)) {
                try p.value(p.text[left..p.i]);
                p.i += width;
                return;
            }
            if (p.text[p.i] == '\n' and width == 1) break;
            if (p.text[p.i] == '\\' and !(p.kotlin and width == 3)) {
                p.i = @min(p.text.len, p.i + 2);
            } else if (quote == '"' and p.text[p.i] == '$') {
                p.i += 1;
                if (p.i < p.text.len and p.text[p.i] == '{') p.i += 1;
                const id_start = p.i;
                while (p.i < p.text.len and m.wordByte(p.text[p.i], "")) p.i += 1;
                if (p.i > id_start) try p.index.refer(p.a, .{ .span = .{ .start = id_start, .end = p.i }, .key = p.text[id_start..p.i], .detail = user_variable });
            } else p.i += 1;
        }
        try p.warn(start, "Unterminated Gradle string");
    }
    fn word(p: *Parser) !void {
        const first = p.i;
        while (p.i < p.text.len and m.wordByte(p.text[p.i], "")) p.i += 1;
        const name = p.text[first..p.i];
        const last = p.last;
        const before = p.before;
        p.before = last;
        p.last = name;
        if (name.len > 256 or std.ascii.isDigit(name[0])) return;
        const tail = p.text[skipSpace(p.text, p.i)..];
        if (eq(u8, last, "task")) {
            try p.symbol(name, true, saved_task, 12);
        } else if (member("val var def fun", last) or (eq(u8, last, "ext") and std.mem.startsWith(u8, tail, "="))) {
            const task = std.mem.startsWith(u8, tail, "by tasks.registering") or std.mem.startsWith(u8, tail, "by tasks.creating");
            const function = eq(u8, last, "fun") or (eq(u8, last, "def") and std.mem.startsWith(u8, tail, "("));
            try p.symbol(name, task, if (task) saved_task else if (function) "Gradle function" else user_variable, if (task or function) 12 else 13);
        } else if (std.mem.startsWith(u8, tail, "{") and member(blocks, name)) {
            try p.index.declare(p.a, .{ .name = name, .key = try std.fmt.allocPrint(p.a, "block:{d}", .{first}), .kind = 3, .span = Span.of(p.text, name), .detail = "Gradle block" });
        } else if (member("version group description", name) and std.mem.startsWith(u8, tail, "=")) {
            try p.symbol(name, false, "Project property", 7);
        } else {
            const task = member(task_commands, last) or (eq(u8, last, "tasks") and !member(tasks, name));
            const help: []const u8 = if (member(configurations, name)) "Dependency configuration" else if (member(commands, name) or member(tasks, name)) "Gradle DSL" else "";
            try p.index.refer(p.a, .{ .span = Span.of(p.text, name), .key = try p.id(name, task), .detail = help });
            // Skip the type arguments in tasks.register<Copy>("name").
            if (member("register named create withType", name) and (eq(u8, last, "tasks") or eq(u8, before, "tasks")) and std.mem.startsWith(u8, tail, "<")) {
                const close = std.mem.findScalar(u8, tail[0..@min(tail.len, 256)], '>') orelse return;
                p.i = skipSpace(p.text, p.i) + close + 1;
            }
        }
    }
    fn blockComment(p: *Parser) !void {
        const start = p.i;
        p.i += 2;
        var nesting: usize = 1;
        while (p.i < p.text.len) {
            if (std.mem.startsWith(u8, p.text[p.i..], "*/")) {
                p.i += 2;
                nesting -= 1;
                if (nesting == 0) return;
            } else if (p.kotlin and std.mem.startsWith(u8, p.text[p.i..], "/*")) {
                p.i += 2;
                nesting += 1;
            } else p.i += 1;
        }
        try p.warn(start, "Unterminated Gradle block comment");
    }
    fn scan(p: *Parser) !void {
        p.i = m.contentStart(p.text);
        var leading = true;
        var continuation = false;
        while (p.i < p.text.len) {
            if (p.index.symbols.items.len >= 16384 or p.index.links.items.len >= 65536) {
                if (p.layout) |layout| layout.discard = true;
                return;
            }
            const tail = p.text[p.i..];
            const c = tail[0];
            if (p.layout) |layout| {
                if (c == '\n') {
                    try layout.trailing(p.i);
                    const left = std.mem.trimEnd(u8, p.text[0..p.i], " \t\r");
                    continuation = left.len > 0 and std.mem.findScalar(u8, "=.+-?:\\|&", left[left.len - 1]) != null;
                    leading = true;
                } else if (leading and !std.ascii.isWhitespace(c)) {
                    const closing = std.mem.findScalar(u8, ")}]", c) != null;
                    if (closing or (!continuation and std.mem.findScalar(u8, ".?:+-", c) == null))
                        try layout.before(p.i, p.depth -| @as(usize, @intFromBool(closing)), false);
                    leading = false;
                }
            }
            if (std.mem.startsWith(u8, tail, "//")) {
                p.i = std.mem.findScalarPos(u8, p.text, p.i, '\n') orelse p.text.len;
            } else if (std.mem.startsWith(u8, tail, "/*")) {
                try p.blockComment();
            } else if (p.layout != null and !p.kotlin and c == '/') {
                // Groovy slashy and dollar-slashy strings can span lines and
                // contain arbitrary code-looking text. Do not guess.
                p.layout.?.discard = true;
                return;
            } else if (c == '"' or c == '\'') {
                try p.string();
            } else if (m.wordByte(c, "")) {
                try p.word();
            } else {
                switch (c) {
                    '(', '{', '[' => {
                        if (p.depth == p.groups.len) return p.warn(p.i, "Gradle nesting limit reached");
                        p.groups[p.depth] = .{ .start = p.i, .closer = if (c == '(') ')' else if (c == '{') '}' else ']', .call = p.last };
                        p.depth += 1;
                        if (c == '{') p.last = "";
                    },
                    ')', '}', ']' => {
                        if (p.depth == 0 or p.groups[p.depth - 1].closer != c) {
                            try p.warn(p.i, "Unexpected closing delimiter");
                        } else p.depth -= 1;
                        p.last = "";
                    },
                    '\n', ';' => p.last = "",
                    else => {},
                }
                p.i += 1;
            }
        }
        if (p.layout) |layout| try layout.trailing(p.text.len);
        if (p.depth > 0) try p.warn(p.groups[p.depth - 1].start, "Unclosed Gradle group");
    }
};

pub fn parse(a: Allocator, name: []const u8, text: []const u8, index: *m.Index) !void {
    var parser = Parser{ .a = a, .kotlin = std.ascii.endsWithIgnoreCase(name, ".kts"), .text = text, .index = index };
    try parser.scan();
}

pub fn format(layout: *Indent, name: []const u8) !void {
    var index = m.Index{};
    var parser = Parser{ .a = layout.a, .kotlin = std.ascii.endsWithIgnoreCase(name, ".kts"), .text = layout.lines.text, .index = &index, .layout = layout };
    try parser.scan();
}

pub fn complete(a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    const span = m.word(text, offset, "-");
    const prefix = text[span.start..offset];
    const before = std.mem.trimEnd(u8, text[0..span.start], " \t");
    if (std.mem.endsWith(u8, before, "tasks.")) return m.offerWords(a, out, span, prefix, tasks, 2, "Task container");
    const source = std.mem.trimEnd(u8, before, " \t('\"");
    const want_task = member(task_commands, m.word(source, source.len, "").slice(source));
    const variable = std.mem.endsWith(u8, before, "$") or std.mem.endsWith(u8, before, "${");
    for (index.symbols.items) |symbol| {
        if (want_task and !eq(u8, symbol.detail, saved_task)) continue;
        if (variable and symbol.kind != 13 and symbol.kind != 7) continue;
        if (std.ascii.startsWithIgnoreCase(symbol.name, prefix)) try out.add(a, .{ .span = span, .label = symbol.name, .detail = symbol.detail, .kind = if (symbol.kind == 12) 3 else 6 });
    }
    if (want_task) return;
    if (variable) return m.offerWords(a, out, span, prefix, "project rootProject version group buildDir rootDir", 6, "Gradle property");
    try m.offerWords(a, out, span, prefix, blocks, 9, "Gradle block");
    try m.offerWords(a, out, span, prefix, commands, 3, "Gradle DSL");
}

test "Gradle tasks, scoped dependencies, Kotlin generics and interpolated variables" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\// task phantom
        \\val libVersion = "2.1"
        \\dependencies { implementation("org.example:core:${libVersion}") }
        \\tasks.register<Copy>("hello") { }
        \\tasks.named("hello") { dependsOn("build") }
        \\val publishSite by tasks.registering
    ;
    var index = m.Index{};
    try parse(a, "build.gradle.kts", text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expect(index.find("task:phantom") == null);
    try t.expect(index.find("org.example:core") != null);
    try t.expect(index.find("task:publishSite") != null);
    const at = std.mem.findLast(u8, text, "hello").?;
    try t.expectEqualStrings("hello", index.find(index.linkAt(at).?.key).?.name);
    const prop = std.mem.findLast(u8, text, "libVersion").?;
    try t.expectEqualStrings("libVersion", index.find(index.linkAt(prop).?.key).?.name);
    var out = m.Completions{};
    try complete(a, text, at + 3, &index, &out);
    try t.expectEqual(1, out.items.items.len);
    try t.expectEqualStrings("hello", out.items.items[0].label);
    out = .{};
    try complete(a, "tasks.na", 8, &index, &out);
    try t.expectEqualStrings("named", out.items.items[0].label);
}

test "Gradle reports invalid delimiters and skips Groovy comments" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index = m.Index{};
    try parse(a, "build.gradle", "/* task bogus */\ntask verify { doLast { println 'test' }\n", &index);
    try t.expectEqual(1, index.diagnostics.items.len);
    try t.expect(index.find("task:verify") != null);
    try t.expectEqualStrings("lib/core/build.gradle.kts", (try projectFile(a, ":lib:core", true)).?);
    try t.expect(try projectFile(a, ":..:lib", false) == null);
}

test "Gradle formatting is idempotent, leaves multiline comments and strings intact, and handles CRLF" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "tasks.register(\"参考\") { \r\n" ++
        "doLast {\r\n" ++
        "val x = \"\"\"first\r\n  body\r\n end\"\"\"\r\n" ++
        "/* note\r\n Do not touch\r\n */\r\n" ++
        "println(x)\r\n}\r\n}";
    const opts = Indent.Options{ .tabSize = 2, .insertSpaces = true, .insertFinalNewline = true, .trimTrailingWhitespace = true };
    var layout = try Indent.init(a, try .init(a, text), opts);
    try format(&layout, "build.gradle.kts");
    const expected = "tasks.register(\"参考\") {\r\n" ++
        "  doLast {\r\n" ++
        "    val x = \"\"\"first\r\n  body\r\n end\"\"\"\r\n" ++
        "    /* note\r\n Do not touch\r\n */\r\n" ++
        "    println(x)\r\n  }\r\n}\r\n";
    try t.expectEqualStrings(expected, try layout.applyForTest());
    var again = try Indent.init(a, try .init(a, expected), opts);
    try format(&again, "build.gradle.kts");
    try t.expectEqual(0, (try again.finish()).len);
}

test "Gradle formatting refuses unclosed forms and ambiguous Groovy slashy strings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "plugins {\nid 'hello'", "task x {\nvalue = /literal\n  text/\n}" }) |text| {
        var layout = try Indent.init(a, try .init(a, text), .{});
        try format(&layout, "build.gradle");
        try t.expectEqual(0, (try layout.finish()).len);
    }
}
