//! Integration checks run real servers, using only disposable editor snapshots
//! and generated fixtures under .zig-cache. With -Dproject-cache the actual
//! workspace's .zide directory receives the file and semantic indices.
const std = @import("std");
const Session = @import("lsp/session.zig");
const Client = Session.Client;
const Language = @import("languages/registry.zig").Language;
const Server = @import("languages/registry.zig").Server;
const Io = std.Io;
const path = std.fs.path;
const print = std.debug.print;
const assert = std.testing.expect;
const Kind = std.meta.Tag(Client.Answer);
const Tokens = @import("lsp/semantic_tokens.zig");
const Probe = struct {
    server: *Session,
    serial: u64 = 0,
    revision: u64 = 0,
    errors: ?usize = null,
    inspected: ?u64 = null,
    native_hints: bool = false,
    signatures: bool = false,
    semantic: Tokens.Modes = .{},
    fn sync(self: *Probe, file: []const u8, text: []const u8) !void {
        self.errors = null;
        self.revision += 1;
        try self.server.submit(.{ .update = .{ .uid = 1, .path = file, .text = text, .revision = self.revision } });
    }
    fn wait(self: *Probe, kind: Kind) !*Session.Result {
        return self.waitFor(kind, 95000);
    }
    fn waitFor(self: *Probe, kind: Kind, timeout_ms: i64) !*Session.Result {
        const io = self.server.io;
        const start = Io.Clock.awake.now(io).toMilliseconds();
        while (Io.Clock.awake.now(io).toMilliseconds() - start < timeout_ms) {
            if (self.server.poll()) |item| {
                const ans = item.data.answer;
                if (ans == .failure) {
                    defer item.destroy();
                    return ans.failure;
                }
                if (ans == .inspection and item.data.target.revision == self.revision and ans.inspection.len > 0)
                    self.inspected = item.data.target.ticket;
                if (ans == .diagnostics and item.data.target.uid != 1) {
                    item.destroy();
                    continue;
                }
                if (ans == .diagnostics and item.data.target.revision == self.revision) {
                    var total: usize = 0;
                    // Broken Markdown headings are warnings, not parse errors.
                    const severity: usize = if (self.server.opts.server == .markdown) 2 else 1;
                    for (ans.diagnostics) |d| if (d.severity <= severity) {
                        if (total == 0) print("  diagnostic: {s}\n", .{d.message});
                        total += 1;
                    };
                    self.errors = total;
                }
                if (std.meta.activeTag(ans) == kind and (kind == .ready or (item.data.target.revision == self.revision and (kind == .diagnostics or item.data.target.ticket == self.serial)))) return item;
                item.destroy();
            } else {
                if (self.server.done.isSet()) return error.ServerStopped;
                const remaining = timeout_ms - (Io.Clock.awake.now(io).toMilliseconds() - start);
                try self.server.results.readable.waitTimeout(io, @import("lsp/transport.zig").timeout(@max(1, remaining)));
            }
        }
        return error.TestTimeout;
    }
    fn request(self: *Probe, action: Client.Action, offset: usize, query: []const u8) !*Session.Result {
        self.serial += 1;
        try self.server.submit(.{ .request = .{ .action = action, .target = .{ .uid = 1, .revision = self.revision, .offset = offset, .ticket = self.serial }, .query = query } });
        return self.wait(switch (action) {
            .definition => .definition,
            .completion => .completion,
            .hover => .hover,
            .symbols => .symbols,
            .formatting => .formatting,
            .rename => .rename,
            .references, .counterpart, .declaration, .implementation => .references,
        });
    }
    // Submit both without polling in between. Either reply may arrive first,
    // but a pointer hover must never cancel the foreground definition.
    fn inspectDuringDefinition(self: *Probe, at: usize) !*Session.Result {
        self.serial += 1;
        const target = Client.Target{ .uid = 1, .revision = self.revision, .offset = at, .ticket = self.serial };
        try self.server.submit(.{ .request = .{ .action = .definition, .target = target } });
        try self.server.submit(.{ .inspect = target });
        const result = try self.wait(.definition);
        errdefer result.destroy();
        if (self.inspected != self.serial) {
            const inspection = try self.waitFor(.inspection, 9000);
            inspection.destroy();
        }
        try assert(self.inspected == self.serial);
        return result;
    }
    fn ready(self: *Probe) !void {
        const answer = try self.wait(.ready);
        defer answer.destroy();
        self.native_hints = answer.data.answer.ready.inlay;
        self.signatures = answer.data.answer.ready.signatures;
        self.semantic = answer.data.answer.ready.semantic;
        print("  parameters: native={any}, signatureHelp={any}\n", .{ self.native_hints, self.signatures });
        print("  ready: {s}\n", .{answer.data.answer.ready.database orelse self.server.opts.server.label()});
    }
    fn requestTokens(self: *Probe, text: []const u8, partial: bool) !void {
        self.serial += 1;
        try self.server.submit(.{ .semantic = .{
            .target = .{ .uid = 1, .revision = self.revision, .ticket = self.serial },
            .range = if (partial) .{ .start = .{ .line = 0, .character = 0 }, .end = try @import("lsp/protocol.zig").position(text, text.len) } else null,
        } });
    }
    fn verifyTokens(self: *Probe, text: []const u8, via: Tokens.Method) !void {
        const msg = try self.waitFor(.semantic, 15000);
        defer msg.destroy();
        const reply = msg.data.answer.semantic orelse return error.InvalidSemanticResponse;
        print("  semantic {s} · {d} spans · edits={any}\n", .{ @tagName(reply.method), reply.spans.len, reply.patched });
        try assert(reply.method == via);
        var parameter = false;
        var function = false;
        var last: usize = 0;
        for (reply.spans) |span| {
            try assert(span.start >= last and span.end <= text.len and span.end > span.start);
            last = span.end;
            const slice = text[span.start..span.end];
            if (std.mem.eql(u8, slice, "frames") and span.role == .parameter) parameter = true;
            if (std.mem.eql(u8, slice, "duration") and span.role == .function) function = true;
        }
        if (!parameter or !function) {
            for (reply.spans) |s| print("    {s} · {s}\n", .{ text[s.start..s.end], @tagName(s.role) });
            return error.MissingSemanticRole;
        }
    }
    fn checkHints(self: *Probe, file: []const u8, text: []const u8) !void {
        const Inlay = @import("lsp/inlay.zig");
        const ranges = [_]Inlay.Range{.{ .start = .{ .line = 0, .character = 0 }, .end = try @import("lsp/protocol.zig").position(text, text.len) }};
        var calls: [Inlay.Call.max_calls]Inlay.Call = undefined;
        var doc = try @import("editor/document.zig").init(self.server.a, file, text);
        defer doc.deinit();
        try doc.index.update(&doc);
        self.serial += 1;
        try self.server.submit(.{ .hints = .{
            .target = .{ .uid = 1, .revision = self.revision, .ticket = self.serial },
            .ranges = &ranges,
            .calls = if (self.native_hints) &.{} else @import("lsp/python_calls.zig").collect(&calls, &doc, &ranges),
        } });
        const msg = try self.wait(.hints);
        defer msg.destroy();
        const hints = msg.data.answer.hints orelse return error.InlayRequestFailed;
        print("  hints ({d})", .{hints.len});
        for (hints) |hint| print(" {s} at {d}:{d}", .{ hint.name, hint.position.line, hint.position.character });
        print("\n", .{});
        const language = Language.detect(file);
        const expected: []const []const u8 = switch (language) {
            .python, .c => &.{"x"},
            else => &.{ "width", "height" },
        };
        try assert(expected.len == hints.len);
        for (expected, hints) |name, hint| {
            try assert(hint.kind == .parameter);
            try assert(std.mem.eql(u8, name, hint.name));
            const byte = try @import("lsp/protocol.zig").byteOffset(text, hint.position);
            try assert(byte < text.len and std.ascii.isDigit(text[byte]));
        }
        const inferred = std.mem.find(u8, text, "total") orelse return;
        const expected_type: []const u8 = switch (language) {
            .zig, .rust => ": i32",
            .typescript => ": number",
            .go => "int",
            else => ": int",
        };
        self.serial += 1;
        try self.server.submit(.{ .hints = .{
            .target = .{ .uid = 1, .revision = self.revision, .ticket = self.serial },
            .ranges = &ranges,
            .features = .{ .parameters = false, .types = true },
        } });
        const types = try self.wait(.hints);
        defer types.destroy();
        var found = false;
        for (types.data.answer.hints orelse return error.InlayRequestFailed) |hint| {
            try assert(hint.kind == .type_hint);
            const byte = try @import("lsp/protocol.zig").byteOffset(text, hint.position);
            if (byte == inferred + "total".len and std.mem.eql(u8, hint.name, expected_type)) found = true;
        }
        try assert(found);
        print("  inferred type for total = {s}\n", .{std.mem.trimStart(u8, expected_type, ": ")});
    }
    fn checkErrors(self: *Probe, want_errors: bool) !void {
        if (self.errors == null) (try self.wait(.diagnostics)).destroy();
        // Some push providers publish the syntax and schema reports
        // separately, without document versions. Wait for the final report.
        const io = self.server.io;
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + 5000;
        while ((self.errors.? != 0) != want_errors) {
            const remaining = deadline - Io.Clock.awake.now(io).toMilliseconds();
            if (remaining <= 0) return error.WrongDiagnostics;
            (self.waitFor(.diagnostics, remaining) catch |err| switch (err) {
                error.Timeout, error.TestTimeout => return error.WrongDiagnostics,
                else => return err,
            }).destroy();
        }
    }
    fn symbols(self: *Probe, file: []const u8, name: []const u8) !void {
        const answer = try self.request(.symbols, 0, name);
        defer answer.destroy();
        for (answer.data.answer.symbols) |hit| {
            if (Client.samePath(hit.path, file) and std.ascii.findIgnoreCase(hit.name, name) != null) {
                print("  symbol {s} on line {d}\n", .{ hit.name, hit.position.line + 1 });
                return;
            }
        }
        return error.MissingDocumentSymbol;
    }
    fn definition(self: *Probe, at: usize, basename: []const u8, line: usize) !void {
        const answer = try self.request(.definition, at, "");
        defer answer.destroy();
        const loc = answer.data.answer.definition;
        print("  definition {s}:{d}\n", .{ path.basename(loc.path), loc.position.line + 1 });
        try assert(std.ascii.eqlIgnoreCase(path.basename(loc.path), basename));
        try assert(loc.position.line + 1 == line);
    }
    fn hover(self: *Probe, at: usize) !void {
        const answer = try self.request(.hover, at, "");
        defer answer.destroy();
        const text = answer.data.answer.hover;
        try assert(text.len > 0 and std.mem.find(u8, text, "base64,") == null);
        print("  hover {d} bytes\n", .{text.len});
    }
    fn references(self: *Probe, at: usize, minimum: usize) !void {
        const answer = try self.request(.references, at, "");
        defer answer.destroy();
        const count = answer.data.answer.references.len;
        print("  references {d}\n", .{count});
        try assert(count >= minimum);
    }
    fn complete(self: *Probe, file: []const u8, source: []const u8, offset: usize, expected: []const u8) !void {
        try self.sync(file, source);
        const answer = try self.request(.completion, offset, "");
        defer answer.destroy();
        const entries = answer.data.answer.completion;
        for (entries) |edit| {
            if (std.mem.find(u8, edit.insert, expected) == null) continue;
            try assert(edit.from <= offset and edit.to >= offset and edit.to <= source.len);
            try assert(std.mem.find(u8, edit.insert, "$0") == null);
            if (std.mem.eql(u8, expected, "background-color")) {
                try assert(edit.from == 9 and edit.to == 21);
                const stop = edit.selection orelse return error.MissingEditableStop;
                try assert(stop.start == 18 and stop.end == 18);
            }
            print("  completion {s} ({d} choices)\n", .{ edit.insert, entries.len });
            return;
        }
        print("  missing completion {s} ({d} choices)\n", .{ expected, entries.len });
        return error.WrongCompletion;
    }
};

