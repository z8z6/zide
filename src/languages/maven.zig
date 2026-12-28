//! Maven model navigation and local POM links. No entity or artifact resolution.
const std = @import("std");
const m = @import("model.zig");
const Indent = @import("indent.zig");
const Allocator = std.mem.Allocator;
const Span = m.Span;
const eq = std.mem.eql;

const elements = "project modelVersion parent groupId artifactId version packaging name description url properties modules module dependencyManagement dependencies dependency type scope classifier optional exclusions exclusion repositories repository build plugins plugin configuration executions execution goals goal phase profiles profile id relativePath";
const spaces = " \t\r\n";
const automatic = "project.basedir project.groupId project.artifactId project.version project.name project.packaging project.parent.version project.build.directory project.build.finalName project.build.sourceDirectory project.build.outputDirectory project.build.sourceEncoding basedir java.version maven.compiler.release maven.compiler.source maven.compiler.target";
const root_elements = "modelVersion parent groupId artifactId version packaging name description url inceptionYear licenses developers scm properties modules dependencyManagement dependencies repositories pluginRepositories build reporting profiles distributionManagement";
const dependency_elements = "groupId artifactId version type classifier scope optional exclusions systemPath";
const project_properties = "groupId artifactId version packaging name description url";
// These POM elements contain other elements only. A plugin's configuration
// and unrecognized XML are opaque, including their descendants.
const containers = "project parent properties modules dependencyManagement dependencies dependency exclusions exclusion " ++
    "build plugins pluginManagement plugin executions execution goals repositories repository pluginRepositories " ++
    "profiles profile activation licenses license developers developer distributionManagement reporting " ++
    "resources resource testResources testResource includes excludes filters extensions";

fn member(list: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, list, ' ');
    while (words.next()) |w| if (eq(u8, w, word)) return true;
    return false;
}
fn localName(tag: []const u8) []const u8 {
    return if (std.mem.findScalarLast(u8, tag, ':')) |colon| tag[colon + 1 ..] else tag;
}
fn validName(name: []const u8) bool {
    if (name.len == 0 or name[0] == ':' or std.mem.countScalar(u8, name, ':') > 1) return false;
    const local = localName(name);
    return local.len > 0 and m.wordByte(name[0], "") and !std.ascii.isDigit(name[0]) and
        m.wordByte(local[0], "") and !std.ascii.isDigit(local[0]);
}
fn validAttributes(attributes: []const u8) bool {
    var rest = attributes;
    while (rest.len > 0) {
        if (!std.ascii.isWhitespace(rest[0])) return false;
        rest = std.mem.trimStart(u8, rest, spaces);
        if (rest.len == 0) break;
        var end: usize = 0;
        while (end < rest.len and m.wordByte(rest[end], ".-:")) end += 1;
        if (!validName(rest[0..end])) return false;
        rest = std.mem.trimStart(u8, rest[end..], spaces);
        if (rest.len == 0 or rest[0] != '=') return false;
        rest = std.mem.trimStart(u8, rest[1..], spaces);
        if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return false;
        const close = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return false;
        if (std.mem.findScalar(u8, rest[1..close], '<') != null) return false;
        rest = rest[close + 1 ..];
    }
    return true;
}
fn propertyKey(a: Allocator, value: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, value, "pom.")) return std.mem.concat(a, u8, &.{ "prop:project.", value[4..] });
    return std.mem.concat(a, u8, &.{ "prop:", value });
}
fn descriptor(a: Allocator, value: []const u8) ![]const u8 {
    if (value.len == 0 or value.len > 4096 or std.mem.findAny(u8, value, "$:\r\n") != null) return "";
    if (std.ascii.endsWithIgnoreCase(value, ".pom") or std.ascii.eqlIgnoreCase(std.fs.path.basename(value), "pom.xml")) return value;
    return std.mem.concat(a, u8, &.{ value, "/pom.xml" });
}

