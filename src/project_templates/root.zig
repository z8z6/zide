//! Built-in, offline project starters. The wizard and the writer use the
//! same ordered manifest. The first file is the document to open on success.
const std = @import("std");
const Str = []const u8;
const A = std.mem.Allocator;
const Io = std.Io;
pub const Kind = @import("../languages/registry.zig").Language;
pub const Group = enum { native, app, web };
pub const Framework = enum { react, vue, node };
pub const Variant = enum { javascript, typescript, gradle, maven };
pub const File = struct { path: Str, body: Str = "" };

const Choice = struct {
    id: ?Variant,
    files: []const File,
    command: Str,
};

pub const Template = struct {
    kind: Kind,
    group: Group,
    files: []const File,
    title: ?Str = null,
    command: Str = "",
    framework: ?Framework = null,
    selected: ?Variant = null,
    choices: []const Choice = &.{},

    pub fn label(self: Template) Str {
        return self.title orelse self.kind.label();
    }

    pub fn mainFile(self: Template) Str {
        return self.files[0].path;
    }

    pub fn variant(self: Template, id: Variant) Template {
        for (self.choices) |choice| if (choice.id == id) return self.select(choice);
        return self;
    }

    fn select(self: Template, choice: Choice) Template {
        var result = self;
        result.files = choice.files;
        result.command = choice.command;
        result.selected = choice.id;
        return result;
    }
};

const ChoiceSpec = struct {
    id: ?Variant = null,
    command: ?Str = null,
    ignore: []const Str = &.{},
};

const Spec = struct {
    kind: Kind,
    group: Group,
    command: Str = "",
    title: ?Str = null,
    framework: ?Framework = null,
    choices: []const ChoiceSpec = &.{.{}},
    files: []const struct { path: Str, from: ?Str = null, only: ?Variant = null },
    ignore: []const Str = &.{},
};

fn embed(comptime path: Str) Str {
    return @embedFile("files/" ++ path ++ ".in");
}

fn compileChoice(comptime spec: Spec, comptime config: ChoiceSpec) Choice {
    const files = comptime blk: {
        // A manifest edit must never allow a write outside the staging directory.
        @setEvalBranchQuota(100_000);
        const root = if (spec.framework) |framework| @tagName(framework) else @tagName(spec.kind);
        var items: [spec.files.len + 1]File = undefined;
        var n: usize = 0;
        for (spec.files) |file| {
            if (file.only != null and file.only != config.id) continue;
            var parts = std.mem.splitScalar(u8, file.path, '/');
            while (parts.next()) |part| validateName(part) catch @compileError("Invalid project file path: " ++ file.path);
            const source = file.from orelse root ++ "/" ++ file.path;
            items[n] = .{ .path = file.path, .body = embed(source) };
            n += 1;
        }
        if (n == 0) @compileError("Missing main file for " ++ root);
        var rules = embed("common/.gitignore");
        for (spec.ignore ++ config.ignore) |dir| rules = rules ++ embed(dir ++ "/.gitignore");
        items[n] = .{ .path = ".gitignore", .body = rules };
        break :blk items[0 .. n + 1].*;
    };
    return .{ .id = config.id, .files = &files, .command = config.command orelse spec.command };
}

fn entry(comptime spec: Spec) Template {
    const choices = comptime blk: {
        var result: [spec.choices.len]Choice = undefined;
        for (spec.choices, &result) |config, *choice| choice.* = compileChoice(spec, config);
        break :blk result;
    };
    return .{
        .kind = spec.kind,
        .group = spec.group,
        .title = spec.title,
        .framework = spec.framework,
        .choices = &choices,
        .files = choices[0].files,
        .command = choices[0].command,
        .selected = choices[0].id,
    };
}

pub const templates = blk: {
    const specs: []const Spec = @import("manifest.zon");
    var result: [specs.len]Template = undefined;
    for (specs, &result) |spec, *template| template.* = entry(spec);
    break :blk result;
};

/// Only languages with a standalone starter appear in the catalog.
pub fn get(kind: Kind) ?Template {
    for (templates) |template| if (template.kind == kind and template.framework == null) return template;
    return null;
}