pub fn main(proc: std.process.Init) !void {
    const a = proc.arena.allocator();
    const cwd = try std.process.currentPathAlloc(proc.io, a);
    if (proc.environ_map.get("ZIDE_LSP_SUITE")) |suite| {
        if (std.mem.eql(u8, suite, "reflection")) return checkReflection(proc, cwd);
        if (std.mem.eql(u8, suite, "rename")) return checkRename(proc, cwd);
        if (std.mem.eql(u8, suite, "semantic")) return checkSemantics(proc, cwd);
        if (std.mem.eql(u8, suite, "ir")) return checkIrSources(proc, cwd, proc.environ_map.get("ZIDE_LLVM_ROOT") orelse return error.MissingLlvmRoot);
        if (std.mem.eql(u8, suite, "native")) return nativeServers(proc, cwd);
        if (std.mem.eql(u8, suite, "sdk")) return sdkServers(proc, cwd);
        if (std.mem.eql(u8, suite, "formatting")) return checkFormatting(proc, cwd);
        return error.InvalidLanguageSuite;
    }
    if (proc.environ_map.get("ZIDE_LLVM_ROOT")) |root| return benchmark(proc, cwd, try Io.Dir.cwd().realPathFileAlloc(proc.io, root, a));
    try checkSemantics(proc, cwd);
    try nativeServers(proc, cwd);
    try sdkServers(proc, cwd);
    try checkFormatting(proc, cwd);
    try documentServers(proc, cwd);
    const fixtures = [_]struct { name: []const u8, text: []const u8, needle: []const u8, broken: []const u8 }{
        .{ .name = "demo.zig", .text = "fn numberSum(width: i32, height: i32) i32 { return width + height; }\npub fn calc() i32 { const total = numberSum(3, 5); return total; }\n", .needle = "numberSum", .broken = "const invalid = ;\n" },
        .{ .name = "math.c", .text = "int numberSum(int x) { return x+2; }\nint use(void) { return numberSum(4); }\n", .needle = "numberSum", .broken = "int z = ;\n" },
        .{ .name = "math.cpp", .text = "struct Item { int numberSum(int width, int height) { return width * height; } };\nint use(Item &i) { auto total = i.numberSum(5, 6); return total; }\n", .needle = "numberSum", .broken = "int z = ;\n" },
        .{ .name = "demo.py", .text = "def number_sum(x: int) -> int:\n    return x + 2\n\nprint(number_sum(5))\n", .needle = "number_sum", .broken = "def f(:\n" },
        .{ .name = "Demo.java", .text = "public class Demo {\n    int numberSum(int width, int height) { return width + height; }\n    int use() { var total = numberSum(4, 7); return total; }\n}\n", .needle = "numberSum", .broken = "public class Demo { int x = ; }\n" },
    };
    for (fixtures) |fixture| {
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", path.extension(fixture.name)[1..] });
        const file = try path.join(a, &.{ root, fixture.name });
        const s = Language.detect(file).server() orelse return error.UnsupportedLanguage;
        print("LSP {s}\n", .{file});
        try Io.Dir.cwd().createDirPath(proc.io, root);
        try Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = file, .data = fixture.text });
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = s, .inherited = proc.environ_map, .background = false, .cache = if (s == .jdtls) try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "jvm-single" }) else null });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, fixture.text);
        try probe.ready();
        try probe.checkErrors(false);
        try probe.checkHints(file, fixture.text);
        const at = std.mem.findLast(u8, fixture.text, fixture.needle).?;
        const def = try probe.inspectDuringDefinition(at + 2);
        defer def.destroy();
        print("  definition {s} line {d}\n", .{ def.data.answer.definition.path, def.data.answer.definition.position.line + 1 });
        try assert(std.ascii.eqlIgnoreCase(path.basename(def.data.answer.definition.path), fixture.name));
        try assert(def.data.answer.definition.position.line == if (s == .jdtls) @as(usize, 1) else 0);
        const hover = try probe.request(.hover, at + 1, "");
        defer hover.destroy();
        try assert(hover.data.answer.hover.len != 0);
        const refs = try probe.request(.references, at + 2, "");
        defer refs.destroy();
        try assert(refs.data.answer.references.len >= 1);
        const edited = try std.mem.concat(a, u8, &.{ fixture.text[0 .. at + 5], fixture.text[at + fixture.needle.len ..] });
        try probe.sync(file, edited);
        const matches = try probe.request(.completion, at + 5, "");
        defer matches.destroy();
        const found = for (matches.data.answer.completion) |m| {
            if (std.mem.startsWith(u8, m.insert, fixture.needle)) break true;
        } else false;
        print("  hover, {d} references, {d} completions (found={any})\n", .{ refs.data.answer.references.len, matches.data.answer.completion.len, found });
        try assert(found);
        try probe.sync(file, fixture.broken);
        try probe.checkErrors(true);
        try probe.sync(file, fixture.text);
        try probe.checkErrors(false);
        try session.submit(.{ .close = 1 });
        print("  diagnostic recovery OK\n", .{});
    }
    try unbuiltCpp(proc, cwd);
    try projects(proc, cwd);
    try zigStd(proc, cwd);
    try customPaths(proc, cwd);
}