const Frame = struct {
    tag: []const u8,
    body: usize,
    symbol: usize,
    children: bool = false,
    group: []const u8 = "",
    artifact: []const u8 = "",
    version: []const u8 = "",
    managed: bool = false,
    layout_children: bool = false,
    first_edit: usize = 0,
};
const Parser = struct {
    a: Allocator,
    text: []const u8,
    index: *m.Index,
    i: usize = 0,
    stack: [192]Frame = undefined,
    depth: usize = 0,
    root_seen: bool = false,
    properties: std.StringHashMapUnmanaged(void) = .empty,
    parent_file: []const u8 = "",
    layout: ?*Indent = null,

    fn diagnose(p: *Parser, span: Span, message: []const u8) !void {
        try p.index.diagnose(p.a, .{ .span = span, .message = message });
    }
    fn expressions(p: *Parser, contents: []const u8) !void {
        var pos: usize = 0;
        while (std.mem.findPos(u8, contents, pos, "${")) |start| {
            pos = start + 2;
            const value_start = pos;
            while (pos < contents.len and m.wordByte(contents[pos], ".-")) pos += 1;
            if (pos == value_start or pos - value_start > 256 or pos == contents.len or contents[pos] != '}') continue;
            const value = contents[value_start..pos];
            const key = try propertyKey(p.a, value);
            try p.index.refer(p.a, .{ .span = Span.of(p.text, value), .key = key, .detail = "Maven property" });
            pos += 1;
            if (p.index.links.items.len >= 65536) return;
        }
    }
    fn appendTag(p: *Parser, tag: []const u8, body: usize) !void {
        const name = localName(tag);
        const span = Span.of(p.text, tag);
        const parent = if (p.depth == 0) "" else localName(p.stack[p.depth - 1].tag);
        if (p.depth == 0) {
            if (p.root_seen) try p.diagnose(span, "Multiple XML roots");
            if (!eq(u8, name, "project")) try p.diagnose(span, "Expected <project> at the root of the POM");
            p.root_seen = true;
        } else p.stack[p.depth - 1].children = true;
        const prop = eq(u8, parent, "properties");
        const coordinate = eq(u8, parent, "project") and member(project_properties, name);
        const parent_field = eq(u8, parent, "parent") and member("groupId artifactId version", name);
        const key = if (prop) try propertyKey(p.a, name) else if (coordinate) try std.mem.concat(p.a, u8, &.{ "prop:project.", name }) else if (parent_field) try std.mem.concat(p.a, u8, &.{ "prop:project.parent.", name }) else try std.fmt.allocPrint(p.a, "tag:{d}", .{span.start});
        if (prop or coordinate or parent_field) {
            if ((try p.properties.getOrPut(p.a, key)).found_existing and prop and p.depth == 2)
                try p.index.diagnose(p.a, .{ .span = span, .message = "Duplicate Maven property", .severity = 2 });
        }
        if (eq(u8, name, "parent") and eq(u8, parent, "project")) p.parent_file = "../pom.xml";
        const managed = eq(u8, name, "dependencyManagement") or (p.depth > 0 and p.stack[p.depth - 1].managed);
        const symbol = p.index.symbols.items.len;
        try p.index.declare(p.a, .{ .name = tag, .key = key, .span = span, .kind = if (prop) 13 else 7, .detail = if (prop) "Maven property" else "POM element" });
        p.stack[p.depth] = .{ .tag = tag, .body = body, .symbol = symbol, .managed = managed };
        if (p.layout) |layout| {
            const parent_safe = p.depth == 0 or p.stack[p.depth - 1].layout_children;
            if (parent_safe) try layout.before(span.start - 1, p.depth, p.depth != 0);
            const attributes = p.text[span.end..body];
            p.stack[p.depth].layout_children = parent_safe and !prop and member(containers, name) and std.mem.find(u8, attributes, "xml:space") == null;
            p.stack[p.depth].first_edit = layout.edits.items.len;
        }
        p.depth += 1;
    }
    /// Text can follow a run of child elements. In that case the whole
    /// parent has mixed content, so undo its earlier whitespace proposals.
    fn preserve(p: *Parser) void {
        const layout = p.layout orelse return;
        if (p.depth == 0) return;
        const frame = &p.stack[p.depth - 1];
        if (!frame.layout_children) return;
        layout.edits.shrinkRetainingCapacity(frame.first_edit);
        frame.layout_children = false;
    }
    fn finish(p: *Parser, end: usize, closing: ?[]const u8) !void {
        p.depth -= 1;
        const frame = p.stack[p.depth];
        if (frame.layout_children and frame.children and closing != null)
            try p.layout.?.before(end, p.depth, true);
        const name = localName(frame.tag);
        const symbol = &p.index.symbols.items[frame.symbol];
        const parent = if (p.depth == 0) "" else localName(p.stack[p.depth - 1].tag);
        const value = if (frame.children) "" else std.mem.trim(u8, p.text[frame.body..end], spaces);
        if (value.len != 0 and value.len <= 512 and std.mem.findAny(u8, value, "\r\n<") == null) {
            symbol.detail = value;
            if (p.depth != 0) {
                const owner = &p.stack[p.depth - 1];
                if (eq(u8, name, "groupId")) owner.group = value;
                if (eq(u8, name, "artifactId")) owner.artifact = value;
                if (eq(u8, name, "version")) owner.version = value;
            }
        }
        const module = eq(u8, parent, "modules") and eq(u8, name, "module");
        const parent_ref = eq(u8, parent, "parent") and eq(u8, name, "relativePath");
        if (module or parent_ref) {
            const path = try descriptor(p.a, value);
            if (parent_ref) p.parent_file = path;
            if (path.len > 0) {
                try p.index.refer(p.a, .{ .span = Span.of(p.text, value), .key = "", .file = path, .detail = if (module) "Maven module" else "Parent POM" });
                if (module and value.len <= 256) {
                    symbol.name = value;
                    symbol.kind = 2;
                    symbol.detail = "Maven module";
                }
            }
        }
        if (member("dependency plugin", name) and frame.artifact.len > 0) {
            const coords = if (frame.group.len == 0) frame.artifact else try std.mem.concat(p.a, u8, &.{ frame.group, ":", frame.artifact });
            if (coords.len <= 256) symbol.name = coords;
            symbol.kind = if (eq(u8, name, "plugin")) 2 else 4;
            symbol.detail = if (frame.version.len != 0) frame.version else if (frame.managed) "Managed dependency" else "Dependency";
            if (eq(u8, name, "dependency") and std.mem.findScalar(u8, frame.artifact, '$') == null) {
                const key = try std.mem.concat(p.a, u8, &.{ "managed:", coords });
                if (frame.managed) {
                    symbol.key = key;
                    symbol.span = Span.of(p.text, frame.artifact);
                    try p.properties.put(p.a, key, {});
                } else {
                    try p.index.refer(p.a, .{ .span = Span.of(p.text, frame.artifact), .key = key, .detail = coords });
                }
            }
        }
        // A property's own closing tag can jump back to its declaration
        // without appearing as an extra use of that property.
        if (closing) |tag| try p.index.refer(p.a, .{
            .span = Span.of(p.text, tag),
            .key = symbol.key,
            .detail = "Closing tag",
            .navigation_only = !std.mem.startsWith(u8, symbol.key, "tag:"),
        });
    }

    /// XML declarations, comments, CDATA and DTDs have no Maven model
    /// semantics. Skip them without ever reading external resources.
    fn skip(p: *Parser, open: []const u8, close: []const u8) !bool {
        if (!std.mem.startsWith(u8, p.text[p.i..], open)) return false;
        const end = std.mem.findPos(u8, p.text, p.i + open.len, close) orelse {
            try p.diagnose(.{ .start = p.i, .end = p.i + open.len }, "Unterminated XML markup");
            p.i = p.text.len;
            return true;
        };
        p.i = end + close.len;
        return true;
    }
    fn tagEnd(p: *Parser, from: usize, declaration: bool) ?usize {
        var j = from;
        var quote: u8 = 0;
        var square: usize = 0;
        while (j < p.text.len) : (j += 1) {
            const c = p.text[j];
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else switch (c) {
                '\'', '"' => quote = c,
                '[' => if (declaration) {
                    square += 1;
                },
                ']' => if (declaration) {
                    square -|= 1;
                },
                '>' => if (square == 0) return j,
                else => {},
            }
        }
        return null;
    }
    fn scan(p: *Parser) !void {
        p.i = m.contentStart(p.text);
        while (p.i < p.text.len) {
            if (p.index.symbols.items.len >= 16384 or p.index.links.items.len >= 65536) {
                if (p.layout) |layout| layout.discard = true;
                return;
            }
            if (p.text[p.i] != '<') {
                const end = std.mem.findScalarPos(u8, p.text, p.i, '<') orelse p.text.len;
                const raw = p.text[p.i..end];
                if (p.depth == 0 and std.mem.trim(u8, raw, spaces).len > 0)
                    try p.diagnose(Span.of(p.text, raw), "Text outside the XML root");
                if (p.layout) |layout| {
                    if (std.mem.trim(u8, raw, spaces).len != 0) {
                        p.preserve();
                    } else if (p.depth != 0 and p.stack[p.depth - 1].layout_children) {
                        for (raw, p.i..) |ch, j| if (ch == '\n') try layout.trailing(j);
                    }
                }
                try p.expressions(p.text[p.i..end]);
                p.i = end;
                continue;
            }
            if (try p.skip("<![CDATA[", "]]>")) {
                p.preserve();
                continue;
            }
            if (try p.skip("<!--", "-->") or try p.skip("<?", "?>")) continue;
            const start = p.i;
            const declaration = std.mem.startsWith(u8, p.text[start..], "<!");
            const closing = std.mem.startsWith(u8, p.text[start..], "</");
            const from = start + @as(usize, if (closing) 2 else 1);
            const end = p.tagEnd(from, declaration) orelse return p.diagnose(.{ .start = start, .end = start + 1 }, "Unterminated XML tag");
            p.i = end + 1;
            if (declaration) continue;
            var right = from;
            while (right < end and m.wordByte(p.text[right], ":.-")) right += 1;
            const tag = p.text[from..right];
            if (tag.len > 512 or !validName(tag)) {
                try p.diagnose(.{ .start = start, .end = p.i }, "Invalid XML tag");
                continue;
            }
            if (closing) {
                if (std.mem.trim(u8, p.text[right..end], spaces).len != 0)
                    try p.diagnose(Span.of(p.text, tag), "Unexpected text in closing tag");
                if (p.depth == 0 or !eq(u8, p.stack[p.depth - 1].tag, tag)) {
                    try p.diagnose(Span.of(p.text, tag), "Mismatched XML closing tag");
                    continue;
                }
                try p.finish(start, tag);
            } else {
                if (p.depth == p.stack.len) return p.diagnose(Span.of(p.text, tag), "POM nesting limit reached");
                const empty = p.text[end - 1] == '/';
                const attrs = p.text[right .. end - @as(usize, @intFromBool(empty))];
                if (!validAttributes(attrs)) try p.diagnose(Span.of(p.text, attrs), "Malformed XML attribute");
                try p.expressions(attrs);
                try p.appendTag(tag, p.i);
                if (empty) try p.finish(p.i, null);
            }
        }
        if (p.depth != 0) try p.diagnose(Span.of(p.text, p.stack[p.depth - 1].tag), "Unclosed XML element");
        if (p.parent_file.len != 0) {
            for (p.index.links.items) |*link| {
                if (link.file.len != 0 or p.properties.contains(link.key)) continue;
                if (!std.mem.startsWith(u8, link.key, "prop:") and !std.mem.startsWith(u8, link.key, "managed:")) continue;
                link.file = p.parent_file;
            }
        }
    }
};