pub fn validateName(name: Str) error{InvalidProjectName}!void {
    if (name.len == 0 or name[0] == ' ' or name[name.len - 1] == ' ' or name[name.len - 1] == '.') return error.InvalidProjectName;
    if (std.mem.findAny(u8, name, "\\/:*?\"<>|") != null) return error.InvalidProjectName;
    for (name) |ch| if (ch < 32) return error.InvalidProjectName;
    if (!std.unicode.utf8ValidateSlice(name)) return error.InvalidProjectName;
    const units = std.unicode.calcUtf16LeLen(name) catch return error.InvalidProjectName;
    if (units > 255) return error.InvalidProjectName;

    // The DOS device namespace also applies before an extension.
    const stem = std.mem.trimEnd(u8, name[0 .. std.mem.findScalar(u8, name, '.') orelse name.len], " ");
    for ([_]Str{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| {
        if (std.ascii.eqlIgnoreCase(stem, device)) return error.InvalidProjectName;
    }
    if (std.ascii.startsWithIgnoreCase(stem, "COM") or std.ascii.startsWithIgnoreCase(stem, "LPT")) {
        const number = stem[3..];
        if (number.len == 1 and std.ascii.isDigit(number[0])) return error.InvalidProjectName;
        for ([_]Str{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, number, digit)) return error.InvalidProjectName;
    }
}

/// Return the owned absolute path of the new project. Only a new child of
/// an existing directory is accepted, even if an existing child is empty.
pub fn create(a: A, io: Io, parent: Str, name: Str, kind: Kind) ![]u8 {
    const template = get(kind) orelse return error.UnsupportedProjectType;
    return @import("writer.zig").create(a, io, parent, name, template);
}

pub fn createSelected(a: A, io: Io, parent: Str, name: Str, index: usize, lang: Variant) ![]u8 {
    if (index >= templates.len) return error.UnsupportedProjectType;
    const template = templates[index].variant(lang);
    return @import("writer.zig").create(a, io, parent, name, template);
}

const test_cases = blk: {
    var count: usize = 0;
    for (templates) |template| count += template.choices.len;
    var cases: [count]struct { index: usize, template: Template } = undefined;
    var n: usize = 0;
    for (templates, 0..) |template, index| {
        for (template.choices) |choice| {
            cases[n] = .{ .index = index, .template = template.select(choice) };
            n += 1;
        }
    }
    break :blk cases;
};

test "project starter coverage, primary language and safe relative file manifests" {
    const t = std.testing;
    var seen: std.EnumSet(Kind) = .empty;
    var frameworks: std.EnumSet(Framework) = .empty;
    var group: Group = .native;
    for (templates) |template| {
        if (template.framework) |framework| {
            try t.expect(!frameworks.contains(framework));
            frameworks.insert(framework);
            try t.expectEqual(.typescript, template.kind);
        } else {
            try t.expect(!seen.contains(template.kind));
            seen.insert(template.kind);
        }
        try t.expect(@backingInt(template.group) >= @backingInt(group));
        group = template.group;
    }
    const expected = [_]Kind{ .zig, .c, .cpp, .rust, .go, .assembly, .java, .csharp, .python, .html };
    try t.expectEqual(expected.len + std.enums.values(Framework).len, templates.len);
    for (expected) |kind| try t.expect(seen.contains(kind));
    for (std.enums.values(Framework)) |framework| try t.expect(frameworks.contains(framework));
    for (test_cases) |item| {
        const template = item.template;
        try t.expect(template.label().len > 0 and template.files.len > 0);
        try t.expectEqual(template.kind, Kind.detect(template.mainFile()));
        try t.expectEqualStrings(".gitignore", template.files[template.files.len - 1].path);
        for (template.files, 0..) |file, i| {
            var components = std.mem.splitScalar(u8, file.path, '/');
            while (components.next()) |p| try validateName(p);
            for (template.files[0..i]) |other| try t.expect(!std.ascii.eqlIgnoreCase(file.path, other.path));
        }
    }
}

fn hasFile(template: Template, path: Str) bool {
    for (template.files) |file| if (std.mem.eql(u8, file.path, path)) return true;
    return false;
}

test "project starter switches frameworks and Java build systems without mixing files" {
    const t = std.testing;
    const java = get(.java).?;
    try t.expectEqual(.gradle, java.selected.?);
    try t.expectEqualStrings("src/main/java/Main.java", java.mainFile());
    try t.expect(hasFile(java, "settings.gradle") and hasFile(java, "build.gradle") and !hasFile(java, "pom.xml"));
    const maven = java.variant(.maven);
    try t.expectEqualStrings(java.mainFile(), maven.mainFile());
    try t.expect(hasFile(maven, "pom.xml") and !hasFile(maven, "build.gradle") and !hasFile(maven, "settings.gradle"));
    try t.expectEqualStrings("mvn package", maven.command);
    try t.expectEqualStrings("gradle run", maven.variant(.gradle).command);
    try t.expect(get(.typescript) == null);
    for (templates) |template| {
        const framework = template.framework orelse continue;
        const js = template.variant(.javascript);
        const ts = js.variant(.typescript);
        try t.expectEqual(.javascript, js.selected.?);
        try t.expectEqual(.typescript, ts.selected.?);
        try t.expectEqualStrings(template.mainFile(), ts.mainFile());
        try t.expect(!hasFile(js, "tsconfig.json") and hasFile(ts, "tsconfig.json"));
        try t.expect(!hasFile(js, ts.mainFile()) and !hasFile(ts, js.mainFile()));
        for ([_]Template{ js, ts }) |option| {
            try t.expect(hasFile(option, "package.json"));
            try t.expectEqual(framework != .node, hasFile(option, "index.html"));
            try t.expectEqual(framework == .vue, hasFile(option, "src/App.vue"));
        }
    }
}

test "project starter refuses non-project languages without creating a directory" {
    const t = std.testing;
    var temp = t.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    const parent = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(parent);
    for (std.enums.values(Kind)) |kind| {
        if (get(kind) != null) continue;
        try t.expectError(error.UnsupportedProjectType, create(t.allocator, t.io, parent, "unused", kind));
    }
    for ([_]usize{ templates.len, std.math.maxInt(usize) }) |index| {
        try t.expectError(error.UnsupportedProjectType, createSelected(t.allocator, t.io, parent, "unused", index, .typescript));
    }
    var iterator = temp.dir.iterate();
    try t.expect(try iterator.next(t.io) == null);
}

test "project starter HTML contains its stylesheet as part of a single project" {
    const t = std.testing;
    const html = get(.html).?;
    try t.expectEqualStrings("HTML + CSS", html.label());
    try t.expectEqualStrings("index.html", html.mainFile());
    try t.expect(get(.css) == null);
    for (html.files) |file| {
        if (!std.mem.eql(u8, file.path, "styles/main.css")) continue;
        try t.expect(std.mem.find(u8, html.files[0].body, file.path) != null);
        return;
    }
    return error.MissingStylesheet;
}

test "project starter rejects invalid Windows names before opening a directory" {
    const t = std.testing;
    const too_long: [256]u8 = @splat('x');
    const chinese: [255][3]u8 = @splat("文".*);
    for ([_]Str{
        "",        ".",       "..",  "a/b", "..\\parent", "D:\\test", "file:stream", " x",       "x ",  "x.",       "a\x00b", "a\nb", "\xf0",
        "a\"b",    "<x>",     "a|b", "*.c", "file?",      "CON",      "nUL.txt",     "AUX .log", "prn", "COM1.cpp", "lpt9",
        "COM²",
        "CONOUT$", &too_long,
    }) |name| try t.expectError(error.InvalidProjectName, validateName(name));
    for ([_]Str{ "新项目 01", "Lab.App", "console", "COM10", "auxiliary", ".demo", "C++", std.mem.asBytes(&chinese) }) |name| try validateName(name);
}

fn hasIgnoreRule(contents: Str, rule: Str) bool {
    var lines = std.mem.tokenizeAny(u8, contents, "\r\n");
    while (lines.next()) |line| if (std.mem.eql(u8, line, rule)) return true;
    return false;
}

test "project starter creates every announced file, with working Unicode paths and no substitutions left" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    const parent = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(parent);
    for (test_cases, 0..) |item, n| {
        const template = item.template;
        var buf: [96]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "演示项目 {d}", .{n});
        const root = try createSelected(t.allocator, t.io, parent, name, item.index, template.selected orelse .javascript);
        defer t.allocator.free(root);
        try t.expectEqualStrings(name, std.fs.path.basename(root));
        const dir = try Io.Dir.openDirAbsolute(t.io, root, .{});
        defer dir.close(t.io);
        for (template.files) |file| {
            const bytes = try dir.readFileAlloc(t.io, file.path, t.allocator, .limited(8192));
            defer t.allocator.free(bytes);
            try t.expect(bytes.len > 0 and bytes[bytes.len - 1] == '\n');
            try t.expect(std.unicode.utf8ValidateSlice(bytes));
            for ([_]Str{ "@id@", "@command@", "@main@", "@name@", "@script@" }) |token| {
                try t.expect(std.mem.find(u8, bytes, token) == null);
            }
            if (std.mem.eql(u8, file.path, "README.md")) try t.expect(std.mem.find(u8, bytes, name) != null);
            if (template.framework != null and std.mem.eql(u8, file.path, "index.html")) {
                try t.expect(std.mem.find(u8, bytes, template.mainFile()) != null);
            }
            if (std.mem.eql(u8, file.path, "src/App.vue")) {
                try t.expect(std.mem.find(u8, bytes, if (template.selected == .typescript) "lang=\"ts\"" else "lang=\"js\"") != null);
            }
            if (std.mem.eql(u8, file.path, ".gitignore")) {
                if (template.kind == .java) try t.expect(hasIgnoreRule(bytes, if (template.selected == .gradle) "/build/" else "/target/"));
                if (template.framework != null) try t.expect(hasIgnoreRule(bytes, "node_modules/"));
                try t.expect(hasIgnoreRule(bytes, "/.zide/cache/"));
                try t.expect(hasIgnoreRule(bytes, "/.zide/layout.json"));
                try t.expect(!hasIgnoreRule(bytes, "/.zide/"));
                try t.expect(!hasIgnoreRule(bytes, "*.lock"));
                const artifact: Str = switch (template.kind) {
                    .zig => "/zig-out/",
                    .c, .cpp => "/build/",
                    .rust => "/target/",
                    .go => "*.test",
                    .assembly => "*.obj",
                    .java => "*.class",
                    .csharp => "obj/",
                    .python => "__pycache__/",
                    .typescript, .html => "/dist/",
                    else => continue,
                };
                try t.expect(hasIgnoreRule(bytes, artifact));
            }
        }
    }
}

