//! Local, syntax-only stdio LSP. The selected mode owns one document index
//! per open file. No compiler, build system or interpreter is launched.
const std = @import("std");
const wire = @import("lsp/protocol.zig");
const m = @import("languages/model.zig");

const Workspace = @import("languages/workspace.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const get = wire.get;
const str = wire.string;
const eq = std.mem.eql;
const Server = struct {
    ws: Workspace,
    stopping: bool = false,
    initialized: bool = false,

    fn write(self: *const Server, a: Allocator, message: anytype) !void {
        const payload = try std.json.Stringify.valueAlloc(a, message, .{});
        var header: [64]u8 = undefined;
        const stdout = std.Io.File.stdout();
        try stdout.writeStreamingAll(self.ws.io, try std.fmt.bufPrint(&header, "Content-Length: {d}\r\n\r\n", .{payload.len}));
        try stdout.writeStreamingAll(self.ws.io, payload);
    }

    fn respond(self: *const Server, a: Allocator, id: Value, result: anytype) !void {
        try self.write(a, .{ .jsonrpc = "2.0", .id = id, .result = result });
    }
    fn fail(self: *const Server, a: Allocator, id: Value, code: i32, msg: []const u8) !void {
        try self.write(a, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = msg } });
    }

    fn diagnostics(self: *const Server, a: Allocator, file: Workspace.File, version: usize) !void {
        const Problem = struct { range: m.Range, severity: u8, message: []const u8, source: []const u8 = "Zide" };
        const list = try a.alloc(Problem, file.index.diagnostics.items.len);
        for (file.index.diagnostics.items, list) |issue, *item| {
            item.* = .{ .range = file.lines.range(issue.span), .severity = issue.severity, .message = issue.message };
        }
        try self.write(a, .{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{
            .uri = file.uri,
            .version = version,
            .diagnostics = list,
        } });
    }

    fn change(self: *Server, a: Allocator, uri: []const u8, version: usize, changes: Value) !void {
        const doc = self.ws.get(uri) orelse return;
        if (changes != .array) return error.InvalidParams;
        var text = doc.lines.text;
        for (changes.array.items) |edit| text = try applyEdit(a, text, edit);
        if (try self.ws.update(uri, version, text)) |file| try self.diagnostics(a, file, version);
    }

    fn notify(self: *Server, a: Allocator, method: []const u8, params: Value) !void {
        const td = get(params, "textDocument") orelse return;
        const uri = str(td, "uri") orelse return error.InvalidParams;
        if (eq(u8, method, "textDocument/didClose")) {
            self.ws.close(uri);
            return self.write(a, .{ .jsonrpc = "2.0", .method = "textDocument/publishDiagnostics", .params = .{ .uri = uri, .diagnostics = &[_]Value{} } });
        }
        const version = wire.number(td, "version") orelse 0;
        if (eq(u8, method, "textDocument/didOpen")) {
            const text = str(td, "text") orelse return error.InvalidParams;
            if (try self.ws.update(uri, version, text)) |file| try self.diagnostics(a, file, version);
        } else if (eq(u8, method, "textDocument/didChange")) {
            try self.change(a, uri, version, get(params, "contentChanges") orelse return error.InvalidParams);
        }
    }

    fn request(self: *Server, a: Allocator, method: []const u8, id: Value, params: Value) !void {
        if (eq(u8, method, "initialize")) {
            if (self.initialized) return self.fail(a, id, -32600, "Already initialized");
            if (str(params, "rootUri")) |root| {
                if (wire.decodeUri(a, root)) |name| {
                    self.ws.root = try std.fs.path.resolveAlloc(self.ws.a, &.{name});
                } else |_| {}
            }
            self.initialized = true;
            const triggers: []const []const u8 = switch (self.ws.mode) {
                .json => &.{ "\"", ":", "/" },
                .markdown => &.{ "#", "[" },
                .assembly => &.{ ".", "%", " " },
                .shell => &.{ "$", "{", " " },
                .powershell => &.{ "$", "-", ".", ":" },
                .csv => &.{ ",", ";", "\t" },
                .gradle => &.{ ".", "\"", "'", "$" },
                .maven => &.{ "<", "/", "{", "." },
                .mlir, .mir, .llvm_ir => &.{ "%", "@", ".", "!" },
            };
            return self.respond(a, id, .{
                .capabilities = .{
                    .positionEncoding = "utf-16",
                    .textDocumentSync = .{ .openClose = true, .change = 2 },
                    .completionProvider = .{ .triggerCharacters = triggers },
                    .hoverProvider = true,
                    .documentSymbolProvider = true,
                    .definitionProvider = true,
                    .referencesProvider = true,
                    .documentFormattingProvider = self.ws.canFormat(),
                },
                .serverInfo = .{ .name = "Zide Language Server", .version = "1" },
            });
        }
        if (!self.initialized) return self.fail(a, id, -32002, "Server is not initialized");
        if (eq(u8, method, "shutdown")) {
            self.stopping = true;
            return self.respond(a, id, null);
        }
        if (self.stopping) return self.fail(a, id, -32600, "Server is shutting down");
        const td = get(params, "textDocument") orelse return self.fail(a, id, -32601, "Unknown method");
        const uri = str(td, "uri") orelse return error.InvalidParams;
        const file = self.ws.get(uri) orelse return self.fail(a, id, -32602, "Document is not open");
        if (eq(u8, method, "textDocument/formatting")) {
            if (!self.ws.canFormat()) return self.fail(a, id, -32601, "Formatting unavailable for this language");
            const options = get(params, "options") orelse return error.InvalidParams;
            return self.respond(a, id, try self.ws.format(a, file, options));
        }
        if (eq(u8, method, "textDocument/documentSymbol")) {
            const Symbol = struct { name: []const u8, kind: u8, detail: []const u8, range: m.Range, selectionRange: m.Range };
            var list: std.ArrayList(Symbol) = .empty;
            for (file.index.symbols.items) |symbol| {
                if (symbol.name.len == 0 or (self.ws.mode == .json and symbol.kind == 18)) continue;
                const range = file.lines.range(symbol.span);
                try list.append(a, .{ .name = symbol.name, .kind = symbol.kind, .detail = symbol.detail, .range = range, .selectionRange = range });
                if (list.items.len == 4096) break;
            }
            return self.respond(a, id, list.items);
        }
        const pos = try wire.parsePosition(get(params, "position") orelse return error.InvalidParams);
        const offset = try file.lines.byteOffset(pos);
        if (eq(u8, method, "textDocument/completion")) {
            const out = try self.ws.complete(a, file, offset);
            const Entry = struct { label: []const u8, kind: u8, detail: []const u8, textEdit: struct { range: m.Range, newText: []const u8 } };
            const items = try a.alloc(Entry, out.items.items.len);
            for (out.items.items, items) |item, *entry| {
                entry.* = .{
                    .label = item.label,
                    .kind = item.kind,
                    .detail = item.detail,
                    .textEdit = .{ .range = file.lines.range(item.span), .newText = item.insert orelse item.label },
                };
            }
            return self.respond(a, id, items);
        }
        if (eq(u8, method, "textDocument/definition")) {
            const hit = try self.ws.resolve(a, file, offset) orelse return self.respond(a, id, null);
            return self.respond(a, id, hit.file.location(if (hit.symbol) |symbol| symbol.span else .{ .start = 0, .end = 0 }));
        }
        if (eq(u8, method, "textDocument/references")) {
            const hit = try self.ws.resolve(a, file, offset) orelse return self.respond(a, id, &[_]Workspace.Location{});
            const include = get(get(params, "context") orelse .null, "includeDeclaration") orelse .null;
            return self.respond(a, id, try self.ws.references(a, hit, include == .bool and include.bool));
        }
        if (eq(u8, method, "textDocument/hover")) {
            const link = file.linkAt(offset);
            const label = if (try self.ws.resolve(a, file, offset)) |hit| blk: {
                const symbol = hit.symbol orelse break :blk hit.file.name;
                break :blk try std.fmt.allocPrint(a, "{s}  {s}\n{s}", .{ symbol.name, symbol.detail, if (self.ws.mode == .json) symbol.key else std.fs.path.basename(hit.file.name) });
            } else if (link) |l| l.detail else "";
            if (label.len == 0) return self.respond(a, id, null);
            const span = if (link) |l| l.span else file.index.symbolAt(offset).?.span;
            return self.respond(a, id, .{ .contents = .{ .kind = "plaintext", .value = label }, .range = file.lines.range(span) });
        }
        return self.fail(a, id, -32601, "Unknown method");
    }
};