pub fn parse(a: Allocator, _: []const u8, text: []const u8, index: *m.Index) ![]const u8 {
    var parser = Parser{ .a = a, .text = text, .index = index };
    try parser.scan();
    return parser.parent_file;
}

pub fn format(layout: *Indent) !void {
    var index = m.Index{};
    var parser = Parser{ .a = layout.a, .text = layout.lines.text, .index = &index, .layout = layout };
    try parser.scan();
    if (!parser.root_seen or index.diagnostics.items.len > 0) layout.discard = true;
}

/// Locate the nearest unclosed parent for a completion in a partially typed
/// tag. The index itself only contains complete XML tokens.
fn context(input: []const u8) []const u8 {
    var left = input[input.len -| 16384..];
    var depth: usize = 0;
    while (std.mem.findScalarLast(u8, left, '<')) |start| {
        const tail = left[start + 1 ..];
        left = left[0..start];
        const end = std.mem.findScalar(u8, tail, '>') orelse continue;
        if (end == 0 or tail[0] == '?' or tail[0] == '!' or tail[end - 1] == '/') continue;
        if (tail[0] == '/') {
            depth += 1;
        } else if (depth != 0) {
            depth -= 1;
        } else {
            const tag = tail[0 .. std.mem.findAny(u8, tail[0..end], spaces) orelse end];
            return tag;
        }
    }
    return "";
}
fn children(parent: []const u8) []const u8 {
    const pairs = [_]struct { []const u8, []const u8 }{
        .{ "project", root_elements },               .{ "dependencies", "dependency" },                                                                       .{ "dependency", dependency_elements },
        .{ "dependencyManagement", "dependencies" }, .{ "parent", "groupId artifactId version relativePath" },                                                .{ "build", "sourceDirectory testSourceDirectory outputDirectory resources filters plugins pluginManagement extensions finalName" },
        .{ "plugins", "plugin" },                    .{ "pluginManagement", "plugins" },                                                                      .{ "plugin", "groupId artifactId version configuration executions dependencies inherited extensions" },
        .{ "executions", "execution" },              .{ "execution", "id phase goals inherited configuration" },                                              .{ "goals", "goal" },
        .{ "exclusions", "exclusion" },              .{ "exclusion", "groupId artifactId" },                                                                  .{ "modules", "module" },
        .{ "profiles", "profile" },                  .{ "profile", "id activation properties dependencies dependencyManagement repositories build modules" }, .{ "properties", "project.build.sourceEncoding maven.compiler.release maven.compiler.source maven.compiler.target java.version" },
        .{ "repositories", "repository" },           .{ "repository", "id name url layout releases snapshots" },
    };
    for (pairs) |pair| if (eq(u8, parent, pair[0])) return pair[1];
    return elements;
}
pub fn complete(a: Allocator, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    const span = m.word(text, offset, ".-:");
    const prefix = text[span.start..offset];
    const before = text[0..span.start];
    if (std.mem.endsWith(u8, before, "${")) {
        for (index.symbols.items) |symbol| {
            if (!std.mem.startsWith(u8, symbol.key, "prop:")) continue;
            const key = symbol.key[5..];
            if (std.ascii.startsWithIgnoreCase(key, prefix)) try out.add(a, .{ .span = span, .label = key, .detail = symbol.detail, .kind = 6 });
        }
        return m.offerWords(a, out, span, prefix, automatic, 6, "Maven property");
    }
    const tag = context(before);
    const parent = localName(tag);
    if (std.mem.endsWith(u8, before, "</") and tag.len != 0) {
        if (std.ascii.startsWithIgnoreCase(tag, prefix)) try out.add(a, .{ .span = span, .label = tag, .detail = "Close element", .kind = 10 });
        return;
    }
    if (!std.mem.endsWith(u8, before, "<")) {
        if (eq(u8, parent, "scope")) return m.offerWords(a, out, span, prefix, "compile provided runtime test system import", 12, "Dependency scope");
        if (eq(u8, parent, "packaging")) return m.offerWords(a, out, span, prefix, "jar war pom ear maven-plugin bundle", 12, "Project packaging");
        if (member("optional inherited extensions", parent)) return m.offerWords(a, out, span, prefix, "true false", 12, "Boolean");
    }
    try m.offerWords(a, out, span, prefix, children(parent), 10, "Maven element");
}

