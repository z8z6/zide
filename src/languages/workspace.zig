//! Documents are snapshots. Edits only rebuild one file. Cross-file queries
//! see unsaved snapshots first, then read a bounded local file on demand.
//! No command execution, schema downloads or workspace crawl during startup.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const m = @import("model.zig");
const wire = @import("../lsp/protocol.zig");
const json = @import("json.zig");
const markdown = @import("markdown.zig");
const assembly = @import("assembly.zig");
const script = @import("script.zig");
const csv = @import("csv.zig");
const gradle = @import("gradle.zig");
const maven = @import("maven.zig");
const ir = @import("ir.zig");
const Indent = @import("indent.zig");
const Allocator = std.mem.Allocator;
const path = std.fs.path;
const Workspace = @This();
pub const Mode = @import("registry.zig").Builtin;
pub const Location = struct { uri: []const u8, range: m.Range };
pub const Hit = struct { file: File, symbol: ?m.Symbol, key: []const u8 };
pub const File = struct {
    uri: []const u8,
    name: []const u8,
    lines: m.Lines,
    index: m.Index = .{},
    table: ?csv.Table = null,
    parent_pom: []const u8 = "",

    pub fn init(a: Allocator, mode: Mode, uri: []const u8, name: []const u8, text: []const u8) !File {
        var file: File = .{ .uri = uri, .name = name, .lines = try .init(a, text) };
        switch (mode) {
            .json => try json.parse(a, name, text, &file.index),
            .markdown => try markdown.parse(a, name, text, &file.index),
            .assembly => try assembly.parse(a, name, text, &file.index),
            .shell, .powershell => try script.parse(a, mode == .powershell, text, &file.index),
            .csv => file.table = try csv.parse(a, name, text, &file.index),
            .gradle => try gradle.parse(a, name, text, &file.index),
            .maven => file.parent_pom = try maven.parse(a, name, text, &file.index),
            .mlir, .mir, .llvm_ir => try ir.parse(a, name, text, &file.index),
        }
        return file;
    }

    pub fn location(self: File, span: m.Span) Location {
        return .{ .uri = self.uri, .range = self.lines.range(span) };
    }
    pub fn linkAt(self: File, offset: usize) ?m.Link {
        if (self.table) |table| return table.linkAt(self.lines.text, offset, &self.index);
        return self.index.linkAt(offset);
    }
};
const Buffer = struct {
    arena: std.heap.ArenaAllocator,
    file: File,
    version: usize,
};

a: Allocator,
io: std.Io,
mode: Mode,
root: []const u8,
open: std.ArrayList(Buffer) = .empty,

pub fn deinit(self: *Workspace) void {
    for (self.open.items) |*buffer| buffer.arena.deinit();
    self.open.deinit(self.a);
}

fn lookup(self: *const Workspace, uri: []const u8) ?usize {
    for (self.open.items, 0..) |item, n| if (std.mem.eql(u8, item.file.uri, uri)) return n;
    return null;
}
pub fn get(self: *const Workspace, uri: []const u8) ?File {
    return self.open.items[self.lookup(uri) orelse return null].file;
}
pub fn close(self: *Workspace, uri: []const u8) void {
    var old = self.open.swapRemove(self.lookup(uri) orelse return);
    old.arena.deinit();
}
pub fn update(self: *Workspace, uri: []const u8, version: usize, text: []const u8) !?File {
    const previous = self.lookup(uri);
    if (previous) |n| {
        if (version <= self.open.items[n].version) return null;
    }
    var arena = std.heap.ArenaAllocator.init(self.a);
    errdefer arena.deinit();
    const a = arena.allocator();
    const name = try path.resolveAlloc(a, &.{try wire.decodeUri(a, uri)});
    const file = try File.init(a, self.mode, try a.dupe(u8, uri), name, try a.dupe(u8, text));
    const buffer: Buffer = .{ .arena = arena, .version = version, .file = file };
    if (previous) |n| {
        self.open.items[n].arena.deinit();
        self.open.items[n] = buffer;
    } else try self.open.append(self.a, buffer);
    return file;
}

