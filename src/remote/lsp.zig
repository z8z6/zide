//! A language server is started lazily over a separate SSH stdio channel.
//! Only the current document is synchronized. No server-supplied edits,
//! shell commands or external file URIs are executed.
const std = @import("std");
const Channel = @import("channel.zig");
const ssh = @import("ssh.zig");
const paths = @import("path.zig");
const Client = @This();
const Allocator = std.mem.Allocator;
const wire = @import("../lsp/protocol.zig");
const Tokens = @import("../lsp/semantic_tokens.zig");
const Value = std.json.Value;
pub const Position = wire.Position;
pub const Completion = wire.Completion;
pub const Definition = wire.Definition;
pub const Query = wire.Query;
pub const Answer = wire.Answer;
pub const position = wire.position;
pub const byteOffset = wire.byteOffset;
const get = wire.get;
const string = wire.string;
const fileUri = wire.fileUri;

a: Allocator,
channel: Channel,
root: []const u8,
uri: ?[]u8 = null,
text: []const u8 = "",
incremental: bool = false,
legend: Tokens.Legend = .{},
tokens: Tokens.Cache = .{},
sequence: i64 = 1,
version: i64 = 0,
reader: std.Io.File.Reader = undefined,
buffer: [16384]u8 = undefined,

pub fn create(a: Allocator, io: std.Io, controller: *Channel.Controller, c: ssh.Connection) !*Client {
    const root = c.profile.workspace orelse return error.MissingRemoteRoot;
    const self = try a.create(Client);
    errdefer a.destroy(self);
    self.* = .{ .a = a, .channel = try Channel.start(a, io, controller, .language, c, .zls), .root = root };
    errdefer self.channel.close();
    self.reader = self.channel.child.stdout.?.readerStreaming(io, &self.buffer);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const root_uri = try fileUri(tmp, root);
    const response = try self.request(tmp, "initialize", .{
        .processId = @as(?i32, null),
        .rootUri = root_uri,
        .clientInfo = .{ .name = "Zide" },
        .initializationOptions = .{ .enable_build_on_save = false, .enable_snippets = false, .enable_build_runner = false },
        .capabilities = .{
            .general = .{ .positionEncodings = .{"utf-16"} },
            .textDocument = .{ .completion = .{ .completionItem = .{ .snippetSupport = false } }, .semanticTokens = Tokens.capabilities },
        },
    });
    if (get(response, "capabilities")) |cap| {
        if (string(cap, "positionEncoding")) |encoding| if (!std.mem.eql(u8, encoding, "utf-16")) return error.UnsupportedPositionEncoding;
        if (get(cap, "textDocumentSync")) |policy| {
            self.incremental = if (policy == .integer) policy.integer == 2 else wire.number(policy, "change") == 2;
        }
        self.legend = try .from(a, cap);
    } else return error.InvalidLspReply;
    errdefer self.legend.deinit(a);
    try self.notify(tmp, "initialized", struct {}{});
    return self;
}

pub fn destroy(self: *Client) void {
    self.channel.close();
    self.releaseBuffers();
    self.a.destroy(self);
}

fn releaseBuffers(self: *Client) void {
    self.tokens.clear(self.a);
    self.legend.deinit(self.a);
    self.a.free(self.text);
    if (self.uri) |uri| self.a.free(uri);
}

fn send(self: *Client, a: Allocator, message: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(a, message, .{});
    var header: [80]u8 = undefined;
    try self.channel.write(try std.fmt.bufPrint(&header, "Content-Length: {d}\r\n\r\n", .{body.len}));
    try self.channel.write(body);
}
fn receive(self: *Client, a: Allocator) !Value {
    return wire.receive(&self.reader.interface, a) catch |err| switch (err) {
        error.EndOfStream => error.RemoteDisconnected,
        else => return err,
    };
}