test "project starter display names containing placeholder tokens are inserted literally" {
    const t = std.testing;
    const name = "示例 @command@ @name@ @id@ @main@ @script@";
    for (test_cases) |item| {
        const template = item.template;
        for (template.files) |file| {
            if (!std.mem.eql(u8, file.path, "README.md")) continue;
            const readme = try @import("content.zig").render(t.allocator, template, file, name);
            defer t.allocator.free(readme);
            try t.expect(std.mem.find(u8, readme, name) != null);
            if (template.command.len != 0) try t.expect(std.mem.find(u8, readme, template.command) != null);
        }
    }
}

test "project starter C and C++ use a header from include and an entry point in src" {
    const t = std.testing;
    for ([_]Kind{ .c, .cpp }) |kind| {
        var temp = t.tmpDir(.{});
        defer temp.cleanup();
        const parent = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(parent);
        const root = try create(t.allocator, t.io, parent, "Demo", kind);
        defer t.allocator.free(root);
        const dir = try Io.Dir.openDirAbsolute(t.io, root, .{});
        defer dir.close(t.io);
        for ([_]struct { Str, Str }{
            if (kind == .c) .{ "src/main.c", "#include \"greeting.h\"" } else .{ "src/main.cpp", "#include \"greeting.hpp\"" },
            if (kind == .c) .{ "include/greeting.h", "app_greeting" } else .{ "include/greeting.hpp", "std::string_view greeting" },
            .{ "CMakeLists.txt", "target_include_directories(demo_app PRIVATE include)" },
            .{ ".gitignore", "/build/" },
            .{ ".gitignore", "*.obj" },
        }) |check| {
            const source = try dir.readFileAlloc(t.io, check[0], t.allocator, .limited(8192));
            defer t.allocator.free(source);
            try t.expect(std.mem.find(u8, source, check[1]) != null);
        }
    }
}