fn allowed(mode: Mode, name: []const u8) bool {
    const language = @import("registry.zig").Language.detect(name);
    return language == mode.language();
}
fn unescape(a: Allocator, value: []const u8) ![]const u8 {
    if (std.mem.findScalar(u8, value, '%') == null) return value;
    const bytes = try a.alloc(u8, value.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < value.len) : (n += 1) {
        if (value[i] == '%') {
            if (value.len - i < 3) return error.InvalidLink;
            bytes[n] = try std.fmt.parseInt(u8, value[i + 1 ..][0..2], 16);
            i += 3;
        } else {
            bytes[n] = value[i];
            i += 1;
        }
    }
    if (!std.unicode.utf8ValidateSlice(bytes[0..n])) return error.InvalidLink;
    return bytes[0..n];
}
fn resolveName(self: *const Workspace, a: Allocator, owner: File, relative: []const u8) !?[]const u8 {
    if (relative.len == 0) return owner.name;
    const project = self.mode == .gradle and relative[0] == ':';
    const local = if (project)
        try gradle.projectFile(a, relative, std.ascii.endsWithIgnoreCase(owner.name, ".kts")) orelse return null
    else if (self.mode == .markdown or self.mode == .json)
        unescape(a, relative) catch return null
    else
        relative;
    if (local.len == 0 or local.len > 4096 or path.isAbsolute(local) or std.mem.findAny(u8, local, ":\x00\r\n") != null) return null;
    const dir = if (project) self.root else path.dirname(owner.name) orelse return null;
    const name = try path.resolveAlloc(a, &.{ dir, local });
    if (!Paths.descendant(self.root, name) or !allowed(self.mode, name)) return null;
    if (project) {
        // Nested projects may use the other DSL. Prefer open documents
        // over disk, then the dialect used by the referring script.
        const alternate = if (std.mem.endsWith(u8, name, ".kts")) name[0 .. name.len - 4] else try std.mem.concat(a, u8, &.{ name, ".kts" });
        if (self.openFile(name) != null) return name;
        if (self.openFile(alternate) != null) return alternate;
        std.Io.Dir.cwd().access(self.io, name, .{}) catch return alternate;
    }
    return name;
}
fn openFile(self: *const Workspace, name: []const u8) ?File {
    for (self.open.items) |item| if (Paths.equal(item.file.name, name)) return item.file;
    return null;
}
fn resolveFile(self: *const Workspace, a: Allocator, owner: File, relative: []const u8) !?File {
    if (relative.len == 0) return owner;
    const name = try self.resolveName(a, owner, relative) orelse return null;
    if (self.openFile(name)) |file| return file;
    const dir = std.Io.Dir.cwd();
    const full = dir.realPathFileAlloc(self.io, name, a) catch return null;
    const root = dir.realPathFileAlloc(self.io, self.root, a) catch return null;
    if (!Paths.descendant(root, full) or !allowed(self.mode, full)) return null;
    const text = dir.readFileAlloc(self.io, full, a, .limited(2 * 1024 * 1024)) catch return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    return try File.init(a, self.mode, try wire.fileUri(a, name), name, text);
}

fn isScript(self: *const Workspace) bool {
    return self.mode == .shell or self.mode == .powershell;
}

/// Only literal, direct imports can cross file boundaries. No recursive
/// loading or evaluation of project-defined variables and commands.
fn imported(self: *const Workspace, a: Allocator, owner: File, key: []const u8) !?Hit {
    var n: usize = 0;
    for (owner.index.links.items) |link| {
        if (link.file.len == 0) continue;
        if (n == 8) break;
        n += 1;
        const source = try self.resolveFile(a, owner, link.file) orelse continue;
        if (source.index.find(key)) |symbol| return .{ .file = source, .symbol = symbol, .key = key };
    }
    return null;
}