fn checkSemantics(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    for ([_]struct { name: []const u8, source: []const u8 }{
        .{ .name = "example.cpp", .source = "/* 采样🎛 */ int duration(int frames) { return frames / 48; }\nint use() { return duration(48); }\n" },
        .{ .name = "example.zig", .source = "fn duration(frames: u32) u32 { return frames / 48; }\npub fn use() u32 { return duration(48); }\n" },
    }) |case| {
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "semantic", path.extension(case.name)[1..] });
        const file = try path.join(a, &.{ root, case.name });
        try Io.Dir.cwd().createDirPath(proc.io, root);
        try Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = file, .data = case.source });
        const server = Language.detect(file).server().?;
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = server, .inherited = proc.environ_map, .background = false });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, case.source);
        try probe.ready();
        const modes = probe.semantic;
        print("  semantic {s} full={any} delta={any} range={any}\n", .{ @tagName(server), modes.full, modes.delta, modes.range });
        if (!modes.enabled()) {
            try assert(server != .clangd);
            continue;
        }
        const initial: Tokens.Method = if (modes.full) .full else .range;
        try probe.requestTokens(case.source, !modes.full);
        try probe.verifyTokens(case.source, initial);
        // Check the ordinary edit separately. Cancelling an in-flight request
        // may evict a server's previous resultId and force a full reply.
        const edited = try std.mem.concat(a, u8, &.{ "// 音频🙂\n", case.source });
        const next: Tokens.Method = if (modes.delta) .delta else initial;
        print("  semantic edit\n", .{});
        try probe.sync(file, edited);
        try probe.requestTokens(edited, !modes.full);
        try probe.verifyTokens(edited, next);
        // Undo while another request is pending. Only the latest version can
        // supply the spans, whether the server sends edits or a replacement.
        print("  semantic undo with pending request\n", .{});
        try probe.requestTokens(edited, !modes.full);
        try probe.sync(file, case.source);
        try probe.requestTokens(case.source, !modes.full);
        try probe.verifyTokens(case.source, next);
        if (modes.range) {
            try probe.requestTokens(case.source, true);
            try probe.verifyTokens(case.source, .range);
        }
        try session.submit(.{ .close = 1 });
        try probe.sync(file, case.source);
        try probe.requestTokens(case.source, !modes.full);
        try probe.verifyTokens(case.source, initial);
        print("  semantic {s} edit, cancellation and reopen OK\n", .{case.name});
    }
}

/// Use one real subprocess per document language. Do not run CMake or build
/// any project. The file on disk remains valid while unsaved edits break it.
fn documentServers(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const dir = Io.Dir.cwd();
    const cases = [_]struct {
        name: []const u8,
        text: []const u8,
        symbol: []const u8,
        broken: []const u8,
    }{
        .{ .name = "build.zig.zon", .text = ".{ .name = .tiny, .version = \"1.0.0\", .paths = .{\"build.zig\"}, .dependencies = .{} }\n", .symbol = "version", .broken = ".{ .version = , }\n" },
        .{ .name = "settings.toml", .text = "[server]\nport = 8080\nactive = true\n", .symbol = "port", .broken = "[server]\nport = \n" },
        .{ .name = "site.css", .text = ":root { --brand: #332211; }\n.title { color: var(--brand); }\n", .symbol = "title", .broken = ".title { color: ; }\n" },
        .{ .name = "index.html", .text = "<link rel=\"stylesheet\" href=\"site.css\">\n<div class=\"box\">Hi</div>\n", .symbol = "div", .broken = "<style>.box { color: ; }</style>\n" },
        .{ .name = "app.yml", .text = "defaults: &base\n  port: 3000\nservice: *base\n", .symbol = "port", .broken = "value: [1,\n" },
        .{ .name = "report.xml", .text = "<root><item id=\"1\">One</item></root>\n", .symbol = "item", .broken = "<root><item></root>\n" },
        .{ .name = "CMakeLists.txt", .text = "cmake_minimum_required(VERSION 3.20)\nproject(Probe)\nset(GREETING \"hi\")\nmessage(STATUS \"${GREETING}\")\n", .symbol = "GREETING", .broken = "set(BROKEN \n" },
        .{ .name = "example.json", .text = "{\n  \"defs\": {\"answer\": 42},\n  \"ref\": {\"$ref\": \"#/defs/answer\"},\n  \"items\": [{\"enabled\": true}, {\"en\": false}]\n}\n", .symbol = "answer", .broken = "{\"answer\": }\n" },
        .{ .name = "README.md", .text = "# Guide\n\n## Installation\n\n[Start](#installation)\n", .symbol = "Installation", .broken = "# Guide\n\n[Start](#missing)\n" },
        .{ .name = "main.asm", .text = "entry:\n    mov eax, 7\n    jmp done\ndone:\n    ret\n", .symbol = "done", .broken = "done:\n    ret\ndone:\n    ret\n" },
    };
    for (cases) |case| {
        const lang = Language.detect(case.name);
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "documents", @tagName(lang) });
        const file = try path.join(a, &.{ root, case.name });
        try dir.createDirPath(proc.io, root);
        try dir.writeFile(proc.io, .{ .sub_path = file, .data = case.text });
        if (lang == .html) try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "site.css" }), .data = ".box { color: red; }\n" });
        if (lang == .zon) {
            try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "main.zig" }), .data = "const Config = struct { port: u16, label: []const u8 };\npub const settings: Config = @import(\"settings.zon\");\n" });
            try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "settings.zon" }), .data = ".{ .port = 7, .label = \"demo\" }\n" });
        }
        print("LSP {s}\n", .{file});
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = lang.server() orelse return error.UnsupportedLanguage, .inherited = proc.environ_map, .background = false });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, case.text);
        try probe.ready();
        try probe.checkErrors(false);
        try probe.symbols(file, case.symbol);
        switch (lang) {
            .zon => {
                try probe.hover(22);
                try probe.definition(22, case.name, 1);
                try probe.complete(file, ".{ .ver }\n", 7, "version");
            },
            .toml => {
                const scalar = "[server]\nactive = tr";
                try probe.complete(file, scalar ++ "\n", scalar.len, "true");
                const sibling = "[server.dev]\nport = 8080\n[server.prod]\npo";
                try probe.complete(file, sibling ++ "\n", sibling.len, "port");
            },
            .css => {
                try probe.definition(std.mem.findLast(u8, case.text, "--brand").? + 3, case.name, 1);
                try probe.hover(std.mem.find(u8, case.text, "color").? + 2);
                try probe.complete(file, ".title { background-c }\n", 21, "background-color");
            },
            .html => {
                try probe.definition(std.mem.find(u8, case.text, "site.css").? + 1, "site.css", 1);
                try probe.hover(std.mem.find(u8, case.text, "<div").? + 2);
                try probe.complete(file, "<di\n", 3, "div");
            },
            .yaml => {
                try probe.definition(std.mem.find(u8, case.text, "*base").? + 3, case.name, 2);
                try probe.hover(std.mem.find(u8, case.text, "*base").? + 3);
                const partial = "defaults: &base\n  port: 3000\nservice: *ba";
                try probe.complete(file, partial ++ "\n", partial.len, "base");
            },
            .xml => try probe.complete(file, "<root><item></\n", 14, "/item>"),
            .cmake => {
                try probe.definition(std.mem.findLast(u8, case.text, "GREETING").? + 2, case.name, 3);
                try probe.hover(std.mem.find(u8, case.text, "set(").? + 1);
                try probe.complete(file, "set(GREETING \"hi\")\nmessage(STATUS \"${GRE}\")\n", "set(GREETING \"hi\")\nmessage(STATUS \"${GRE".len, "GREETING");
            },
            .json => {
                try probe.hover(std.mem.find(u8, case.text, "answer").? + 2);
                try probe.definition(std.mem.findLast(u8, case.text, "answer").? + 2, case.name, 2);
                try probe.references(std.mem.find(u8, case.text, "answer").? + 2, 2);
                try probe.complete(file, case.text, std.mem.find(u8, case.text, "\"en\"").? + 3, "enabled");
            },
            .markdown => {
                try probe.definition(std.mem.find(u8, case.text, "#installation").? + 3, case.name, 3);
                try probe.references(std.mem.find(u8, case.text, "Installation").? + 2, 2);
                const partial = "# Guide\n\n## Installation\n\n[Start](#ins";
                try probe.complete(file, partial ++ ")\n", partial.len, "installation");
            },
            .assembly => {
                try probe.definition(std.mem.find(u8, case.text, "done").? + 1, case.name, 4);
                try probe.references(std.mem.findLast(u8, case.text, "done").? + 1, 2);
                try probe.hover(std.mem.find(u8, case.text, "mov").? + 1);
                try probe.complete(file, "entry:\n    mo\n", "entry:\n    mo".len, "mov");
            },
            else => unreachable,
        }
        try probe.sync(file, case.broken);
        try probe.checkErrors(true);
        try probe.sync(file, case.text);
        try probe.checkErrors(false);
        print("  unsaved diagnostic recovery OK\n", .{});
        try checkRelatedFiles(a, &probe, root, lang);
        try session.submit(.{ .close = 1 });
    }
}