fn notify(self: *Client, a: Allocator, method: []const u8, params: anytype) !void {
    try self.send(a, .{ .jsonrpc = "2.0", .method = method, .params = params });
}
fn request(self: *Client, a: Allocator, method: []const u8, params: anytype) !Value {
    const id = self.sequence;
    self.sequence += 1;
    try self.send(a, .{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
    for (0..128) |_| {
        const reply = try self.receive(a);
        const msg_id = get(reply, "id") orelse continue; // notifications
        if (string(reply, "method")) |server_method| {
            if (std.mem.eql(u8, server_method, "workspace/configuration")) {
                const items = get(get(reply, "params") orelse return error.InvalidLspReply, "items") orelse return error.InvalidLspReply;
                if (items != .array or items.array.items.len > 1024) return error.InvalidLspReply;
                const values = try a.alloc(?bool, items.array.items.len);
                @memset(values, null);
                try self.send(a, .{ .jsonrpc = "2.0", .id = msg_id, .result = values });
            } else try self.send(a, .{ .jsonrpc = "2.0", .id = msg_id, .@"error" = .{ .code = -32601, .message = "Method not supported" } });
            continue;
        }
        if (msg_id != .integer or msg_id.integer != id) return error.InvalidLspReply;
        if (get(reply, "error") != null) return error.LanguageServerError;
        return get(reply, "result") orelse error.InvalidLspReply;
    }
    return error.InvalidLspReply;
}

fn sync(self: *Client, a: Allocator, q: Query) !void {
    const full = try paths.join(a, self.root, q.path);
    const uri = try fileUri(a, full);
    if (self.uri == null or !std.mem.eql(u8, self.uri.?, uri)) {
        if (self.uri) |old| try self.notify(a, "textDocument/didClose", .{ .textDocument = .{ .uri = old } });
        self.tokens.clear(self.a);
        self.version += 1;
        try self.notify(a, "textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = "zig", .version = self.version, .text = q.text } });
        const copy = try self.a.dupe(u8, uri);
        if (self.uri) |old| self.a.free(old);
        self.uri = copy;
    } else {
        if (std.mem.eql(u8, self.text, q.text)) return;
        self.version += 1;
        const td = .{ .uri = uri, .version = self.version };
        if (self.incremental) {
            const edit = try wire.diff(self.text, q.text);
            try self.notify(a, "textDocument/didChange", .{ .textDocument = td, .contentChanges = .{edit} });
        } else try self.notify(a, "textDocument/didChange", .{ .textDocument = td, .contentChanges = .{.{ .text = q.text }} });
    }
    const snapshot = try self.a.dupe(u8, q.text);
    self.a.free(self.text);
    self.text = snapshot;
}

pub fn query(self: *Client, a: Allocator, q: Query, definition: bool) !Answer {
    const pos = try position(q.text, q.offset);
    try self.sync(a, q);
    const uri = self.uri.?;
    const result = try self.request(a, if (definition) "textDocument/definition" else "textDocument/completion", .{ .textDocument = .{ .uri = uri }, .position = pos });
    if (definition) return .{ .definition = try parseDefinition(a, self.root, result) };
    return .{ .completion = try wire.completions(a, q, result) };
}

/// Reuse only a snapshot already sent by an explicit ZLS operation. The
/// background query has no path or source payload and cannot start SSH.
pub fn highlight(self: *Client, out: Allocator, range: ?wire.Range) !?Tokens.Result {
    const td = .{ .uri = self.uri orelse return null };
    const modes = self.legend.modes;
    if (!modes.full and !(modes.range and range != null)) return null;
    var via = self.tokens.method(modes, range != null);
    while (true) {
        var scratch = std.heap.ArenaAllocator.init(self.a);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const reply = switch (via) {
            .full => self.request(tmp, via.name(), .{ .textDocument = td }),
            .delta => self.request(tmp, via.name(), .{ .textDocument = td, .previousResultId = self.tokens.id.? }),
            .range => self.request(tmp, via.name(), .{ .textDocument = td, .range = range.? }),
        } catch |err| switch (err) {
            error.LanguageServerError => {
                if (via != .delta) return null;
                self.tokens.clear(self.a);
                via = .full;
                continue;
            },
            else => return err,
        };
        return self.tokens.accept(self.a, tmp, out, self.legend, self.text, via, reply) catch |err| {
            if (err == error.OutOfMemory) return err;
            if (via != .delta) return null;
            self.tokens.clear(self.a);
            via = .full;
            continue;
        };
    }
}

fn parseDefinition(a: Allocator, root: []const u8, result: Value) !Definition {
    const loc = try wire.definition(a, result);
    return .{ .relative = try paths.relative(root, loc.path), .position = loc.position };
}

test "remote ZLS reuses the explicit snapshot, updates incrementally and resets on file changes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var responses: std.ArrayList(u8) = .empty;
    for ([_][]const u8{
        \\{"id":1,"result":{"resultId":"one","data":[0,3,4,0,0]}}
        ,
        \\{"id":2,"result":{"resultId":"two","edits":[{"start":0,"deleteCount":1,"data":[1]}]}}
        ,
        \\{"id":3,"error":{"code":-32602,"message":"expired"}}
        ,
        \\{"id":4,"result":{"resultId":"new","data":[1,3,4,0,0]}}
        ,
    }) |raw| try responses.print(a, "Content-Length: {d}\r\n\r\n{s}", .{ raw.len, raw });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input.lsp", .data = responses.items });
    const input = try tmp.dir.openFile(t.io, "input.lsp", .{});
    defer input.close(t.io);
    const sink = try tmp.dir.createFile(t.io, "output.lsp", .{});
    defer sink.close(t.io);
    var controller = Channel.Controller{};
    var client = Client{
        .a = t.allocator,
        .channel = .{ .io = t.io, .controller = &controller, .kind = .language, .child = undefined },
        .root = "/workspace",
        .incremental = true,
        .legend = try .from(t.allocator, try std.json.parseFromSliceLeaky(Value, a,
            \\{"semanticTokensProvider":{"full":{"delta":true},"legend":{"tokenTypes":["function"]}}}
        , .{})),
    };
    defer client.releaseBuffers();
    client.channel.child.stdin = sink;
    client.reader = input.readerStreaming(t.io, &client.buffer);
    try t.expect(try client.highlight(a, null) == null);
    var query_data = Query{ .path = "demo.zig", .text = "fn demo() void {}", .offset = 0, .revision = 1 };
    try client.sync(a, query_data);
    const first = (try client.highlight(a, null)).?;
    try t.expectEqual(.full, first.method);
    try client.sync(a, query_data);
    try t.expectEqual(1, client.version);
    query_data.text = "// 例子\nfn demo() void {}";
    query_data.revision += 1;
    try client.sync(a, query_data);
    const change = (try client.highlight(a, null)).?;
    try t.expect(change.patched);
    try t.expectEqualStrings("demo", client.text[change.spans[0].start..change.spans[0].end]);
    try t.expectEqual(.full, (try client.highlight(a, null)).?.method);
    try t.expectEqualStrings("new", client.tokens.id.?);
    query_data.path = "next.zig";
    try client.sync(a, query_data);
    try t.expect(client.tokens.id == null);
}