pub fn resolve(self: *const Workspace, a: Allocator, file: File, offset: usize) !?Hit {
    if (file.linkAt(offset)) |link| {
        const target = try self.resolveFile(a, file, link.file) orelse return null;
        const key = if (self.mode == .markdown or self.mode == .json) unescape(a, link.key) catch return null else link.key;
        if ((key.len == 0 and link.file.len != 0) or (self.mode == .json and std.mem.eql(u8, key, "#")))
            return .{ .file = target, .symbol = null, .key = key };
        const symbol = target.index.find(key) orelse {
            if (self.isScript() and key.len != 0 and link.file.len == 0) return self.imported(a, file, key);
            return null;
        };
        return .{ .file = target, .symbol = symbol, .key = key };
    }
    if (file.index.symbolAt(offset)) |symbol| return .{ .file = file, .symbol = symbol, .key = symbol.key };
    return null;
}
pub fn complete(self: *const Workspace, a: Allocator, file: File, offset: usize) !m.Completions {
    var out = m.Completions{};
    const text = file.lines.text;
    switch (self.mode) {
        .assembly => try assembly.complete(a, text, offset, &file.index, &out),
        .json => try json.complete(a, text, offset, &file.index, &out),
        .shell, .powershell => {
            try script.complete(a, self.mode == .powershell, text, offset, &file.index, &out);
            var imports: usize = 0;
            for (file.index.links.items) |link| {
                if (link.file.len == 0) continue;
                if (imports == 8 or out.items.items.len >= 128) break;
                imports += 1;
                const target = try self.resolveName(a, file, link.file) orelse continue;
                const source = self.openFile(target) orelse continue;
                try script.complete(a, self.mode == .powershell, text, offset, &source.index, &out);
            }
        },
        .csv => try file.table.?.complete(a, text, offset, &file.index, &out),
        .gradle => try gradle.complete(a, text, offset, &file.index, &out),
        .maven => {
            try maven.complete(a, text, offset, &file.index, &out);
            if (file.parent_pom.len != 0 and std.mem.endsWith(u8, text[0..m.word(text, offset, ".-:").start], "${")) {
                // Avoid disk reads on each keystroke. Local declarations
                // already in the list take precedence over inherited ones.
                const name = try self.resolveName(a, file, file.parent_pom) orelse return out;
                if (self.openFile(name)) |parent|
                    try maven.complete(a, text, offset, &parent.index, &out);
            }
        },
        .mlir, .mir, .llvm_ir => try ir.complete(a, file.name, text, offset, &file.index, &out),
        .markdown => {
            if (file.index.linkAt(offset)) |link| {
                if (try self.resolveFile(a, file, link.file)) |target|
                    try markdown.anchors(a, text, offset, link, &target.index, &out);
            }
            try markdown.complete(a, text, offset, &file.index, &out);
        },
    }
    return out;
}
pub fn canFormat(self: *const Workspace) bool {
    return self.mode == .gradle or self.mode == .maven;
}
pub fn format(self: *const Workspace, a: Allocator, file: File, params: std.json.Value) ![]const Indent.Edit {
    const settings = try std.json.parseFromValueLeaky(Indent.Options, a, params, .{ .ignore_unknown_fields = true });
    var layout = try Indent.init(a, file.lines, settings);
    if (file.index.diagnostics.items.len != 0) return &.{};
    switch (self.mode) {
        .gradle => try gradle.format(&layout, file.name),
        .maven => try maven.format(&layout),
        else => return error.UnsupportedLanguage,
    }
    return layout.finish();
}
pub fn references(self: *const Workspace, a: Allocator, hit: Hit, include: bool) ![]const Location {
    var out: std.ArrayList(Location) = .empty;
    if (include) {
        if (hit.symbol) |symbol| try out.append(a, hit.file.location(symbol.span));
    }
    if (hit.file.table) |table| {
        if (hit.symbol) |column| {
            for (try table.cells(a, hit.file.lines.text, column.key)) |cell| try out.append(a, hit.file.location(cell));
        }
        return out.items;
    }
    for (self.open.items) |buffer| {
        const file = buffer.file;
        const import_match = if (self.isScript() and hit.symbol != null and file.index.find(hit.key) == null) blk: {
            for (file.index.links.items) |link| {
                if (link.file.len == 0) continue;
                const target = try self.resolveName(a, file, link.file) orelse continue;
                if (Paths.equal(target, hit.file.name)) break :blk true;
            }
            break :blk false;
        } else false;
        for (file.index.links.items) |link| {
            if (link.navigation_only) continue;
            const key = if (self.mode == .markdown or self.mode == .json) unescape(a, link.key) catch continue else link.key;
            if (!std.mem.eql(u8, key, hit.key)) continue;
            const name = try self.resolveName(a, file, link.file) orelse continue;
            if (!Paths.equal(name, hit.file.name) and !import_match) continue;
            try out.append(a, file.location(link.span));
            if (out.items.len == 1000) return out.items;
        }
    }
    return out.items;
}

test {
    _ = json;
    _ = markdown;
    _ = assembly;
    _ = script;
    _ = csv;
    _ = gradle;
    _ = maven;
    _ = ir;
    _ = m;
}

test "cross-file links honor unsaved documents, stale versions and root boundaries" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.process.currentPathAlloc(t.io, a);
    const uri = try wire.fileUri(a, try path.join(a, &.{ root, "readme.md" }));
    const dest = try wire.fileUri(a, try path.join(a, &.{ root, "guide 文.md" }));
    var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = .markdown, .root = root };
    defer ws.deinit();
    const doc = (try ws.update(uri, 1, "[go](guide%20文.md#intro)\n[bad](..%2Fbad.md#intro)")).?;
    _ = try ws.update(dest, 2, "# Intro\n");
    try t.expect(try ws.update(dest, 1, "# Other\n") == null);
    const hit = (try ws.resolve(a, doc, 12)).?;
    try t.expectEqualStrings("Intro", hit.symbol.?.name);
    try t.expectEqual(2, (try ws.references(a, hit, true)).len);
    try t.expect(try ws.resolveName(a, doc, "..%2Fbad.md") == null);
    try t.expect(try ws.resolveName(a, doc, "https://example.invalid/x.md") == null);
    try t.expect(try ws.resolveName(a, doc, "outside.txt") == null);
    ws.close(dest);
    try t.expect(ws.get(dest) == null);
}