fn checkRelatedFiles(a: std.mem.Allocator, probe: *Probe, root: []const u8, lang: Language) !void {
    switch (lang) {
        .zon => {
            const file = try path.join(a, &.{ root, "settings.zon" });
            try probe.sync(file, ".{ .port = 7, .label = \"demo\" }\n");
            try probe.checkErrors(false);
            try probe.definition(5, "main.zig", 1);
            try probe.references(5, 2);
            try probe.complete(file, ".{ .po }\n", 6, "port");
        },
        .cmake => {
            const file = try path.join(a, &.{ root, "support.cmake" });
            const text = "set(MESSAGE_TEXT \"Hello\")\nmessage(STATUS \"${MESSAGE_TEXT}\")\n";
            try probe.sync(file, text);
            try probe.checkErrors(false);
            try probe.definition(std.mem.findLast(u8, text, "MESSAGE_TEXT").? + 2, "support.cmake", 1);
        },
        .yaml => {
            const file = try path.join(a, &.{ root, "offline.yaml" });
            try probe.sync(file, "# yaml-language-server: $schema=http://127.0.0.1:1/schema.json\nvalue: 1\n");
            const report = try probe.waitFor(.diagnostics, 10000);
            defer report.destroy();
            for (report.data.answer.diagnostics) |item| {
                if (std.mem.find(u8, item.message, "Zide disabled external YAML schemas") != null) break;
            } else return error.SchemaWasNotIntercepted;
            try probe.sync(file, "value: 1\n");
            try probe.checkErrors(false);
            print("  remote schema handled offline\n", .{});
        },
        .json, .markdown => {
            // A second, dirty document takes precedence over its disk version.
            const json = lang == .json;
            const name = if (json) "data.jsonc" else "guide 文.markdown";
            const target = try path.join(a, &.{ root, name });
            try Io.Dir.cwd().writeFile(probe.server.io, .{ .sub_path = target, .data = if (json) "{}\n" else "# Other\n" });
            const other = if (json) "// metadata\n{\n  \"answer\": 42,\n}\n" else "# Guide\n\n## Installation\n";
            try probe.server.submit(.{ .update = .{ .uid = 2, .revision = 1, .path = target, .text = other } });
            const current = try path.join(a, &.{ root, if (json) "tsconfig.json" else "start.md" });
            const link = if (json) "// comment\n{\"$ref\":\"data.jsonc#/answer\",}\n" else "[go](guide%20文.markdown#installation)\n";
            try probe.sync(current, link);
            try probe.checkErrors(false);
            const at = std.mem.find(u8, link, if (json) "answer" else "installation").? + 1;
            try probe.definition(at, name, 3);
            try probe.references(at, 2);
            try probe.server.submit(.{ .close = 2 });
            if (probe.request(.definition, at, "")) |unexpected| {
                unexpected.destroy();
                return error.ClosedDocumentStillVisible;
            } else |err| if (err != error.NoDefinition) return err;
        },
        .assembly => {
            const text = "1: movq %rax, %r8\n   jne 1b\n   jmp 1f\n1: ret\n";
            const file = try path.join(a, &.{ root, "main.S" });
            try probe.sync(file, text);
            try probe.checkErrors(false);
            try probe.definition(std.mem.find(u8, text, "1b").?, "main.S", 1);
            try probe.definition(std.mem.find(u8, text, "1f").?, "main.S", 4);
        },
        else => {},
    }
}

fn customPaths(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const dir = Io.Dir.cwd();
    const fixtures = [_]struct { name: []const u8, helper: []const u8, source: []const u8, code: []const u8 }{
        .{ .name = "main.c", .helper = "outside.h", .source = "#include <outside.h>\nint f(void){return outsideValue(1);}\n", .code = "static inline int outsideValue(int n) { return n; }\n" },
        .{ .name = "main.cpp", .helper = "outside.hpp", .source = "#include <outside.hpp>\nint f(){return outsideValue(1);}\n", .code = "inline int outsideValue(int n) { return n; }\n" },
        .{ .name = "main.py", .helper = "outside.py", .source = "import outside\nprint(outside.outsideValue(1))\n", .code = "def outsideValue(n: int) -> int: return n\n" },
        .{ .name = "main.zig", .helper = "std/std.zig", .source = "const std = @import(\"std\");\npub fn f() i32 { return std.outsideValue(1); }\n", .code = "pub fn outsideValue(n: i32) i32 { return n; }\n" },
    };
    const base = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "custom paths" });
    const lib = try path.join(a, &.{ base, "依赖库 external" });
    try dir.createDirPath(proc.io, try path.join(a, &.{ lib, "std" }));
    for (fixtures) |fixture| {
        const lang = Language.detect(fixture.name);
        const root = try path.join(a, &.{ base, @tagName(lang) });
        try dir.createDirPath(proc.io, root);
        const file = try path.join(a, &.{ root, fixture.name });
        const helper = try path.resolveAlloc(a, &.{ lib, fixture.helper });
        try dir.writeFile(proc.io, .{ .sub_path = file, .data = fixture.source });
        try dir.writeFile(proc.io, .{ .sub_path = helper, .data = fixture.code });
        if (lang == .cpp) {
            const db = try std.json.Stringify.valueAlloc(a, .{.{ .directory = root, .file = file, .command = "clang++ -std=c++20 -c main.cpp" }}, .{});
            try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "compile_commands.json" }), .data = db });
        }
        print("LSP configured path {s}\n", .{fixture.name});
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = lang.server() orelse return error.UnsupportedLanguage, .inherited = proc.environ_map, .background = false, .paths = switch (lang) {
            .c => .{ .c_includes = &.{lib} },
            .cpp => .{ .cpp_system = &.{lib} },
            .python => .{ .python_imports = &.{lib} },
            .zig => .{ .zig_lib = &.{lib} },
            else => unreachable,
        } });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, fixture.source);
        try probe.ready();
        try probe.checkErrors(false);
        const def = try probe.request(.definition, std.mem.findLast(u8, fixture.source, "outsideValue").? + 1, "");
        defer def.destroy();
        try assert(Client.samePath(helper, def.data.answer.definition.path));
        print("  {s} -> {s} OK\n", .{ fixture.name, def.data.answer.definition.path });
    }

    // The pinned JDT LS distribution already contains this dependency.
    const lib_jar = try path.join(a, &.{ cwd, "tools", "lsp", "jdtls-1.64.0", "plugins", "com.google.gson_2.15.0.jar" });
    _ = dir.statFile(proc.io, lib_jar, .{}) catch return;
    const java = try path.join(a, &.{ base, "java" });
    const folder = try path.join(a, &.{ java, "src" });
    try dir.createDirPath(proc.io, folder);
    const source = "import com.google.gson.Gson;\npublic class JsonTest { String format() {return new Gson().toJson(1);} }\n";
    const file = try path.join(a, &.{ folder, "JsonTest.java" });
    try dir.writeFile(proc.io, .{ .sub_path = file, .data = source });
    print("LSP configured classpath (JAR, no build)\n", .{});
    const session = try Session.start(proc.gpa, proc.io, .{ .root = java, .server = .jdtls, .inherited = proc.environ_map, .cache = try path.join(a, &.{ base, "jvm" }), .paths = .{ .java_libraries = &.{lib_jar}, .java_runtime = if (proc.environ_map.get("JAVA_HOME")) |home| &.{home} else &.{} } });
    defer session.destroy();
    var probe = Probe{ .server = session };
    try probe.sync(file, source);
    try probe.ready();
    try probe.checkErrors(false);
    const hover = try probe.request(.hover, std.mem.find(u8, source, "toJson").? + 1, "");
    defer hover.destroy();
    try assert(std.mem.find(u8, hover.data.answer.hover, "Gson") != null);
    print("  JsonTest.java -> Gson.toJson OK\n", .{});
}