fn applyEdit(a: Allocator, source: []const u8, edit: Value) ![]const u8 {
    const text = str(edit, "text") orelse return error.InvalidParams;
    const range = get(edit, "range") orelse return text;
    const start = try wire.byteOffset(source, try wire.parsePosition(get(range, "start") orelse return error.InvalidParams));
    const end = try wire.byteOffset(source, try wire.parsePosition(get(range, "end") orelse return error.InvalidParams));
    if (end < start) return error.InvalidParams;
    return std.mem.concat(a, u8, &.{ source[0..start], text, source[end..] });
}

pub fn main(proc: std.process.Init) !void {
    const args = try proc.minimal.args.toSlice(proc.arena.allocator());
    if (args.len != 2 or !std.mem.startsWith(u8, args[1], "--")) return error.InvalidMode;
    const mode = std.meta.stringToEnum(Workspace.Mode, args[1][2..]) orelse return error.InvalidMode;
    var server = Server{ .ws = .{ .a = proc.gpa, .io = proc.io, .mode = mode, .root = "" } };
    defer server.ws.deinit();
    defer if (server.ws.root.len > 0) proc.gpa.free(server.ws.root);
    var buf: [16384]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(proc.io, &buf);
    while (true) {
        var scratch = std.heap.ArenaAllocator.init(proc.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const message = wire.receive(&reader.interface, a) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const method = str(message, "method") orelse continue;
        if (eq(u8, method, "exit")) return;
        const params = get(message, "params") orelse .null;
        if (get(message, "id")) |id| {
            server.request(a, method, id, params) catch |err| switch (err) {
                error.OutOfMemory, error.BrokenPipe => return err,
                else => try server.fail(a, id, -32602, @errorName(err)),
            };
        } else if (server.initialized and !server.stopping) {
            server.notify(a, method, params) catch |err| switch (err) {
                error.OutOfMemory, error.BrokenPipe => return err,
                else => continue,
            };
        }
    }
}

test "incremental edits use UTF-16 and reject a split surrogate or reverse range" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const edit = try std.json.parseFromSliceLeaky(Value, a,
        \\{"range":{"start":{"line":0,"character":2},"end":{"line":0,"character":3}},"text":"雪"}
    , .{});
    try t.expectEqualStrings("🌸雪", try applyEdit(a, "🌸雨", edit));
    try t.expectError(error.InvalidPosition, applyEdit(a, "A🌸", edit));
    const bad = try std.json.parseFromSliceLeaky(Value, a,
        \\{"range":{"start":{"line":0,"character":2},"end":{"line":0,"character":1}},"text":""}
    , .{});
    try t.expectError(error.InvalidParams, applyEdit(a, "abc", bad));
}
test {
    _ = Workspace;
}