test "project starter rejects existing files, empty and populated directories without modifying them" {
    const t = std.testing;
    var temp = t.tmpDir(.{ .iterate = true });
    defer temp.cleanup();
    const parent = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(parent);
    try temp.dir.createDir(t.io, "empty", .default_dir);
    try temp.dir.createDir(t.io, "project", .default_dir);
    try temp.dir.writeFile(t.io, .{ .sub_path = "project/build.zig", .data = "mine" });
    try temp.dir.writeFile(t.io, .{ .sub_path = "project/.gitignore", .data = "/keep/\n" });
    try temp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "keep" });
    for ([_]Str{ "empty", "project", "file" }) |name| try t.expectError(error.PathAlreadyExists, create(t.allocator, t.io, parent, name, .zig));
    const unchanged = try temp.dir.readFileAlloc(t.io, "project/build.zig", t.allocator, .limited(256));
    defer t.allocator.free(unchanged);
    try t.expectEqualStrings("mine", unchanged);
    const original = try temp.dir.readFileAlloc(t.io, "project/.gitignore", t.allocator, .limited(256));
    defer t.allocator.free(original);
    try t.expectEqualStrings("/keep/\n", original);
    try t.expectError(error.FileNotFound, temp.dir.statFile(t.io, "empty/build.zig", .{}));
    const missing = try std.fs.path.join(t.allocator, &.{ parent, "missing" });
    defer t.allocator.free(missing);
    try t.expectError(error.InvalidParentDirectory, create(t.allocator, t.io, missing, "app", .zig));
    try t.expectError(error.InvalidParentDirectory, create(t.allocator, t.io, "", "app", .zig));
    var iterator = temp.dir.iterate();
    var entries: usize = 0;
    while (try iterator.next(t.io)) |_| entries += 1;
    try t.expectEqual(3, entries);
}