test "POM properties and managed dependencies resolve without reading a repository" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\<?xml version="1.0"?>
        \\<!DOCTYPE project [<!ENTITY no "ignored">]>
        \\<project xmlns="http://maven.apache.org/POM/4.0.0">
        \\  <artifactId>demo</artifactId>
        \\  <properties><lib.version>1.0</lib.version></properties>
        \\  <dependencyManagement><dependencies><dependency>
        \\      <groupId>example</groupId><artifactId>core</artifactId><version>${lib.version}</version>
        \\  </dependency></dependencies></dependencyManagement>
        \\  <dependencies><dependency>
        \\      <groupId>example</groupId><artifactId>core</artifactId>
        \\  </dependency></dependencies>
        \\  <modules><module>参考</module></modules>
        \\  <!-- ${not.a.property} -->
        \\  <name><![CDATA[<not-an-element/>]]></name>
        \\</project>
    ;
    var index = m.Index{};
    _ = try parse(a, "pom.xml", text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    const prop_at = std.mem.findLast(u8, text, "lib.version").?;
    const prop = index.find(index.linkAt(prop_at).?.key).?;
    try t.expectEqualStrings("1.0", prop.detail);
    try t.expectEqualStrings("demo", index.find("prop:project.artifactId").?.detail);
    const managed = index.find(index.linkAt(std.mem.findLast(u8, text, "core").?).?.key).?;
    try t.expectEqualStrings("example:core", managed.name);
    try t.expectEqualStrings("${lib.version}", managed.detail);
    try t.expectEqualStrings("参考/pom.xml", index.linkAt(std.mem.find(u8, text, "参考").?).?.file);
    try t.expect(index.linkAt(std.mem.find(u8, text, "not.a.property").?) == null);
    try t.expectEqualStrings("project", index.find(index.linkAt(std.mem.findLast(u8, text, "project").?).?.key).?.name);
    var out = m.Completions{};
    try complete(a, text, prop_at + 5, &index, &out);
    try t.expectEqualStrings("lib.version", out.items.items[0].label);
}
test "POM contextual children, scopes, closing tags and malformed XML" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var index = m.Index{};
    _ = try parse(a, "pom.xml", "<project><version></v></project>", &index);
    try t.expect(index.diagnostics.items.len != 0);
    for ([_][]const u8{ "<project><dependencies><dep", "<project><dependency><scope>te", "<project><modules><module>app</module></mo" }, [_][]const u8{ "dependency", "test", "modules" }) |prefix, expected| {
        var out = m.Completions{};
        try complete(a, prefix, prefix.len, &index, &out);
        try t.expectEqualStrings(expected, out.items.items[0].label);
    }
}