fn projects(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const dir = Io.Dir.cwd();
    const fixtures = [_]struct { name: []const u8, helper: []const u8, source: []const u8, code: []const u8 }{
        .{ .name = "caller.zig", .helper = "counter.zig", .source = "const counter = @import(\"counter.zig\");\npub fn call() i32 { return counter.addCount(3); }\n", .code = "pub fn addCount(n: i32) i32 { return n + 3; }\n" },
        .{ .name = "call.c", .helper = "Counter.h", .source = "#include \"Counter.h\"\nint run(void) {return addCount(2);}\n", .code = "static inline int addCount(int n) {return n+2;}\n" },
        .{ .name = "call.cpp", .helper = "Counter.hpp", .source = "#include \"Counter.hpp\"\nint run() {return counter::addCount(3);}\n", .code = "namespace counter { inline int addCount(int n) {return n+3;} }\n" },
        .{ .name = "call.py", .helper = "counter.py", .source = "import counter\nprint(counter.addCount(3))\n", .code = "def addCount(n: int) -> int:\n    return n + 3\n" },
        .{ .name = "Main.java", .helper = "Counter.java", .source = "package sample;\npublic class Main { int run() { return Counter.addCount(3); } }\n", .code = "package sample;\npublic class Counter { public static int addCount(int n) {return n+3;} }\n" },
        .{ .name = "Plain.java", .helper = "Counter.java", .source = "package sample;\npublic class Plain { int run() { return Counter.addCount(3); } }\n", .code = "package sample;\npublic class Counter { public static int addCount(int n) {return n+3;} }\n" },
    };
    for (fixtures) |fixture| {
        const s = Language.detect(fixture.name).server() orelse return error.UnsupportedLanguage;
        const plain = std.mem.eql(u8, fixture.name, "Plain.java");
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "跨文件 fixture", if (plain) "no java build" else path.extension(fixture.name)[1..] });
        const folder = if (s == .jdtls) try path.join(a, &.{ root, "src", "sample" }) else root;
        try dir.createDirPath(proc.io, folder);
        if (s == .jdtls and !plain) {
            try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, ".project" }), .data =
                \\<?xml version="1.0" encoding="UTF-8"?>
                \\<projectDescription><name>ZideSample</name><projects/><buildSpec><buildCommand><name>org.eclipse.jdt.core.javabuilder</name><arguments/></buildCommand></buildSpec><natures><nature>org.eclipse.jdt.core.javanature</nature></natures></projectDescription>
            });
            try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, ".classpath" }), .data =
                \\<?xml version="1.0" encoding="UTF-8"?>
                \\<classpath><classpathentry kind="src" path="src"/><classpathentry kind="con" path="org.eclipse.jdt.launching.JRE_CONTAINER"/><classpathentry kind="output" path="bin"/></classpath>
            });
        }
        const file = try path.join(a, &.{ folder, fixture.name });
        const helper = try path.join(a, &.{ folder, fixture.helper });
        try dir.writeFile(proc.io, .{ .sub_path = file, .data = fixture.source });
        try dir.writeFile(proc.io, .{ .sub_path = helper, .data = fixture.code });
        print("LSP cross-file {s}\n", .{fixture.name});
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = s, .inherited = proc.environ_map, .background = false, .cache = if (s == .jdtls) try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", if (plain) "jvm-folder" else "jvm-package" }) else null });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, fixture.source);
        try probe.ready();
        try probe.checkErrors(false);
        const def = try probe.request(.definition, std.mem.findLast(u8, fixture.source, "addCount").? + 1, "");
        defer def.destroy();
        try assert(Client.samePath(helper, def.data.answer.definition.path));
        print("  {s} -> {s} OK\n", .{ fixture.name, fixture.helper });
        // zig-analyzer uses live AstGen diagnostics with build-on-save off.
        const invalid = if (s == .zig_analyzer) try std.mem.replaceOwned(u8, a, fixture.source, "call()", "call(unused: i32)") else try std.mem.replaceOwned(u8, a, fixture.source, "addCount(", "addCount(\"wrong\", ");
        try probe.sync(file, invalid);
        try probe.checkErrors(true);
        try probe.sync(file, fixture.source);
        try probe.checkErrors(false);
        try session.submit(.{ .close = 1 });
    }
}

fn unbuiltCpp(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "without-build" });
    const dir = Io.Dir.cwd();
    for ([_][]const u8{ "include", "src", "lib" }) |sub| try dir.createDirPath(proc.io, try path.join(a, &.{ root, sub }));
    const file = try path.join(a, &.{ root, "src", "main.cpp" });
    const header = try path.join(a, &.{ root, "include", "core.hpp" });
    const other = try path.join(a, &.{ root, "lib", "feature.cpp" });
    const code = "#include <core.hpp>\nint use() { return countItems(2); }\n";
    try dir.writeFile(proc.io, .{ .sub_path = file, .data = code });
    try dir.writeFile(proc.io, .{ .sub_path = header, .data = "#ifndef ZIDE_FOO\n#error missing flag\n#endif\ninline int countItems(int n) { return n; }\n" });
    try dir.writeFile(proc.io, .{ .sub_path = other, .data = "int unopenedFeature() { return 42; }\n" });
    try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "compile_flags.txt" }), .data = "-std=c++20\r\n-DZIDE_FOO=1\r\n" });
    // Deliberately non-buildable to guard against implicit build-system calls.
    try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "CMakeLists.txt" }), .data = "message(FATAL_ERROR \"do not configure\")\n" });
    print("LSP C++ without a generated compilation database\n", .{});
    const s = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = .clangd, .inherited = proc.environ_map });
    defer s.destroy();
    var probe = Probe{ .server = s };
    try probe.sync(file, code);
    try probe.ready();
    try probe.checkErrors(false);
    const def = try probe.request(.definition, std.mem.find(u8, code, "countItems").? + 3, "");
    defer def.destroy();
    try assert(Client.samePath(def.data.answer.definition.path, header));
    const start = Io.Clock.awake.now(proc.io);
    while (s.progress.completed.load(.acquire) == 0) {
        if (s.done.isSet() or start.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds() > 15000) return error.MissingBackgroundIndex;
        try Io.sleep(proc.io, .fromMilliseconds(20), .awake);
    }
    const result = try probe.request(.symbols, 0, "unopenedFeature");
    defer result.destroy();
    for (result.data.answer.symbols) |hit| {
        if (std.mem.eql(u8, hit.name, "unopenedFeature") and Client.samePath(other, hit.path)) break;
    } else return error.MissingUnopenedFeature;
    print("  compile_flags.txt, header navigation, unopened translation unit OK\n", .{});
}

fn checkReflection(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "reflection" });
    try Io.Dir.cwd().createDirPath(proc.io, root);
    const file = try path.join(a, &.{ root, "main.zig" });
    const code = "const n: u32 = 42;\nconst T = @TypeOf(n);\nconst sz = @sizeOf(T);\n";
    try Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = file, .data = code });
    const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = .zig_analyzer, .inherited = proc.environ_map });
    defer session.destroy();
    var probe = Probe{ .server = session };
    try probe.sync(file, code);
    try probe.ready();
    inline for (.{ "T =", "sz =" }, .{ "const T: type = u32", "const sz: comptime_int = 4" }) |key, expected| {
        probe.serial += 1;
        try session.submit(.{ .evaluate = .{ .uid = 1, .revision = probe.revision, .ticket = probe.serial, .offset = std.mem.find(u8, code, key).? } });
        const result = try probe.waitFor(.evaluation, 9000);
        defer result.destroy();
        print("{s}\n", .{result.data.answer.evaluation});
        try assert(std.mem.find(u8, result.data.answer.evaluation, expected) != null);
    }
}