test "project starter sources parse in Zig and the built-in language servers" {
    const Workspace = @import("../languages/workspace.zig");
    const t = std.testing;
    const a = t.allocator;
    for (test_cases) |item| {
        const template = item.template;
        for (template.files) |file| {
            const bytes = try @import("content.zig").render(a, template, file, "Demo ! & $(sample) 构建");
            defer a.free(bytes);
            const lang = Kind.detect(file.path);
            if (lang == .zig) {
                const input = try a.dupeSentinel(u8, bytes, 0);
                defer a.free(input);
                var tree = try std.zig.Ast.parse(a, input, .{ .mode = .zig });
                defer tree.deinit(a);
                try t.expectEqual(0, tree.errors.len);
            } else if (std.meta.stringToEnum(Workspace.Mode, @tagName(lang))) |mode| {
                var ws: Workspace = .{ .a = a, .io = t.io, .mode = mode, .root = "" };
                defer ws.deinit();
                const uri = try std.mem.concat(a, u8, &.{ "file:///E:/starter/", file.path });
                defer a.free(uri);
                const doc = (try ws.update(uri, 1, bytes)).?;
                for (doc.index.diagnostics.items) |d| {
                    if (d.severity == 1) {
                        std.debug.print("{s}: {s}\n", .{ file.path, d.message });
                        return error.InvalidTemplate;
                    }
                }
            }
        }
    }
}

test "project starter allocation failures leave no staging or partial project directories" {
    const t = std.testing;
    const Case = struct {
        fn attempt(a: A) !void {
            var temp = t.tmpDir(.{ .iterate = true });
            defer temp.cleanup();
            const parent = try temp.dir.realPathFileAlloc(t.io, ".", t.allocator);
            defer t.allocator.free(parent);
            const root = create(a, t.io, parent, "app", .cpp) catch |err| {
                var iterator = temp.dir.iterate();
                try t.expect(try iterator.next(t.io) == null);
                return err;
            };
            defer a.free(root);
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.attempt, .{});
}