test "Maven formatting only separates structural elements, retaining opaque contents and XML escapes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "<project><modelVersion>4.0.0</modelVersion><name>🌿&amp;X</name><modules><module>api</module></modules><build><plugins><plugin><configuration><x>  raw </x></configuration></plugin></plugins></build></project>";
    const opts = Indent.Options{ .insertSpaces = false, .insertFinalNewline = false };
    var layout = try Indent.init(a, try .init(a, text), opts);
    try format(&layout);
    const expected = "<project>\n\t<modelVersion>4.0.0</modelVersion>\n\t<name>🌿&amp;X</name>\n\t<modules>\n\t\t<module>api</module>\n\t</modules>\n\t<build>\n\t\t<plugins>\n\t\t\t<plugin>\n\t\t\t\t<configuration><x>  raw </x></configuration>\n\t\t\t</plugin>\n\t\t</plugins>\n\t</build>\n</project>";
    try t.expectEqualStrings(expected, try layout.applyForTest());
    var again = try Indent.init(a, try .init(a, expected), opts);
    try format(&again);
    try t.expectEqual(0, (try again.finish()).len);
}

test "Maven formatting preserves mixed content including text after elements, CDATA and xml:space" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const samples = [_][]const u8{
        "<project><name>x</name> and mixed text</project>",
        "<project><properties><x>text</x></properties><![CDATA[  x \n y ]]></project>",
        "<project xml:space=\"preserve\"><modules><module>x</module></modules></project>",
        "<project><name>oops</project>",
        "<project broken=value><name>x</name></project>",
        "<project><modules/></project extra>",
        "stray text<project><name>hello</name></project>",
    };
    for (samples) |sample| {
        var layout = try Indent.init(a, try .init(a, sample), .{ .insertFinalNewline = false });
        try format(&layout);
        try t.expectEqual(0, (try layout.finish()).len);
    }
}

test "Maven XML attributes retain quoted data, namespace prefixes and property links" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "\xef\xbb\xbf<?xml version='1.0'?>\r\n" ++
        "<m:project xmlns:m=\"urn:test\" xmlns:xsi='urn:schema' xsi:schemaLocation='a > b'>\r\n" ++
        "<m:properties><value>ok</value></m:properties><m:name ref = '${value}' /></m:project>";
    var index = m.Index{};
    _ = try parse(a, "pom.xml", text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    const property = index.linkAt(std.mem.findLast(u8, text, "value").?).?;
    try t.expectEqualStrings("ok", index.find(property.key).?.detail);
    var layout = try Indent.init(a, try .init(a, text), .{ .tabSize = 2, .insertSpaces = true });
    try format(&layout);
    const formatted = try layout.applyForTest();
    try t.expect(std.mem.find(u8, formatted, "xsi:schemaLocation='a > b'>\r\n  <m:properties>") != null);
    try t.expect(std.mem.find(u8, formatted, "<m:name ref = '${value}' />") != null);
}