fn checkRename(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const dir = Io.Dir.cwd();
    inline for (.{ .clangd, .zig_analyzer }) |kind| {
        const cpp = kind == .clangd;
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "rename", @tagName(kind) });
        try dir.createDirPath(proc.io, root);
        const file = try path.join(a, &.{ root, if (cpp) "api.hpp" else "api.zig" });
        const code = if (cpp)
            "int compute(int value);\ninline int twice(int local) { return local + local; }\ninline int other(int local) { return local; }\n"
        else
            "pub fn compute(value: i32) i32 { return value; }\npub fn twice(local: i32) i32 { return local + local; }\npub fn other(local: i32) i32 { return local; }\n";
        try dir.writeFile(proc.io, .{ .sub_path = file, .data = code });
        const count = if (cpp) 52 else 1;
        const calls = if (cpp) 21 else 1;
        for (0..count) |i| {
            const name = if (cpp) try std.fmt.allocPrint(a, "caller{d}.cpp", .{i}) else "main.zig";
            const caller = try path.join(a, &.{ root, name });
            const text = if (cpp) comptime blk: {
                var body: []const u8 = "#include \"api.hpp\"\nstatic int test() {\n";
                for (1..calls) |_| body = body ++ "  compute(1);\n";
                break :blk body ++ "  return compute(1);\n}\n";
            } else "const api = @import(\"api.zig\");\npub fn run() i32 { return api.compute(1); }\n";
            try dir.writeFile(proc.io, .{ .sub_path = caller, .data = text });
        }
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = kind, .inherited = proc.environ_map });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, code);
        try probe.ready();
        if (cpp) {
            const start = Io.Clock.awake.now(proc.io);
            while (session.progress.completed.load(.acquire) == 0) {
                if (session.done.isSet() or start.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds() > 15000) return error.MissingBackgroundIndex;
                try Io.sleep(proc.io, .fromMilliseconds(20), .awake);
            }
        }
        const result = try probe.request(.rename, std.mem.find(u8, code, "compute").? + 2, "calculate");
        defer result.destroy();
        print("  {s} rename: {d} locations\n", .{ @tagName(kind), result.data.answer.rename.len });
        try assert(result.data.answer.rename.len == count * calls + 1);
        const local = try probe.request(.rename, std.mem.find(u8, code, "local").? + 2, "operand");
        defer local.destroy();
        try assert(local.data.answer.rename.len == 3);
        for (local.data.answer.rename) |edit| try assert(edit.start.line == 1);
        var ws = try @import("editor/workspace.zig").fromProject(proc.gpa, proc.io, root, path.basename(file));
        defer ws.deinit();
        ws.doc().move(std.mem.find(u8, code, "compute").? + 2, false);
        ws.doc().revision = probe.revision;
        var plan = try @import("editor/rename.zig").init(&ws, result.data.answer.rename, "compute", "calculate");
        defer plan.deinit();
        try assert(plan.rows.len == count * calls + 1 and plan.files.len == count + 1);
        try plan.apply(&ws);
        try assert(std.mem.find(u8, ws.doc().text(), "calculate") != null);
        for (plan.files) |f| {
            if (f.uid != null) continue;
            const saved = try dir.readFileAlloc(proc.io, f.path, a, .limited(4096));
            try assert(std.mem.count(u8, saved, "calculate(1)") == calls);
            try dir.writeFile(proc.io, .{ .sub_path = f.path, .data = f.before });
        }
        print("  scope isolation, preview and unopened caller writes OK\n", .{});
    }
}

fn zigStd(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "zig-std" });
    const dir = Io.Dir.cwd();
    try dir.createDirPath(proc.io, root);
    const file = try path.join(a, &.{ root, "main.zig" });
    const code = "const std = @import(\"std\");\npub fn equal(a: []const u8, b: []const u8) bool { return std.mem.eql(u8, a, b); }\n";
    try dir.writeFile(proc.io, .{ .sub_path = file, .data = code });
    try dir.writeFile(proc.io, .{ .sub_path = try path.join(a, &.{ root, "build.zig" }), .data = "comptime { @compileError(\"editor should not build this project\"); }\n" });
    print("LSP Zig standard library without a working build script\n", .{});
    const s = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = .zig_analyzer, .inherited = proc.environ_map });
    defer s.destroy();
    var probe = Probe{ .server = s };
    try probe.sync(file, code);
    try probe.ready();
    try probe.checkErrors(false);
    const def = try probe.request(.definition, std.mem.find(u8, code, ".eql(").? + 2, "");
    defer def.destroy();
    try assert(std.mem.eql(u8, path.basename(def.data.answer.definition.path), "mem.zig"));
    print("  std.mem.eql -> {s}:{d} OK\n", .{ def.data.answer.definition.path, def.data.answer.definition.position.line + 1 });
}

fn benchFiles(proc: std.process.Init, cache: []const u8, root: []const u8) !void {
    const Workspace = @import("editor/workspace.zig");
    const Search = @import("workbench/search/query.zig");
    const commands = @import("workbench/commands/toolbar.zig").commands;
    const tree_cache = @import("index/cache.zig");
    const a = proc.gpa;
    const io = proc.io;
    var ws = Workspace{ .allocator = a, .io = io, .folders = try Workspace.Folders.open(a, io, &.{root}) };
    defer ws.deinit();
    const file = try path.join(a, &.{ cache, "index", "files.bin" });
    defer a.free(file);
    const before = Io.Clock.awake.now(io);
    try ws.files.initial(a, io, &ws.folders);
    print("file index: initial {d} entries in {d} ms\n", .{ ws.entries().len, before.durationTo(Io.Clock.awake.now(io)).toMilliseconds() });
    const start = Io.Clock.awake.now(io);
    ws.scan = try @import("index/worker.zig").start(a, io, &ws.folders, file);
    while (ws.scan != null) {
        if (try ws.indexNext()) print("file index: published {d} entries after {d} ms\n", .{ ws.entries().len, start.durationTo(Io.Clock.awake.now(io)).toMilliseconds() });
        if (ws.scan != null) try Io.sleep(io, .fromMilliseconds(1), .awake);
    }
    print("file index: finished {d} files in {d} ms; truncated={any}\n", .{ ws.files.names.records.len, start.durationTo(Io.Clock.awake.now(io)).toMilliseconds(), ws.files.truncated });
    try assert(ws.files.names.records.len > 4096 and !ws.files.truncated);
    const warm = Io.Clock.awake.now(io);
    var copy = try tree_cache.load(a, io, file, &ws.folders);
    defer copy.deinit(a);
    print("file index: cached restore {d} ms\n", .{warm.durationTo(Io.Clock.awake.now(io)).toMilliseconds()});
    try assert(tree_cache.fingerprint(&ws.files) == tree_cache.fingerprint(&copy));
    const queries = [_][]const u8{ "SmallVector.h", "smallv", "function.cpp", "Instr", "ADT/SmallV", "mli", "clang", "code", "SVec", "IR/Mod", "opt", "APInt", "vec", "a", "lib", "Module.cpp", "StringRef", "hash", "Pass", "AST" };
    var times: [queries.len * 4]u64 = undefined;
    var results: [256]@import("workbench/interface.zig").Action = undefined;
    for (&times, 0..) |*sample, i| {
        const q = queries[i % queries.len];
        const t = Io.Clock.awake.now(io);
        const n = Search.find(&ws, .files, q, &commands, &results);
        sample.* = @intCast(@divTrunc(t.durationTo(Io.Clock.awake.now(io)).toNanoseconds(), 1000));
        if (i < queries.len and proc.environ_map.get("ZIDE_PROFILE_SEARCH") != null) print("  {s}: {d} hits {d} us\n", .{ q, n, sample.* });
        if (n == 0) return error.NoFileMatches;
        if (i == 0) try assert(std.ascii.eqlIgnoreCase(ws.entries()[results[0].entry].name(), "SmallVector.h"));
    }
    std.mem.sort(u64, &times, {}, std.sort.asc(u64));
    print("file search: 80 queries p50 {d} us p95 {d} us worst {d} us\n", .{ times[39], times[75], times[79] });
}
fn benchmark(proc: std.process.Init, cwd: []const u8, root: []const u8) !void {
    const a = proc.arena.allocator();
    const project_cache = proc.environ_map.get("ZIDE_USE_PROJECT_CACHE") != null;
    const cache = if (project_cache) try path.join(a, &.{ root, ".zide", "cache" }) else try path.join(a, &.{ cwd, ".zig-cache", "llvm-bench" });
    try benchFiles(proc, cache, root);
    if (proc.environ_map.get("ZIDE_FILES_ONLY") != null) return;
    const file = try path.join(a, &.{ root, "llvm", "lib", "IR", "Function.cpp" });
    const text = try Io.Dir.cwd().readFileAlloc(proc.io, file, a, .limited(4096 * 1024));
    const at = std.mem.find(u8, text, "SmallVector<Type *> OverloadTys;") orelse return error.LlvmFixtureChanged;
    const started = Io.Clock.awake.now(proc.io);
    const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = .clangd, .inherited = proc.environ_map, .cache = if (project_cache) null else cache });
    defer session.destroy();
    var probe = Probe{ .server = session };
    try probe.sync(file, text);
    try probe.ready();
    try probe.checkErrors(false);
    print("LLVM first diagnostics {d} ms\n", .{started.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds()});
    const first = try probe.request(.definition, at + 2, "");
    defer first.destroy();
    const location = first.data.answer.definition;
    try assert(std.mem.eql(u8, path.basename(location.path), "SmallVector.h"));
    print("LLVM first jump {s}:{d} after {d} ms\n", .{ location.path, location.position.line + 1, started.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds() });
    if (proc.environ_map.get("ZIDE_WAIT_INDEX") != null) {
        var last: i16 = -1;
        while (session.progress.completed.load(.acquire) == 0) {
            const elapsed = started.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds();
            if (session.done.isSet()) return error.ServerStopped;
            if (elapsed > 10800000) return error.IndexTimedOut;
            const pct = session.progress.percent.load(.acquire);
            if (pct >= last + 5 or last == -1 and pct >= 0) {
                last = pct;
                print("  clangd {d}% after {d} ms\n", .{ pct, elapsed });
            }
            try Io.sleep(proc.io, .fromMilliseconds(50), .awake);
        }
        print("LLVM background index ready after {d} ms\n", .{started.durationTo(Io.Clock.awake.now(proc.io)).toMilliseconds()});
        // The current translation unit does not include the vectorizer.
        const other = try probe.request(.symbols, at, "LoopVectorizePass");
        defer other.destroy();
        for (other.data.answer.symbols) |hit| {
            if (!std.mem.eql(u8, hit.name, "LoopVectorizePass") or !std.mem.eql(u8, path.basename(hit.path), "LoopVectorize.h")) continue;
            print("LLVM workspace symbol {s} in {s}:{d}\n", .{ hit.name, hit.path, hit.position.line + 1 });
            break;
        } else return error.MissingIndexedSymbol;
    }
    for ([_]Client.Action{ .definition, .completion, .symbols }) |kind| {
        var samples: [20]u64 = undefined;
        for (0..samples.len + 1) |i| {
            const start = Io.Clock.awake.now(proc.io);
            const result = try probe.request(kind, at + @as(usize, if (kind == .completion) 9 else 2), "SmallVector");
            defer result.destroy();
            const us: u64 = @intCast(@divTrunc(start.durationTo(Io.Clock.awake.now(proc.io)).toNanoseconds(), 1000));
            switch (result.data.answer) {
                .definition => |def| try assert(std.mem.eql(u8, path.basename(def.path), "SmallVector.h")),
                .completion => |items| for (items) |entry| {
                    if (std.mem.startsWith(u8, entry.insert, "SmallVector")) break;
                } else return error.WrongCompletion,
                .symbols => |hits| for (hits) |hit| {
                    if (std.mem.eql(u8, hit.name, "SmallVector")) break;
                } else return error.WrongSymbol,
                else => unreachable,
            }
            if (i == 0) print("{s} first {d} us ", .{ @tagName(kind), us }) else samples[i - 1] = us;
        }
        std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
        print("warm p50 {d} us p95 {d} us\n", .{ samples[9], samples[18] });
    }
}