fn fixtureUri(a: Allocator, root: []const u8, relative: []const u8) ![]const u8 {
    return wire.fileUri(a, try path.join(a, &.{ root, relative }));
}

test "Shell and PowerShell direct import links prefer live buffers and respect command case" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.process.currentPathAlloc(t.io, a);
    for ([_]Mode{ .shell, .powershell }) |mode| {
        var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = mode, .root = root };
        defer ws.deinit();
        const ps = mode == .powershell;
        const source = if (ps) ". \"$PSScriptRoot/lib.ps1\"\nGET-TEST\n" else "source ./lib.sh\ngreet\n";
        const doc = (try ws.update(try fixtureUri(a, root, if (ps) "entry.ps1" else "entry.sh"), 1, source)).?;
        const uri = try fixtureUri(a, root, if (ps) "lib.ps1" else "lib.sh");
        _ = try ws.update(uri, 1, if (ps) "function Get-Test { 'v1' }\n" else "greet() { echo ok; }\n");
        const link = (try ws.resolve(a, doc, std.mem.find(u8, source, "lib.").?)).?;
        try t.expectEqualStrings(uri, link.file.uri);
        const target = (try ws.resolve(a, doc, source.len - 2)).?;
        try t.expectEqualStrings(if (ps) "Get-Test" else "greet", target.symbol.?.name);
        try t.expectEqual(2, (try ws.references(a, target, true)).len);
        try t.expectEqual(1, (try ws.references(a, target, false)).len);
        const list = try ws.complete(a, doc, source.len - 1);
        try t.expectEqualStrings(target.symbol.?.name, list.items.items[0].label);
        _ = try ws.update(uri, 2, "# removed");
        try t.expect(try ws.resolve(a, doc, source.len - 2) == null);
        try t.expect(try ws.resolveName(a, doc, "../lib.sh") == null);
    }
}

test "Gradle project notation resolves Kotlin or Groovy children and applied scripts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.process.currentPathAlloc(t.io, a);
    var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = .gradle, .root = root };
    defer ws.deinit();
    const entry = try fixtureUri(a, root, "client/build.gradle.kts");
    const library = try fixtureUri(a, root, "lib/core/build.gradle");
    const plugin = try fixtureUri(a, root, "scripts/test.gradle.kts");
    _ = try ws.update(library, 1, "group = \"lib\"\n");
    _ = try ws.update(plugin, 1, "tasks.register(\"testMe\") { }");
    const text = "dependencies { implementation(project(\":lib:core\")) }\napply(from = \"../scripts/test.gradle.kts\")";
    const doc = (try ws.update(entry, 1, text)).?;
    const lib = (try ws.resolve(a, doc, std.mem.find(u8, text, ":lib").?)).?;
    try t.expectEqualStrings(library, lib.file.uri);
    try t.expectEqual(1, (try ws.references(a, lib, false)).len);
    const applied = (try ws.resolve(a, doc, std.mem.find(u8, text, "scripts").?)).?;
    try t.expectEqualStrings(plugin, applied.file.uri);
    try t.expect(try ws.resolveName(a, doc, ":..:foreign") == null);
    try t.expect(try ws.resolveName(a, doc, "//remote/share/build.gradle") == null);
}