fn nativeServers(proc: std.process.Init, cwd: []const u8) !void {
    const Sample = struct {
        name: []const u8,
        text: []const u8,
        symbol: []const u8,
        usage: []const u8,
        line: usize = 1,
        partial: []const u8,
        suggestion: []const u8,
        invalid: []const u8,
    };
    const cases = [_]Sample{
        .{ .name = "lib.sh", .text = "greet() { echo \"$1\"; }\ngreet hello\n", .symbol = "greet", .usage = "greet", .partial = "greet() { :; }\ngre", .suggestion = "greet", .invalid = "echo \"unfinished\n" },
        .{ .name = "lib.ps1", .text = "function Get-Greeting { \"Hi\" }\nGet-Greeting\n", .symbol = "Get-Greeting", .usage = "Get-Greeting", .partial = "function Get-Greeting { \"Hi\" }\nGet-Gre", .suggestion = "Get-Greeting", .invalid = "function Get-Bad {\n" },
        .{ .name = "data.csv", .text = "name,age\nAlice,31\nBob,29\n", .symbol = "name", .usage = "Alice", .partial = "name,age\nAlice,31\nna", .suggestion = "name", .invalid = "name,age\n\"Alice,31\n" },
        .{ .name = "build.gradle.kts", .text = "tasks.register(\"hello\") { }\ntasks.named(\"hello\") { }\n", .symbol = "hello", .usage = "hello", .partial = "tasks.register(\"hello\") { }\ntasks.named(\"hel", .suggestion = "hello", .invalid = "tasks.register(\"hello\") {\n" },
        .{ .name = "pom.xml", .text = "<project><properties><lib.version>1.0</lib.version></properties><version>${lib.version}</version></project>\n", .symbol = "lib.version", .usage = "lib.version", .partial = "<project><properties><lib.version>1.0</lib.version></properties><version>${lib.ve", .suggestion = "lib.version", .invalid = "<project><name></project>" },
        .{ .name = "lower.mlir", .text = "func.func @double(%a: i32) -> i32 {\n  %sum = arith.addi %a, %a : i32\n  return %sum : i32\n}\n", .symbol = "double", .usage = "%sum", .line = 2, .partial = "  %sum = arith.ad", .suggestion = "arith.addi", .invalid = "func.func @f() {\n" },
        .{ .name = "machine.mir", .text = "---\nname: add\nbody: |\n  bb.0:\n    JMP_1 %bb.1\n  bb.1:\n    RET64\n...\n", .symbol = "add", .usage = "%bb.1", .line = 6, .partial = "  %0 = G_AD", .suggestion = "G_ADD", .invalid = "name: add\nbody: |\n  bb.0\n" },
        .{ .name = "module.ll", .text = "define i32 @double(i32 %n) {\n  %res = add i32 %n, %n\n  ret i32 %res\n}\n", .symbol = "double", .usage = "%res", .line = 2, .partial = "%p = getele", .suggestion = "getelementptr", .invalid = "define @broken() {\n" },
    };
    const a = proc.arena.allocator();
    for (cases) |case| {
        const lang = Language.detect(case.name);
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "native", @tagName(lang) });
        const file = try path.join(a, &.{ root, case.name });
        try Io.Dir.cwd().createDirPath(proc.io, root);
        try Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = file, .data = case.text });
        print("LSP {s}\n", .{file});
        const session = try Session.start(proc.gpa, proc.io, .{ .root = root, .server = lang.server() orelse return error.UnsupportedLanguage, .inherited = proc.environ_map, .background = false });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.sync(file, case.text);
        try probe.ready();
        try probe.checkErrors(false);
        try probe.symbols(file, case.symbol);
        const at = std.mem.findLast(u8, case.text, case.usage).? + 1;
        try probe.definition(at, case.name, case.line);
        try probe.hover(at);
        try probe.references(at, 2);
        try probe.complete(file, case.partial, case.partial.len, case.suggestion);
        try probe.sync(file, case.invalid);
        try probe.checkErrors(true);
        try probe.sync(file, case.text);
        try probe.checkErrors(false);
        print("  navigation, completion and diagnostics recovery OK\n", .{});
    }
}

fn sdkServers(proc: std.process.Init, cwd: []const u8) !void {
    const Sample = struct { file: []const u8, text: []const u8, project: []const u8 = "", settings: []const u8 = "" };
    const ts = "function addCount(width:number, height:number) {return width + height;}\nconst total = addCount(21,42);\n";
    const cases = [_]Sample{
        .{ .file = "main.go", .project = "go.mod", .settings = "module example.org/test\n\ngo 1.24\n", .text = "package main\nfunc addCount(width, height int) int { return width + height }\nfunc main() { total := addCount(21, 42); _ = total }\n" },
        .{ .file = "main.ts", .text = ts },
        .{ .file = "main.tsx", .project = "tsconfig.json", .settings = "{\"compilerOptions\":{\"jsx\":\"preserve\",\"strict\":true}}", .text = ts ++ "declare namespace JSX { interface IntrinsicElements { div: {} } }\nconst widget = <div>{total}</div>;\n" },
        .{ .file = "Main.cs", .project = "Test.csproj", .settings = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>\n", .text = "class Test {\nstatic int addCount(int width, int height){return width + height;}\nstatic int Run() {var total = addCount(21,42); return total;}\n}\n" },
        .{ .file = "src/main.rs", .project = "Cargo.toml", .settings = "[package]\nname=\"example\"\nversion=\"0.1.0\"\nedition=\"2021\"\n", .text = "fn addCount(width: i32, height: i32) -> i32 {width + height}\nfn main() {let total = addCount(21,42); let _ = total;}\n" },
    };
    const a = proc.arena.allocator();
    const io = proc.io;
    const dir = Io.Dir.cwd();
    for (cases) |case| {
        const lang = Language.detect(case.file);
        const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "sdk", path.extension(case.file)[1..] });
        const file = try path.resolveAlloc(a, &.{ root, case.file });
        try dir.createDirPath(io, path.dirname(file).?);
        try dir.writeFile(io, .{ .sub_path = file, .data = case.text });
        if (case.project.len != 0) try dir.writeFile(io, .{ .sub_path = try path.join(a, &.{ root, case.project }), .data = case.settings });
        if (lang == .rust) try dir.writeFile(io, .{ .sub_path = try path.join(a, &.{ root, "Cargo.lock" }), .data = "version = 4\n\n[[package]]\nname = \"example\"\nversion = \"0.1.0\"\n" });
        print("LSP {s}\n", .{file});
        const session = try Session.start(proc.gpa, io, .{ .root = root, .server = lang.server() orelse return error.UnsupportedLanguage, .inherited = proc.environ_map, .background = false });
        defer session.destroy();
        var probe = Probe{ .server = session };
        try probe.ready();
        try probe.sync(file, case.text);
        const at = std.mem.findLast(u8, case.text, "addCount").? + 3;
        const expected = std.mem.countScalar(u8, case.text[0..std.mem.find(u8, case.text, "addCount").?], '\n') + 1;
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + 65000;
        while (true) {
            probe.definition(at, path.basename(file), expected) catch |err| {
                if ((err != error.NoDefinition and err != error.LanguageServerError) or Io.Clock.awake.now(io).toMilliseconds() > deadline) return err;
                try io.sleep(.fromMilliseconds(350), .awake);
                continue;
            };
            break;
        }
        try probe.hover(at);
        try probe.references(at, 2);
        try probe.symbols(file, "addCount");
        try probe.checkHints(file, case.text);
        const reply = try probe.request(.formatting, 0, "");
        defer reply.destroy();
        const rendered = reply.data.answer.formatting;
        try assert(!std.mem.eql(u8, rendered, case.text) and std.mem.count(u8, rendered, "addCount") == 2);
        try probe.complete(file, case.text, at, "addCount");
        try probe.sync(file, switch (lang) {
            .go => "package main\nfunc broken(){var a = }\n",
            .rust => "fn main( {}",
            .csharp => "class Test { static int Run( { }\n",
            .typescript => "const broken: number = ;\n",
            else => unreachable,
        });
        try probe.checkErrors(true);
        try probe.sync(file, case.text);
        try probe.checkErrors(false);
        print("  SDK navigation, completion, hints, formatting and diagnostics recovery OK\n", .{});
    }
}

fn checkFormatting(proc: std.process.Init, cwd: []const u8) !void {
    const a = proc.arena.allocator();
    const root = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "formatting" });
    try Io.Dir.cwd().createDirPath(proc.io, root);
    for ([_][2][]const u8{
        .{ "test.c", "int add(int a,int b){return a+b;}\n" },
        .{ "test.cpp", "int add(int a,int b){return a+b;}\n" },
        .{ "Test.java", "class Test{int calc(){return 1;}}\n" },
        .{ "index.html", "<html><body><div>hello</div></body></html>\n" },
        .{ "style.css", ".x{color:red;margin:0;}\n" },
        .{ "config.toml", "key=42\n" },
        .{ "rows.yml", "numbers: [1,2,3]\n" },
        .{ "sample.xml", "<root><child>xml</child></root>\n" },
        .{ "build.gradle.kts", "tasks.register(\"x\") {\nprintln(\"hello\")\n}\n" },
        .{ "pom.xml", "<project><name>demo</name></project>" },
        .{ "CMakeLists.txt", "if(TRUE)\nmessage(STATUS \"ok\")\nendif()\n" },
    }) |case| {
        const lang = Language.detect(case[0]);
        const file = try path.join(a, &.{ root, case[0] });
        print("LSP formatting {s}\n", .{file});
        try Io.Dir.cwd().writeFile(proc.io, .{ .sub_path = file, .data = case[1] });
        const session = try Session.start(proc.gpa, proc.io, .{
            .root = root,
            .server = lang.server() orelse return error.UnsupportedLanguage,
            .inherited = proc.environ_map,
            .background = false,
            .cache = if (lang == .java) try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "jvm-format" }) else null,
        });
        defer session.destroy();
        var p = Probe{ .server = session };
        try p.sync(file, case[1]);
        try p.ready();
        const reply = try p.request(.formatting, 0, "");
        defer reply.destroy();
        const value = reply.data.answer.formatting;
        try assert(value.len != 0 and std.unicode.utf8ValidateSlice(value) and !std.mem.eql(u8, case[1], value));
        print("  formatting {d} → {d} bytes, changed={} OK\n", .{ case[1].len, value.len, !std.mem.eql(u8, case[1], value) });
    }
}

/// Copy upstream regression tests into our isolated fixture folder. Locate
/// operands by context so CHECK comments and upstream line shifts are harmless.
fn checkIrSources(proc: std.process.Init, cwd: []const u8, root: []const u8) !void {
    const cases = [_]struct {
        sub: []const u8,
        symbol: []const u8,
        definition: []const u8,
        usage: []const u8,
        token: []const u8,
    }{
        .{ .sub = "llvm/test/Assembler/2002-04-07-InfConstant.ll", .symbol = "test", .definition = "%tmp = fmul", .usage = "ret float %tmp", .token = "%tmp" },
        .{ .sub = "mlir/test/Dialect/Func/duplicate-function-elimination.mlir", .symbol = "identity", .definition = "func.func @identity(", .usage = "= call @identity(", .token = "@identity" },
        .{ .sub = "llvm/test/CodeGen/MIR/X86/auto-successor.mir", .symbol = "func0", .definition = "\n  bb.1:", .usage = "\n    JCC_1 %bb.1", .token = "%bb.1" },
    };
    const dir = Io.Dir.cwd();
    const a = proc.arena.allocator();
    for (cases) |case| {
        const lang = Language.detect(case.sub);
        const data = try dir.readFileAlloc(proc.io, try path.join(a, &.{ root, case.sub }), a, .limited(4 * 1024 * 1024));
        const test_dir = try path.join(a, &.{ cwd, ".zig-cache", "lsp-fixtures", "ir", @tagName(lang) });
        try dir.createDirPath(proc.io, test_dir);
        const file = try path.join(a, &.{ test_dir, path.basename(case.sub) });
        try dir.writeFile(proc.io, .{ .sub_path = file, .data = data });
        print("LSP {s} ({d} bytes)\n", .{ case.sub, data.len });
        const session = try Session.start(proc.gpa, proc.io, .{ .root = test_dir, .server = lang.server() orelse return error.UnsupportedLanguage, .inherited = proc.environ_map, .background = false });
        defer session.destroy();
        var probe: Probe = .{ .server = session };
        try probe.ready();
        try probe.sync(file, data);
        try probe.checkErrors(false);
        try probe.symbols(file, case.symbol);
        const start = std.mem.find(u8, data, case.definition) orelse return error.TestSourceChanged;
        const line = std.mem.countScalar(u8, data[0 .. start + 1], '\n') + 1;
        const use = std.mem.find(u8, data, case.usage) orelse return error.TestSourceChanged;
        const pos = use + std.mem.find(u8, case.usage, case.token).? + 1;
        try probe.definition(pos, path.basename(file), line);
        try probe.references(pos, 2);
        try probe.hover(pos);
        print("  LLVM checkout, correct declaration and references OK\n", .{});
    }
}