test "Maven child modules and inherited properties link only to local POM files" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.process.currentPathAlloc(t.io, a);
    var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = .maven, .root = root };
    defer ws.deinit();
    const parent = try fixtureUri(a, root, "pom.xml");
    const child = try fixtureUri(a, root, "child/pom.xml");
    const core = "<groupId>sample</groupId><artifactId>core</artifactId>";
    const pom = "<project><modules><module>child</module></modules><properties><lib.version>1</lib.version></properties>" ++
        "<dependencyManagement><dependencies><dependency>" ++ core ++ "<version>2</version></dependency></dependencies></dependencyManagement></project>";
    const module = "<project><parent><relativePath>../pom.xml</relativePath></parent><version>${lib.version}</version>" ++
        "<dependencies><dependency>" ++ core ++ "</dependency></dependencies></project>";
    const doc = (try ws.update(parent, 1, pom)).?;
    const consumer = (try ws.update(child, 1, module)).?;
    const child_hit = (try ws.resolve(a, doc, std.mem.find(u8, pom, "child").?)).?;
    try t.expectEqualStrings(child, child_hit.file.uri);
    const decl = (try ws.resolve(a, consumer, std.mem.find(u8, module, "lib.version").?)).?;
    try t.expectEqualStrings(parent, decl.file.uri);
    try t.expectEqualStrings("1", decl.symbol.?.detail);
    try t.expectEqual(1, (try ws.references(a, decl, false)).len);
    const candidates = try ws.complete(a, consumer, std.mem.find(u8, module, "lib.version").? + 4);
    try t.expectEqualStrings("lib.version", candidates.items.items[0].label);
    const managed = (try ws.resolve(a, consumer, std.mem.find(u8, module, "core").?)).?;
    try t.expectEqualStrings(parent, managed.file.uri);
    try t.expectEqualStrings("sample:core", managed.symbol.?.name);
    try t.expectEqualStrings("2", managed.symbol.?.detail);
    const detached = "<project><parent><relativePath/></parent><version>${lib.version}</version></project>";
    const detached_doc = (try ws.update(child, 2, detached)).?;
    try t.expect(try ws.resolve(a, detached_doc, std.mem.find(u8, detached, "lib.version").?) == null);
    const outside = try ws.resolveName(a, doc, "../pom.xml");
    try t.expect(outside == null);
    try t.expect(try ws.resolveName(a, doc, "child/config.xml") == null);
}

test "CSV large logical records create no per-cell links and cap references" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try std.process.currentPathAlloc(t.io, a);
    var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = .csv, .root = root };
    defer ws.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(a, "item,price,currency\n");
    for (0..50_000) |_| try bytes.appendSlice(a, "\"test,example\",42,EUR\n");
    const doc = (try ws.update(try fixtureUri(a, root, "items.csv"), 1, bytes.items)).?;
    try t.expectEqual(50_001, doc.table.?.records.len);
    try t.expectEqual(0, doc.index.links.items.len);
    const hit = (try ws.resolve(a, doc, bytes.items.len - 3)).?;
    try t.expectEqualStrings("currency", hit.symbol.?.name);
    try t.expectEqual(1000, (try ws.references(a, hit, true)).len);
    const next = try ws.complete(a, doc, bytes.items.len);
    try t.expectEqualStrings("\"test,example\"", next.items.items[0].label);
    try t.expectEqual(bytes.items.len, next.items.items[0].span.start);
}

test "incomplete documents keep valid UTF-8 spans and completion replacement ranges" {
    const t = std.testing;
    const samples = [_]struct { Mode, []const u8, []const u8 }{
        .{ .shell, "a.sh", "echo \\🌿\n函数() { local named; echo \"${named:-你好}\"; }\n函数\n" },
        .{ .powershell, "a.ps1", "function Get-标题 { Param([string]$书) Write-Host \"🌿 $书\" }\r\nGet-标题 -书" },
        .{ .csv, "a.csv", "\xEF\xBB\xBF姓名,内容\r\n张三,\"中🌿文\"\"换\n行\"\r\n" },
        .{ .gradle, "build.gradle.kts", "val 名称 = \"demo\"\ntasks.register<Copy>(\"🌿\") {\n    from(\"$名称\")\n}" },
        .{ .maven, "pom.xml", "<project><properties><标题>🌿</标题></properties><name>${标题}</name></project>" },
    };
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for (samples) |sample| {
        const mode, const name, const source = sample;
        var ws = Workspace{ .a = t.allocator, .io = t.io, .mode = mode, .root = "" };
        defer ws.deinit();
        for (0..source.len + 1) |len| {
            if (len != source.len and source[len] & 0xc0 == 0x80) continue;
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const text = source[0..len];
            const doc = try File.init(a, mode, "", name, text);
            inline for (.{ doc.index.symbols.items, doc.index.links.items, doc.index.diagnostics.items }) |entries| {
                for (entries) |entry| {
                    const span = entry.span;
                    try t.expect(span.start <= span.end and span.end <= len);
                    try t.expect(std.unicode.utf8ValidateSlice(span.slice(text)));
                }
            }
            const choices = try ws.complete(a, doc, len);
            for (choices.items.items) |choice| {
                try t.expect(choice.span.start <= len and choice.span.end == len);
                try t.expect(std.unicode.utf8ValidateSlice(choice.label));
                try t.expect(std.unicode.utf8ValidateSlice(choice.span.slice(text)));
            }
        }
    }
}
