//! LSP protocol state owned exclusively by the session worker. The editor
//! supplies immutable snapshots; only changed ranges cross the stdio pipe.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("protocol.zig");
const navigation = @import("navigation.zig");
const documents = @import("document_servers.zig");
const Inlay = @import("inlay.zig");
const Tokens = @import("semantic_tokens.zig");
const Settings = @import("settings.zig");
const server = @import("servers.zig");
const transport = @import("transport.zig");
const get = wire.get;
const string = wire.string;
const number = wire.number;
const Client = @This();

const Formatting = @import("../format/edits.zig");
pub const Action = enum { completion, definition, counterpart, declaration, implementation, hover, references, symbols, formatting };
pub const Target = struct {
    uid: u64,
    revision: u64,
    offset: usize = 0,
    ticket: u64 = 0,
    related: bool = false,
};
pub const Snapshot = struct {
    uid: u64,
    revision: u64,
    path: []const u8,
    text: []const u8,
    saved: bool = false,
};
pub const Request = struct {
    action: Action,
    target: Target,
    query: []const u8 = "",
    matching: @import("../matching.zig") = .{},
    formatting: Formatting.Options = .{},
};
pub const HintRequest = struct {
    target: Target,
    ranges: []const Inlay.Range,
    features: Inlay.Features = .{},
    calls: []const Inlay.Call = &.{},

    pub fn clone(self: HintRequest, a: Allocator) !HintRequest {
        return .{ .target = self.target, .ranges = try a.dupe(Inlay.Range, self.ranges), .features = self.features, .calls = try a.dupe(Inlay.Call, self.calls) };
    }
};
pub const SemanticRequest = struct {
    target: Target,
    range: ?wire.Range = null,
};
pub const Command = union(enum) {
    workspace_diagnostics,
    check_file: []const u8,
    semantic: SemanticRequest,
    hints: HintRequest,
    cancel_hints,
    inspect: Target,
    cancel_inspect,
    update: Snapshot,
    close: u64,
    request: Request,
    cancel: void,
};
pub const Diagnostic = struct {
    start: wire.Position,
    end: wire.Position,
    severity: usize,
    message: []const u8,
};
pub const FileReport = struct { path: []const u8, items: []const Diagnostic };
pub const Hit = navigation.Hit;
pub const Answer = union(enum) {
    ready: struct { database: ?[]const u8, inlay: bool, signatures: bool, semantic: Tokens.Modes, workspace_diagnostics: bool },
    semantic: ?Tokens.Result,
    refresh_semantic,
    // null represents a failed request. A successful empty reply covers
    // the requested rows and can remove obsolete labels there.
    hints: ?[]const Inlay.Hint,
    refresh_hints,
    diagnostics: []const Diagnostic,
    project_diagnostics: []const FileReport,
    completion: []const wire.Completion,
    definition: wire.Location,
    hover: []const u8,
    inspection: []const u8,
    formatting: []const u8,
    references: []const Hit,
    symbols: []const Hit,
    failure: anyerror,
};
pub const Result = transport.Message(struct {
    target: Target,
    answer: Answer,
});
pub const Results = transport.Mailbox(Result, 256);

const DiagnosticRequest = struct {
    id: ?i64 = null,
    retries: u8 = 0,
    const max_retries = 8;
    const Outcome = enum { stale, retry, finished };

    /// A server can cancel a diagnostic pull while indexing and ask the
    /// client to send it again. Only retry the current document snapshot.
    fn finish(self: *DiagnosticRequest, id: i64, body: Value) Outcome {
        if (self.id != id) return .stale;
        self.id = null;
        const err = get(body, "error") orelse return .finished;
        const code = get(err, "code") orelse return .finished;
        if (code != .integer or code.integer != -32802 or self.retries >= max_retries) return .finished;
        const data = get(err, "data") orelse return .finished;
        const retry = get(data, "retriggerRequest") orelse return .finished;
        if (retry != .bool or !retry.bool) return .finished;
        self.retries += 1;
        return .retry;
    }
};

const SemanticJob = struct {
    id: i64,
    request: SemanticRequest,
    via: Tokens.Method,
    started: i64,
    retried: bool = false,
};
const Open = struct {
    uid: u64,
    revision: u64,
    version: i64,
    uri: []const u8,
    path: []const u8,
    text: []const u8,
    diagnostic: DiagnosticRequest = .{},
    tokens: Tokens.Cache = .{},
    semantic: ?SemanticJob = null,
    fn release(doc: Open, a: Allocator) void {
        var cache = doc.tokens;
        cache.clear(a);
        a.free(doc.uri);
        a.free(doc.path);
        a.free(doc.text);
    }
};
const Background = struct {
    id: i64,
    started: i64,
    request: HintRequest,
    next: usize = 0,
    result: *Result,
    list: Inlay.List = .empty,
};
const Route = enum { standard, document_symbols, document_links };
const Pending = struct {
    id: i64,
    request: Request,
    started: i64,
    route: Route,

    fn release(self: Pending, a: Allocator) void {
        if (self.route == .document_symbols) a.free(self.request.query);
    }
};
pub const Progress = struct {
    checking: std.atomic.Value(bool) = .init(false),
    workspace_failed: std.atomic.Value(bool) = .init(false),
    incomplete: std.atomic.Value(bool) = .init(false),
    percent: std.atomic.Value(i16) = .init(-1),
    completed: std.atomic.Value(u32) = .init(0),
};

a: Allocator,
pipe: *transport.Pipe,
out: *Results,
kind: server.Server,
root_uri: []const u8,
database: ?[]const u8,
progress: *Progress,
open: std.ArrayList(Open) = .empty,
pending: ?Pending = null,
background: ?Background = null,
inspection: ?struct { id: i64, target: Target, started: i64 } = null,
inlay: bool = false,
signatures: bool = false,
providers: documents.Providers = .{},
workspace_request: ?i64 = null,
workspace_started: i64 = 0,
workspace_requested: bool = false,
check_started: ?i64 = null,
last_check: []const u8 = "",
legend: Tokens.Legend = .{},
semantic_pending: usize = 0,
sequence: i64 = 1,
version: i64 = 0,
ready: bool = false,
incremental: bool = false,
save: bool = false,
save_text: bool = false,
settings: Value = .null,
paths: Settings.Values = .{},
tsserver: ?[]const u8 = null,

pub fn deinit(self: *Client) void {
    self.a.free(self.last_check);
    self.legend.deinit(self.a);
    if (self.pending) |p| p.release(self.a);
    if (self.background) |p| p.result.destroy();
    for (self.open.items) |doc| doc.release(self.a);
    self.open.deinit(self.a);
}

fn folder(self: *Client) struct { uri: []const u8, name: []const u8 } {
    return .{ .uri = self.root_uri, .name = std.fs.path.basename(self.root_uri) };
}

/// Only configure source roots we can actually see. An Eclipse project can
/// already declare a custom classpath. Do not run an external project build.
fn javaSources(io: Io, a: Allocator, uri: []const u8) !?[]const []const u8 {
    const path = try wire.decodeUri(a, uri);
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    if (dir.statFile(io, ".classpath", .{})) |_| return null else |_| {}
    var roots: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "src/main/java", "src/test/java", "src" }) |part| {
        if (roots.items.len != 0 and std.mem.eql(u8, part, "src")) break;
        const info = dir.statFile(io, part, .{}) catch continue;
        if (info.kind == .directory) try roots.append(a, part);
    }
    return if (roots.items.len != 0) roots.items else null;
}
const JavaRuntime = struct { name: []const u8, path: []const u8, default: bool = true };
fn javaRuntimes(io: Io, tmp: Allocator, selected: ?[]const u8) !?[]const JavaRuntime {
    const home = selected orelse return null;
    const version = try server.jdkVersion(tmp, io, home);
    if (version == 0) return error.InvalidJavaRuntime;
    const runtimes = try tmp.alloc(JavaRuntime, 1);
    runtimes[0] = .{ .name = if (version == 1 or version == 8) "JavaSE-1.8" else try std.fmt.allocPrint(tmp, "JavaSE-{d}", .{version}), .path = home };
    return runtimes;
}
fn configuration(self: *Client, tmp: Allocator) !Value {
    const p = &self.paths;
    const first = Settings.first;
    const json = switch (self.kind) {
        .zig_analyzer => try std.json.Stringify.valueAlloc(tmp, .{ .@"zig-analyzer" = .{ .zig = .{ .lib_path = first(p.zig_lib), .path = first(p.zig_executable) }, .build = .{ .enable = false, .sub_projects = false }, .sema = .{ .wait_for_project = true }, .diagnostics = .{ .compiler = false, .debounce_ms = 50 } } }, .{ .emit_null_optional_fields = false }),
        .pyright => try std.json.Stringify.valueAlloc(tmp, .{ .python = .{
            .pythonPath = first(p.python_executable),
            .analysis = .{
                .extraPaths = if (p.python_imports.len > 0) p.python_imports else null,
                .stubPath = first(p.python_stubs),
            },
        } }, .{ .emit_null_optional_fields = false }),
        .jdtls => try std.json.Stringify.valueAlloc(tmp, .{ .java = .{
            .autobuild = .{ .enabled = false },
            .inlayHints = .{ .parameterNames = .{ .enabled = "all" }, .variableTypes = .{ .enabled = true }, .parameterTypes = .{ .enabled = true } },
            .configuration = .{ .updateBuildConfiguration = "disabled", .runtimes = try javaRuntimes(self.pipe.io, tmp, first(p.java_runtime)) },
            .import = .{ .maven = .{ .enabled = false }, .gradle = .{ .enabled = false } },
            .project = .{ .sourcePaths = try javaSources(self.pipe.io, tmp, self.root_uri), .referencedLibraries = if (p.java_libraries.len > 0) p.java_libraries else null },
        } }, .{ .emit_null_optional_fields = false }),
        else => return documents.configuration(tmp, self.kind),
    };
    return std.json.parseFromSliceLeaky(Value, tmp, json, .{});
}

pub fn initialize(self: *Client, tmp: Allocator) !void {
    const caps = .{
        .general = .{ .positionEncodings = .{"utf-16"} },
        .workspace = .{ .workspaceFolders = true, .configuration = true, .inlayHint = .{ .refreshSupport = true }, .diagnostics = .{ .refreshSupport = true }, .semanticTokens = .{ .refreshSupport = true } },
        .window = .{ .workDoneProgress = true },
        .textDocument = .{
            .semanticTokens = Tokens.capabilities,
            .inlayHint = .{ .dynamicRegistration = false },
            .formatting = .{ .dynamicRegistration = false },
            .signatureHelp = .{ .signatureInformation = .{ .parameterInformation = .{ .labelOffsetSupport = true } } },
            .completion = .{
                .completionItem = .{ .snippetSupport = self.kind == .css or self.kind == .html, .insertReplaceSupport = true },
                .completionList = .{ .itemDefaults = .{ "editRange", "insertTextFormat" } },
            },
            .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
            .declaration = .{ .linkSupport = true },
            .implementation = .{ .linkSupport = true },
            .documentLink = .{ .dynamicRegistration = false },
            .diagnostic = .{ .dynamicRegistration = false, .relatedDocumentSupport = true },
            .hover = .{ .contentFormat = .{ "markdown", "plaintext" } },
            .publishDiagnostics = .{ .versionSupport = true },
        },
    };
    self.settings = try self.configuration(tmp);
    var opts = try documents.initializationOptions(tmp, self.kind, self.root_uri, self.settings);
    if (self.tsserver) |file| try @import("extra_servers.zig").bindTypeScript(tmp, &opts, file);
    // Taplo initializes catalogs for every folder before receiving settings.
    // Its single-file workspace still handles document symbols and diagnostics.
    const folders = [_]@TypeOf(self.folder()){self.folder()};
    try self.pipe.request(tmp, 1, "initialize", .{
        .processId = @as(?i32, null),
        .clientInfo = .{ .name = "Zide" },
        .rootUri = self.root_uri,
        .workspaceFolders = if (self.kind == .taplo) folders[0..0] else &folders,
        .initializationOptions = opts,
        .capabilities = caps,
    });
}

fn initialized(self: *Client, tmp: Allocator, body: Value) !void {
    const caps = get(body, "capabilities") orelse return error.InvalidLspReply;
    if (string(caps, "positionEncoding")) |enc| if (!std.ascii.eqlIgnoreCase(enc, "utf-16")) return error.UnsupportedPositionEncoding;
    if (get(caps, "textDocumentSync")) |sync| {
        self.incremental = if (sync == .integer) sync.integer == 2 else (number(sync, "change") orelse 1) == 2;
        if (get(sync, "save")) |save| {
            self.save = save == .object or (save == .bool and save.bool);
            if (get(save, "includeText")) |flag| self.save_text = flag == .bool and flag.bool;
        }
    }
    try self.pipe.notify(tmp, "initialized", struct {}{});
    // YAML modelines can name arbitrary HTTP(S) schemas even when the
    // catalog is disabled. Route those requests to this offline client.
    if (self.kind == .yaml) try self.pipe.notify(tmp, "yaml/registerContentRequest", struct {}{});
    if (documents.pushSettings(self.kind)) try self.pipe.notify(tmp, "workspace/didChangeConfiguration", .{ .settings = self.settings });
    self.providers = .from(caps);
    self.legend = try .from(self.a, caps);
    self.inlay = wire.supported(caps, "inlayHintProvider");
    self.signatures = wire.supported(caps, "signatureHelpProvider");
    self.ready = true;
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    msg.data = .{ .target = .{ .uid = 0, .revision = 0 }, .answer = .{ .ready = .{
        .workspace_diagnostics = self.providers.workspace_diagnostics,
        .inlay = self.inlay,
        .signatures = self.signatures,
        .semantic = self.legend.modes,
        .database = if (self.database) |db| try msg.alloc().dupe(u8, db) else null,
    } } };
    try self.out.push(self.pipe.io, msg);
}

fn find(self: *Client, uid: u64) ?usize {
    for (self.open.items, 0..) |doc, i| if (doc.uid == uid) return i;
    return null;
}
fn close(self: *Client, tmp: Allocator, uid: u64) !void {
    const i = self.find(uid) orelse return;
    if (self.pending) |p| if (p.request.target.uid == uid) try self.cancel(tmp);
    if (self.background) |p| if (p.request.target.uid == uid) try self.cancelHints(tmp);
    if (self.inspection) |p| if (p.target.uid == uid) try self.cancelInspection(tmp);
    try self.cancelSemantic(tmp, &self.open.items[i]);
    const doc = self.open.swapRemove(i);
    defer doc.release(self.a);
    if (self.kind == .clangd) {
        const path = try self.a.dupe(u8, doc.path);
        self.a.free(self.last_check);
        self.last_check = path;
    }
    if (doc.diagnostic.id) |id| try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = id });
    try self.pipe.notify(tmp, "textDocument/didClose", .{ .textDocument = .{ .uri = doc.uri } });
}

fn sendSnapshot(self: *Client, tmp: Allocator, s: Snapshot) !void {
    const lang = server.Language.detect(s.path);
    if (lang.server() != self.kind) return error.UnsupportedLanguage;
    if (self.find(s.uid)) |i| if (!samePath(s.path, self.open.items[i].path)) try self.close(tmp, s.uid);
    if (self.find(s.uid)) |i| {
        const doc = &self.open.items[i];
        if (doc.revision != s.revision) {
            if (self.pending) |p| if (p.request.target.uid == s.uid) try self.cancel(tmp);
            if (self.background) |p| if (p.request.target.uid == s.uid) try self.cancelHints(tmp);
            if (self.inspection) |p| if (p.target.uid == s.uid) try self.cancelInspection(tmp);
            try self.cancelSemantic(tmp, doc);
            self.version += 1;
            const id = .{ .uri = doc.uri, .version = self.version };
            if (self.incremental) {
                const edit = try wire.diff(doc.text, s.text);
                try self.pipe.notify(tmp, "textDocument/didChange", .{ .textDocument = id, .contentChanges = .{edit} });
            } else try self.pipe.notify(tmp, "textDocument/didChange", .{ .textDocument = id, .contentChanges = .{.{ .text = s.text }} });
            const replacement = try self.a.dupe(u8, s.text);
            self.a.free(doc.text);
            doc.text = replacement;
            doc.revision = s.revision;
            doc.version = self.version;
        }
        if (s.saved and self.save) {
            if (self.save_text) try self.pipe.notify(tmp, "textDocument/didSave", .{ .textDocument = .{ .uri = doc.uri }, .text = doc.text }) else try self.pipe.notify(tmp, "textDocument/didSave", .{ .textDocument = .{ .uri = doc.uri } });
        }
        return self.pullDiagnostics(tmp, doc);
    } else {
        try self.open.ensureUnusedCapacity(self.a, 1);
        const uri = try self.a.dupe(u8, try wire.fileUri(tmp, s.path));
        errdefer self.a.free(uri);
        const file = try self.a.dupe(u8, s.path);
        errdefer self.a.free(file);
        const text = try self.a.dupe(u8, s.text);
        errdefer self.a.free(text);
        self.version += 1;
        try self.pipe.notify(tmp, "textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .version = self.version, .languageId = documents.languageId(lang, file), .text = text } });
        self.open.appendAssumeCapacity(.{ .uid = s.uid, .revision = s.revision, .version = self.version, .uri = uri, .path = file, .text = text });
    }
    try self.pullDiagnostics(tmp, &self.open.items[self.open.items.len - 1]);
}

/// Diagnostics have independent request IDs for each open buffer. An edit
/// invalidates only that buffer's pending report, leaving navigation intact.
fn pullDiagnostics(self: *Client, tmp: Allocator, doc: *Open) !void {
    if (!self.providers.pull_diagnostics) return;
    if (doc.diagnostic.id) |old| try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = old });
    doc.diagnostic = .{};
    try self.sendDiagnosticRequest(tmp, doc);
}

fn sendDiagnosticRequest(self: *Client, tmp: Allocator, doc: *Open) !void {
    self.sequence += 1;
    doc.diagnostic.id = self.sequence;
    try self.pipe.request(tmp, self.sequence, "textDocument/diagnostic", .{ .textDocument = .{ .uri = doc.uri } });
}

pub fn cancel(self: *Client, tmp: Allocator) !void {
    const p = self.pending orelse return;
    self.pending = null;
    defer p.release(self.a);
    try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = p.id });
}
pub fn fail(self: *Client, target: Target, err: anyerror) !void {
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    msg.data = .{ .target = target, .answer = .{ .failure = err } };
    try self.out.push(self.pipe.io, msg);
}

// Mouse inspection must never replace an explicit request (including Ctrl+I).
// Empty, cancelled and stale replies leave the editor's local preview alone.
pub fn cancelInspection(self: *Client, tmp: Allocator) !void {
    const p = self.inspection orelse return;
    self.inspection = null;
    try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = p.id });
}

fn inspect(self: *Client, tmp: Allocator, target: Target) !void {
    try self.cancelInspection(tmp);
    if (!self.providers.hover) return self.reply(target, .{ .inspection = "" });
    const doc = self.open.items[self.find(target.uid) orelse return];
    if (doc.revision != target.revision or target.offset >= doc.text.len) return;
    const pos = try wire.position(doc.text, target.offset);
    self.sequence += 1;
    try self.pipe.request(tmp, self.sequence, "textDocument/hover", .{ .textDocument = .{ .uri = doc.uri }, .position = pos });
    self.inspection = .{ .id = self.sequence, .target = target, .started = Io.Clock.awake.now(self.pipe.io).toMilliseconds() };
}

// A session may serve several visible documents. Each one owns one semantic
// request and one delta base, independent of navigation, hover and hints.
fn cancelSemantic(self: *Client, tmp: Allocator, doc: *Open) !void {
    const job = doc.semantic orelse return;
    doc.semantic = null;
    self.semantic_pending -= 1;
    try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = job.id });
}

pub fn expireSemantics(self: *Client, now: ?i64) !void {
    if (self.semantic_pending == 0) return;
    for (self.open.items) |*doc| {
        const job = doc.semantic orelse continue;
        if (now) |ms| if (ms - job.started < 12_000) continue;
        var temp = std.heap.ArenaAllocator.init(self.a);
        defer temp.deinit();
        try self.cancelSemantic(temp.allocator(), doc);
        if (now != null) try self.semanticUnavailable(job.request.target);
    }
}

fn beginSemantic(self: *Client, tmp: Allocator, req: SemanticRequest) !void {
    const doc = &self.open.items[self.find(req.target.uid) orelse return];
    if (doc.revision != req.target.revision) return;
    const modes = self.legend.modes;
    if (!modes.full and !(modes.range and req.range != null)) return;
    try self.cancelSemantic(tmp, doc);
    try self.sendSemantic(tmp, doc, req, doc.tokens.method(modes, req.range != null), false);
}

fn sendSemantic(self: *Client, tmp: Allocator, doc: *Open, req: SemanticRequest, method: Tokens.Method, retried: bool) !void {
    self.sequence += 1;
    const id = self.sequence;
    const td = .{ .uri = doc.uri };
    switch (method) {
        .full => try self.pipe.request(tmp, id, method.name(), .{ .textDocument = td }),
        .range => try self.pipe.request(tmp, id, method.name(), .{ .textDocument = td, .range = req.range.? }),
        .delta => try self.pipe.request(tmp, id, method.name(), .{ .textDocument = td, .previousResultId = doc.tokens.id.? }),
    }
    doc.semantic = .{ .id = id, .request = req, .via = method, .started = Io.Clock.awake.now(self.pipe.io).toMilliseconds(), .retried = retried };
    self.semantic_pending += 1;
}

fn semanticUnavailable(self: *Client, target: Target) !void {
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    msg.data = .{ .target = target, .answer = .{ .semantic = null } };
    try self.out.push(self.pipe.io, msg);
}

fn retrySemantic(self: *Client, tmp: Allocator, doc: *Open, job: SemanticJob, cancelled: bool) !void {
    // A restarted server can lose resultId. Fall back at most once, and
    // never treat a highlighting error as failure of the language session.
    if (job.via == .delta) doc.tokens.clear(self.a);
    if (!job.retried) {
        if (job.via == .delta) return self.sendSemantic(tmp, doc, job.request, .full, true);
        if (cancelled) return self.sendSemantic(tmp, doc, job.request, job.via, true);
    }
    return self.semanticUnavailable(job.request.target);
}

fn receiveSemantic(self: *Client, tmp: Allocator, doc: *Open, job: SemanticJob, body: Value) !void {
    doc.semantic = null;
    self.semantic_pending -= 1;
    if (doc.revision != job.request.target.revision) return;
    const result = get(body, "result") orelse {
        const code = get(get(body, "error") orelse .null, "code") orelse Value.null;
        return self.retrySemantic(tmp, doc, job, code == .integer and (code.integer == -32802 or code.integer == -32801));
    };
    const msg = try Result.init(self.a);
    const decoded = doc.tokens.accept(self.a, tmp, msg.alloc(), self.legend, doc.text, job.via, result) catch |err| {
        msg.destroy();
        if (err == error.OutOfMemory) return err;
        return self.retrySemantic(tmp, doc, job, false);
    };
    errdefer msg.destroy();
    msg.data = .{ .target = job.request.target, .answer = .{ .semantic = decoded } };
    try self.out.push(self.pipe.io, msg);
}

// Inline labels have their own ticket and cancellation scope. A hover,
// completion or definition request must never be cancelled by scrolling.
pub fn cancelHints(self: *Client, tmp: Allocator) !void {
    const p = self.background orelse return;
    self.background = null;
    p.result.destroy();
    try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = p.id });
}

fn beginHints(self: *Client, tmp: Allocator, req: HintRequest) !void {
    try self.cancelHints(tmp);
    const doc = self.open.items[self.find(req.target.uid) orelse return];
    if (doc.revision != req.target.revision) return;
    const msg = try Result.init(self.a);
    const request = req.clone(msg.alloc()) catch |err| {
        msg.destroy();
        return err;
    };
    self.background = .{ .id = 0, .request = request, .result = msg, .started = Io.Clock.awake.now(self.pipe.io).toMilliseconds() };
    try self.nextHint(tmp);
}

fn nextHint(self: *Client, tmp: Allocator) !void {
    const p = if (self.background) |*job| job else return;
    const req = p.request;
    const doc = self.open.items[self.find(req.target.uid) orelse return self.cancelHints(tmp)];
    const td = .{ .uri = doc.uri };
    const count = if (self.inlay) req.ranges.len else if (self.signatures and req.features.parameters) req.calls.len else 0;
    if (p.next >= count or p.list.items.len >= Inlay.limit) {
        return self.finishHints(p.list.items);
    }
    self.sequence += 1;
    p.id = self.sequence;
    if (self.inlay) {
        try self.pipe.request(tmp, p.id, "textDocument/inlayHint", .{ .textDocument = td, .range = req.ranges[p.next] });
    } else {
        try self.pipe.request(tmp, p.id, "textDocument/signatureHelp", .{ .textDocument = td, .position = req.calls[p.next].args[0] });
    }
}

fn finishHints(self: *Client, items: ?[]const Inlay.Hint) !void {
    const p = self.background orelse return;
    p.result.data = .{ .target = p.request.target, .answer = .{ .hints = items } };
    try self.out.push(self.pipe.io, p.result);
    self.background = null;
}

pub fn expireHints(self: *Client, tmp: Allocator) !void {
    const p = self.background orelse return;
    try self.pipe.notify(tmp, "$/cancelRequest", .{ .id = p.id });
    try self.finishHints(null);
}

fn receiveHint(self: *Client, tmp: Allocator, result: Value) !void {
    const p = if (self.background) |*job| job else return;
    if (self.inlay) {
        if (result != .array and result != .null) return self.finishHints(null);
        try Inlay.parse(p.result.alloc(), &p.list, result, p.request.ranges[p.next], self.kind == .jdtls, p.request.features);
    } else {
        try Inlay.fromSignature(p.result.alloc(), &p.list, result, &p.request.calls[p.next]);
    }
    p.next += 1;
    try self.nextHint(tmp);
}

pub fn command(self: *Client, tmp: Allocator, cmd: Command) !void {
    switch (cmd) {
        .workspace_diagnostics => try self.pullWorkspace(tmp),
        .check_file => |path| try self.checkFile(tmp, path),
        .semantic => |req| try self.beginSemantic(tmp, req),
        .hints => |req| try self.beginHints(tmp, req),
        .cancel_hints => try self.cancelHints(tmp),
        .inspect => |target| try self.inspect(tmp, target),
        .cancel_inspect => try self.cancelInspection(tmp),
        .update => |snapshot| {
            if (self.find(check_uid)) |i| {
                if (samePath(self.open.items[i].path, snapshot.path)) try self.endCheck(tmp);
            }
            try self.sendSnapshot(tmp, snapshot);
        },
        .close => |uid| try self.close(tmp, uid),
        .cancel => try self.cancel(tmp),
        .request => |request| {
            try self.cancel(tmp);
            const target = request.target;
            const i = self.find(target.uid) orelse return self.fail(target, error.StaleLanguageResult);
            const doc = self.open.items[i];
            if (doc.revision != target.revision or target.offset > doc.text.len) return self.fail(target, error.StaleLanguageResult);
            self.sequence += 1;
            const id = self.sequence;
            const td = .{ .uri = doc.uri };
            const pos = try wire.position(doc.text, target.offset);
            const caps = self.providers;
            var route: Route = .standard;
            switch (request.action) {
                .formatting => {
                    if (!caps.formatting) return self.fail(target, error.FormattingUnsupported);
                    const options = Formatting.parameters(tmp, request.formatting, request.query) catch |err| return self.fail(target, err);
                    try self.pipe.request(tmp, id, "textDocument/formatting", .{ .textDocument = td, .options = options });
                },
                .symbols => {
                    // zig-analyzer's workspace symbols contain Zig declarations,
                    // while its ZON fields are exposed in documentSymbol.
                    if (caps.document_symbols and (!caps.workspace_symbols or server.Language.detect(doc.path) == .zon)) {
                        route = .document_symbols;
                        try self.pipe.request(tmp, id, "textDocument/documentSymbol", .{ .textDocument = td });
                    } else if (caps.workspace_symbols) {
                        try self.pipe.request(tmp, id, "workspace/symbol", .{ .query = request.query });
                    } else return self.reply(target, .{ .symbols = &.{} });
                },
                .references => {
                    if (!caps.references) return self.reply(target, .{ .references = &.{} });
                    try self.pipe.request(tmp, id, "textDocument/references", .{ .textDocument = td, .position = pos, .context = .{ .includeDeclaration = true } });
                },
                .completion, .definition, .counterpart, .declaration, .implementation, .hover => {
                    if (request.action == .definition and !caps.definition and caps.links) {
                        route = .document_links;
                        try self.pipe.request(tmp, id, "textDocument/documentLink", .{ .textDocument = td });
                    } else {
                        const method: []const u8 = switch (request.action) {
                            .completion => if (caps.completion) "textDocument/completion" else return self.reply(target, .{ .completion = &.{} }),
                            .definition, .counterpart => if (caps.definition) "textDocument/definition" else return self.fail(target, error.NoDefinition),
                            .declaration => if (caps.declaration) "textDocument/declaration" else if (caps.definition) "textDocument/definition" else return self.fail(target, error.NoDefinition),
                            .implementation => if (caps.implementation) "textDocument/implementation" else return self.fail(target, error.NoDefinition),
                            else => if (caps.hover) "textDocument/hover" else return self.fail(target, error.NoHover),
                        };
                        try self.pipe.request(tmp, id, method, .{ .textDocument = td, .position = pos });
                    }
                },
            }
            // Keep only the query needed for local filtering after this command's arena goes away.
            const query = if (route == .document_symbols) try self.a.dupe(u8, request.query) else "";
            self.pending = .{ .id = id, .request = .{ .action = request.action, .target = target, .query = query, .matching = request.matching }, .started = Io.Clock.awake.now(self.pipe.io).toMilliseconds(), .route = route };
        },
    }
}

fn serverRequest(self: *Client, tmp: Allocator, id: Value, method: []const u8, params: Value) !void {
    if (self.kind == .yaml and std.mem.eql(u8, method, "vscode/content"))
        return self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32001, .message = "Zide disabled external YAML schemas" } });
    if (std.mem.eql(u8, method, "workspace/diagnostic/refresh")) {
        try self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = @as(?bool, null) });
        for (self.open.items) |*doc| try self.pullDiagnostics(tmp, doc);
        if (self.workspace_requested) try self.pullWorkspace(tmp);
        return;
    }
    if (documents.acceptRegistration(method, params))
        return self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = @as(?bool, null) });
    if (std.mem.eql(u8, method, "workspace/configuration")) {
        const items = get(params, "items") orelse return error.InvalidLspReply;
        if (items != .array or items.array.items.len > 1024) return error.InvalidLspReply;
        const values = try tmp.alloc(Value, items.array.items.len);
        @memset(values, .null);
        if (self.settings != .null) {
            for (items.array.items, values) |item, *v| {
                const section = string(item, "section") orelse "";
                var it = std.mem.tokenizeScalar(u8, section, '.');
                v.* = self.settings;
                while (it.next()) |key| v.* = get(v.*, key) orelse .null;
            }
        }
        try self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = values });
        return;
    }
    if (std.mem.eql(u8, method, "workspace/workspaceFolders"))
        return self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = .{self.folder()} });
    const refresh_tokens = std.mem.eql(u8, method, "workspace/semanticTokens/refresh");
    if (refresh_tokens or std.mem.eql(u8, method, "workspace/inlayHint/refresh")) {
        try self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = @as(?bool, null) });
        const msg = try Result.init(self.a);
        errdefer msg.destroy();
        msg.data = .{ .target = .{ .uid = 0, .revision = 0 }, .answer = if (refresh_tokens) .refresh_semantic else .refresh_hints };
        return self.out.push(self.pipe.io, msg);
    }
    for ([_][]const u8{ "window/workDoneProgress/create", "window/showMessageRequest" }) |name| {
        if (std.mem.eql(u8, method, name)) return self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .result = @as(?bool, null) });
    }
    // Deliberately decline workspace/applyEdit, executeCommand, etc.
    try self.pipe.send(tmp, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "Method not supported" } });
}

// A document-only server sees one additional short-lived snapshot. It is
// never a Workspace tab, does not receive editor requests and yields to a
// real didOpen immediately. Both push and pull replies use the same path.
const check_uid = std.math.maxInt(u64);

fn checkFile(self: *Client, tmp: Allocator, path: []const u8) !void {
    defer if (self.check_started == null) self.progress.checking.store(false, .release);
    if (self.check_started != null) return;
    for (self.open.items) |doc| if (samePath(doc.path, path)) return;
    const bytes = std.Io.Dir.cwd().readFileAlloc(self.pipe.io, path, tmp, .limited(2 << 20)) catch {
        self.progress.incomplete.store(true, .release);
        return;
    };
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.findScalar(u8, bytes, 0) != null) {
        self.progress.incomplete.store(true, .release);
        return;
    }
    try self.sendSnapshot(tmp, .{ .uid = check_uid, .revision = 0, .path = path, .text = bytes });
    self.check_started = Io.Clock.awake.now(self.pipe.io).toMilliseconds();
}

fn endCheck(self: *Client, tmp: Allocator) !void {
    try self.close(tmp, check_uid);
    self.check_started = null;
    self.progress.checking.store(false, .release);
}

pub fn expireCheck(self: *Client, now: i64) !void {
    if (self.workspace_request) |id| {
        if (now - self.workspace_started < 30000) return;
        var tmp = std.heap.ArenaAllocator.init(self.a);
        defer tmp.deinit();
        try self.pipe.notify(tmp.allocator(), "$/cancelRequest", .{ .id = id });
        self.workspace_request = null;
        self.progress.workspace_failed.store(true, .release);
        self.progress.checking.store(false, .release);
        return;
    }
    const start = self.check_started orelse return;
    if (now - start < 10000) return;
    self.progress.incomplete.store(true, .release);
    var arena = std.heap.ArenaAllocator.init(self.a);
    defer arena.deinit();
    try self.endCheck(arena.allocator());
}

fn diagnostics(self: *Client, tmp: Allocator, params: Value) !void {
    const uri = string(params, "uri") orelse return;
    const file = wire.decodeUri(tmp, uri) catch return;
    const list = get(params, "diagnostics") orelse return;
    if (list != .array) return;
    for (self.open.items) |doc| {
        if (!samePath(doc.path, file)) continue;
        if (number(params, "version")) |v| if (v != doc.version) return;
        return self.publishDiagnostics(tmp, doc, list);
    }
    // clangd clears the editor's squiggles after didClose. This is not a
    // new analysis of the file and must not erase the project result.
    if (list.array.items.len == 0 and samePath(self.last_check, file)) {
        self.a.free(self.last_check);
        self.last_check = "";
        return;
    }
    // Servers can publish errors in dependencies that have never had a tab.
    try self.projectReports(tmp, &.{.{ .file = file, .list = list }});
}

fn parseDiagnostics(a: Allocator, list: Value) ![]const Diagnostic {
    var out: std.ArrayList(Diagnostic) = .empty;
    for (list.array.items) |issue| {
        const range = get(issue, "range") orelse continue;
        const start = wire.parsePosition(get(range, "start") orelse continue) catch continue;
        const end = wire.parsePosition(get(range, "end") orelse continue) catch start;
        const text = string(issue, "message") orelse continue;
        try out.append(a, .{ .start = start, .end = end, .severity = number(issue, "severity") orelse 1, .message = try a.dupe(u8, text) });
    }
    return out.items;
}

fn publishDiagnostics(self: *Client, tmp: Allocator, doc: Open, list: Value) !void {
    if (list != .array) return;
    if (doc.uid == check_uid) {
        try self.projectReports(tmp, &.{.{ .file = doc.path, .list = list }});
        return self.endCheck(tmp);
    }
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    msg.data = .{ .target = .{ .uid = doc.uid, .revision = doc.revision }, .answer = .{ .diagnostics = try parseDiagnostics(msg.alloc(), list) } };
    try self.out.push(self.pipe.io, msg);
}

fn pullWorkspace(self: *Client, tmp: Allocator) !void {
    if (!self.providers.workspace_diagnostics or self.workspace_request != null or self.progress.workspace_failed.load(.acquire)) return;
    self.workspace_requested = true;
    self.sequence += 1;
    self.workspace_request = self.sequence;
    self.workspace_started = Io.Clock.awake.now(self.pipe.io).toMilliseconds();
    self.progress.checking.store(true, .release);
    try self.pipe.request(tmp, self.sequence, "workspace/diagnostic", .{ .previousResultIds = &[_]struct { uri: []const u8, value: []const u8 }{} });
}

const RawReport = struct { file: []const u8, list: Value };

/// Share one mailbox item for a whole response. Empty reports matter as
/// much as errors: they remove stale results after an edit or a rebuild.
fn projectReports(self: *Client, tmp: Allocator, reports: []const RawReport) !void {
    if (reports.len == 0) return;
    const root = try wire.decodeUri(tmp, self.root_uri);
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    const a = msg.alloc();
    var batch: std.ArrayList(FileReport) = .empty;
    for (reports) |report| {
        if (report.list != .array or !@import("../workspace/path.zig").contains(root, report.file)) continue;
        try batch.append(a, .{ .path = try a.dupe(u8, report.file), .items = try parseDiagnostics(a, report.list) });
    }
    if (batch.items.len == 0) return msg.destroy();
    msg.data = .{ .target = .{ .uid = 0, .revision = 0 }, .answer = .{ .project_diagnostics = batch.items } };
    try self.out.push(self.pipe.io, msg);
}

fn receiveReports(self: *Client, tmp: Allocator, value: Value) !void {
    var reports: std.ArrayList(RawReport) = .empty;
    if (value == .array) {
        for (value.array.items) |report| {
            const uri = string(report, "uri") orelse continue;
            const file = wire.decodeUri(tmp, uri) catch continue;
            try reports.append(tmp, .{ .file = file, .list = get(report, "items") orelse continue });
        }
    } else if (value == .object) {
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const file = wire.decodeUri(tmp, entry.key_ptr.*) catch continue;
            try reports.append(tmp, .{ .file = file, .list = get(entry.value_ptr.*, "items") orelse continue });
        }
    }
    try self.projectReports(tmp, reports.items);
}

fn notify(self: *Client, tmp: Allocator, method: []const u8, params: Value) !void {
    if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) return self.diagnostics(tmp, params);
    if (std.mem.eql(u8, method, "$/progress")) {
        // clangd sends other work-done notifications too. Only its index's
        // token can declare cross-file navigation ready.
        if (self.kind == .clangd and !std.mem.eql(u8, string(params, "token") orelse "", "backgroundIndexProgress")) return;
        const val = get(params, "value") orelse return;
        const state = string(val, "kind") orelse return;
        if (std.mem.eql(u8, state, "end")) {
            self.progress.percent.store(100, .release);
            _ = self.progress.completed.fetchAdd(1, .release);
        } else if (number(val, "percentage")) |percent| self.progress.percent.store(@intCast(@min(100, percent)), .release) else if (std.mem.eql(u8, state, "begin")) self.progress.percent.store(0, .release);
    }
}

fn parseAnswer(a: Allocator, pending: Pending, doc: Open, result: Value) !Answer {
    const request = pending.request;
    switch (pending.route) {
        .document_symbols => return .{ .symbols = try navigation.documentSymbols(a, doc.path, request.query, result) },
        .document_links => return .{ .definition = try navigation.definitionAtLink(a, try wire.position(doc.text, request.target.offset), result) },
        .standard => {},
    }
    return switch (request.action) {
        .completion => blk: {
            const q = wire.Query{ .text = doc.text, .path = doc.path, .offset = request.target.offset, .revision = doc.revision, .matching = request.matching };
            const list = try wire.completions(a, q, result);
            break :blk .{ .completion = if (list.len == 0) try @import("local_completions.zig").fallback(a, q) else list };
        },
        .definition => .{ .definition = try wire.definition(a, result) },
        .hover => .{ .hover = try hoverText(a, result) },
        .references, .counterpart, .declaration, .implementation => .{ .references = try locations(a, result, false) },
        .symbols => .{ .symbols = try locations(a, result, true) },
        .formatting => .{ .formatting = try Formatting.apply(a, doc.text, result, 4 * 1024 * 1024) },
    };
}

/// Can process arbitrary notifications and server requests while an interactive
/// request is in flight. Late replies to cancelled IDs are harmless.
pub fn receive(self: *Client, frame: *transport.Frame) !void {
    const body = frame.data;
    const tmp = frame.alloc();
    if (string(body, "method")) |method| {
        const params = get(body, "params") orelse Value.null;
        if (get(body, "id")) |id| return self.serverRequest(tmp, id, method, params);
        return self.notify(tmp, method, params);
    }
    const id = get(body, "id") orelse return;
    if (id != .integer) return;
    if (id.integer == 1 and !self.ready) {
        const caps = get(body, "result") orelse return error.LanguageInitializationFailed;
        return self.initialized(tmp, caps);
    }
    if (self.background) |p| if (id.integer == p.id) {
        const result = get(body, "result") orelse return self.finishHints(null);
        return self.receiveHint(tmp, result);
    };
    if (self.inspection) |p| if (id.integer == p.id) {
        self.inspection = null;
        const i = self.find(p.target.uid) orelse return;
        if (self.open.items[i].revision != p.target.revision) return;
        const value = hoverText(tmp, get(body, "result") orelse .null) catch |err| switch (err) {
            error.NoHover => "",
            else => return err,
        };
        return self.reply(p.target, .{ .inspection = value });
    };
    if (self.semantic_pending != 0) {
        for (self.open.items) |*doc| {
            const job = doc.semantic orelse continue;
            if (id.integer == job.id) return self.receiveSemantic(tmp, doc, job, body);
        }
    }
    if (self.workspace_request == id.integer) {
        self.workspace_request = null;
        defer self.progress.checking.store(false, .release);
        const reports = get(get(body, "result") orelse .null, "items") orelse .null;
        if (reports != .array) return self.progress.workspace_failed.store(true, .release);
        return self.receiveReports(tmp, reports);
    }
    if (self.providers.pull_diagnostics) {
        for (self.open.items) |*doc| {
            switch (doc.diagnostic.finish(id.integer, body)) {
                .stale => continue,
                .retry => return self.sendDiagnosticRequest(tmp, doc),
                .finished => {},
            }
            const report = get(body, "result") orelse return;
            if (get(report, "relatedDocuments")) |related| try self.receiveReports(tmp, related);
            return self.publishDiagnostics(tmp, doc.*, get(report, "items") orelse return);
        }
    }
    const pending = self.pending orelse return;
    if (id.integer != pending.id) return;
    self.pending = null;
    defer pending.release(self.a);
    const target = pending.request.target;
    const i = self.find(target.uid) orelse return;
    const doc = self.open.items[i];
    if (doc.revision != target.revision) return;
    const result = get(body, "result") orelse return self.fail(target, error.LanguageServerError);
    // Only the selected, bounded payload crosses the worker/UI boundary.
    const answer = parseAnswer(tmp, pending, doc, result) catch |err| {
        if (err == error.NoDefinition and pending.request.action == .definition and self.kind == .clangd and server.Language.isHeader(doc.path)) {
            if (@import("../editor/native_symbol.zig").inHeader(doc.text, target.offset)) |offset| {
                const pos = wire.position(doc.text, offset) catch return self.fail(target, err);
                return self.reply(target, .{ .definition = .{ .path = doc.path, .position = pos } });
            }
        }
        // HTML definitions cover embedded languages. Its href and src
        // navigation is served separately as documentLink.
        if (err == error.NoDefinition and pending.route == .standard and self.providers.links) {
            self.sequence += 1;
            try self.pipe.request(tmp, self.sequence, "textDocument/documentLink", .{ .textDocument = .{ .uri = doc.uri } });
            self.pending = .{ .id = self.sequence, .request = pending.request, .started = pending.started, .route = .document_links };
            return;
        }
        return self.fail(target, err);
    };
    return self.reply(target, answer);
}

fn reply(self: *Client, target: Target, answer: Answer) !void {
    const msg = try Result.init(self.a);
    errdefer msg.destroy();
    msg.data = .{ .target = target, .answer = try copyAnswer(msg.alloc(), answer) };
    try self.out.push(self.pipe.io, msg);
}

fn copyAnswer(a: Allocator, answer: Answer) !Answer {
    switch (answer) {
        .completion => |items| {
            const list = try a.dupe(wire.Completion, items);
            for (list) |*item| {
                item.label = try a.dupe(u8, item.label);
                item.insert = try a.dupe(u8, item.insert);
                if (item.filter) |value| item.filter = try a.dupe(u8, value);
            }
            return .{ .completion = list };
        },
        .definition => |loc| return .{ .definition = .{ .position = loc.position, .path = try a.dupe(u8, loc.path) } },
        .hover => |str| return .{ .hover = try a.dupe(u8, str) },
        .inspection => |str| return .{ .inspection = try a.dupe(u8, str) },
        .formatting => |str| return .{ .formatting = try a.dupe(u8, str) },
        .symbols, .references => {
            const symbols = answer == .symbols;
            const hits = try a.dupe(Hit, if (symbols) answer.symbols else answer.references);
            for (hits) |*hit| {
                hit.name = try a.dupe(u8, hit.name);
                hit.path = try a.dupe(u8, hit.path);
            }
            return if (symbols) .{ .symbols = hits } else .{ .references = hits };
        },
        else => unreachable,
    }
}
fn locations(a: Allocator, result: Value, symbols: bool) ![]const Hit {
    if (result == .null) return &.{};
    if (!symbols and result == .object) {
        const loc = try wire.locationOf(a, result);
        const hits = try a.alloc(Hit, 1);
        hits[0] = .{ .path = loc.path, .position = loc.position, .name = "" };
        return hits;
    }
    if (result != .array) return error.InvalidLspReply;
    var hits: std.ArrayList(Hit) = .empty;
    for (result.array.items) |obj| {
        const loc = wire.locationOf(a, if (symbols) get(obj, "location") orelse continue else obj) catch continue;
        const name = if (symbols) string(obj, "name") orelse continue else "";
        try hits.append(a, .{ .path = loc.path, .position = loc.position, .name = name, .kind = number(obj, "kind") orelse 0 });
        if (hits.items.len == 512) break;
    }
    return hits.items;
}
fn hoverText(a: Allocator, result: Value) ![]const u8 {
    const contents = get(result, "contents") orelse return error.NoHover;
    const list = if (contents == .array) contents.array.items else &[_]Value{contents};
    var out: std.ArrayList(u8) = .empty;
    for (list) |obj| {
        const value = if (obj == .string) obj.string else string(obj, "value") orelse continue;
        // MarkedString arrays encode their code fences in the object type.
        const marked = obj == .object and string(obj, "language") != null;
        if (marked) {
            if (out.items.len + 5 >= 4096) break;
            if (out.items.len != 0) try out.append(a, '\n');
            try out.appendSlice(a, "```");
        }
        // VS Code web servers embed inline SVG badges in their Markdown.
        // The native text popup should show the documentation, not base64.
        var lines = std.mem.splitScalar(u8, value, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "(data:image/") != null) continue;
            if (out.items.len != 0) try out.append(a, '\n');
            try out.appendSlice(a, truncate(line, 4096 -| out.items.len));
            if (out.items.len >= 4096) break;
        }
        if (marked and out.items.len + 4 <= 4096) try out.appendSlice(a, "\n```");
        if (out.items.len >= 4096) break;
    }
    if (out.items.len == 0) return error.NoHover;
    return out.items;
}
pub fn truncate(bytes: []const u8, limit: usize) []const u8 {
    var len = @min(bytes.len, limit);
    while (len != 0 and len < bytes.len and bytes[len] & 0xc0 == 0x80) len -= 1;
    return bytes[0..len];
}
pub const samePath = @import("../workspace/path.zig").equal;

test "language server diagnostic retry ignores stale replies and honors only bounded server cancellations" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const retry = try std.json.parseFromSliceLeaky(Value, a,
        \\{"error":{"code":-32802,"data":{"retriggerRequest":true}}}
    , .{});
    var pending = DiagnosticRequest{ .id = 100 };
    try t.expectEqual(.stale, pending.finish(99, retry));
    try t.expectEqual(.stale, pending.finish(98, .null));
    try t.expectEqual(100, pending.id.?);
    for (0..DiagnosticRequest.max_retries) |i| {
        const id = pending.id.?;
        try t.expectEqual(.retry, pending.finish(id, retry));
        try t.expectEqual(.stale, pending.finish(id, retry));
        try t.expectEqual(i + 1, pending.retries);
        pending.id = id + 1;
    }
    try t.expectEqual(.finished, pending.finish(pending.id.?, retry));
    try t.expect(pending.id == null);
    for ([_][]const u8{
        \\{"error":{"code":-32800,"data":{"retriggerRequest":true}}}
        ,
        \\{"error":{"code":-32802,"data":{"retriggerRequest":false}}}
        ,
        \\{"error":{"code":-32802}}
        ,
        \\{"result":{"items":[]}}
        ,
    }) |json| {
        pending = .{ .id = 200 };
        try t.expectEqual(.finished, pending.finish(200, try std.json.parseFromSliceLeaky(Value, a, json, .{})));
        try t.expect(pending.id == null and pending.retries == 0);
    }
}

test "workspace diagnostics include closed files, respect root boundaries and fall back on protocol errors" {
    const t = std.testing;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    const sink = try files.dir.createFile(t.io, "out.lsp", .{});
    defer sink.close(t.io);
    var wake = Io.Event.unset;
    var pipe = transport.Pipe{ .a = t.allocator, .io = t.io, .wake = &wake, .child = undefined };
    pipe.child.stdin = sink;
    var out = Results{};
    defer out.drain(t.io);
    var progress = Progress{};
    var client = Client{ .a = t.allocator, .pipe = &pipe, .out = &out, .kind = .clangd, .root_uri = "file:///E:/demo", .database = null, .progress = &progress };
    defer client.deinit();
    const frame = try transport.Frame.init(t.allocator);
    defer frame.destroy();
    const tmp = frame.alloc();
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":1,"result":{"capabilities":{"diagnosticProvider":{"workspaceDiagnostics":true}}}}
    , .{});
    try client.receive(frame);
    const ready = out.pop(t.io).?;
    defer ready.destroy();
    try t.expect(ready.data.answer.ready.workspace_diagnostics);
    try client.command(tmp, .workspace_diagnostics);
    try t.expect(progress.checking.load(.acquire));
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":2,"result":{"items":[
        \\ {"uri":"file:///E:/demo/main.cpp","items":[{"range":{"start":{"line":8,"character":2},"end":{"line":8,"character":6}},"message":"wrong type\n   ^"}]},
        \\ {"uri":"file:///E:/demo/fixed.cpp","items":[]},
        \\ {"uri":"file:///E:/demo-mirror/other.cpp","items":[]}
        \\]}}
    , .{});
    try client.receive(frame);
    try t.expect(!progress.checking.load(.acquire));
    const msg = out.pop(t.io).?;
    defer msg.destroy();
    const reports = msg.data.answer.project_diagnostics;
    try t.expectEqual(2, reports.len);
    try t.expectEqual(1, reports[0].items.len);
    try t.expectEqual(0, reports[1].items.len);
    try t.expectEqualStrings("wrong type\n   ^", reports[0].items[0].message);
    try t.expectEqual(8, reports[0].items[0].start.line);
    try client.command(tmp, .workspace_diagnostics);
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":3,"error":{"code":-32601,"message":"not supported"}}
    , .{});
    try client.receive(frame);
    try t.expect(progress.workspace_failed.load(.acquire) and !progress.checking.load(.acquire));
}

test "a bad semantic delta recovers once and leaves foreground requests alone" {
    const t = std.testing;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    const sink = try files.dir.createFile(t.io, "out.lsp", .{});
    defer sink.close(t.io);
    var wake = Io.Event.unset;
    var pipe = transport.Pipe{ .a = t.allocator, .io = t.io, .wake = &wake, .child = undefined };
    pipe.child.stdin = sink;
    var out = Results{};
    defer out.drain(t.io);
    var progress = Progress{};
    var client = Client{ .a = t.allocator, .pipe = &pipe, .out = &out, .kind = .clangd, .root_uri = "file:///E:/demo", .database = null, .progress = &progress };
    defer client.deinit();
    const frame = try transport.Frame.init(t.allocator);
    defer frame.destroy();
    const tmp = frame.alloc();
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":1,"result":{"capabilities":{"definitionProvider":true,"semanticTokensProvider":{"legend":{"tokenTypes":["function"]},"full":{"delta":true}}}}}
    , .{});
    try client.receive(frame);
    out.pop(t.io).?.destroy();
    const snapshot = Snapshot{ .uid = 7, .revision = 1, .path = "E:/demo/a.cpp", .text = "main" };
    const target = Target{ .uid = 7, .revision = 1, .ticket = 55 };
    try client.command(tmp, .{ .update = snapshot });
    try client.command(tmp, .{ .semantic = .{ .target = target } });
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":2,"result":{"resultId":"first","data":[0,0,4,0,0]}}
    , .{});
    try client.receive(frame);
    const first = out.pop(t.io).?;
    defer first.destroy();
    try t.expectEqual(.full, first.data.answer.semantic.?.method);
    try client.command(tmp, .{ .request = .{ .target = target, .action = .definition } });
    try client.command(tmp, .{ .semantic = .{ .target = target } });
    const doc = &client.open.items[0];
    try t.expectEqual(.delta, doc.semantic.?.via);
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":4,"result":{"resultId":"wrong","edits":[{"start":66,"deleteCount":5}]}}
    , .{});
    try client.receive(frame);
    try t.expectEqual(.full, doc.semantic.?.via);
    try t.expectEqual(5, doc.semantic.?.id);
    try t.expectEqual(3, client.pending.?.id);
    try t.expectEqual(1, client.semantic_pending);
    try t.expect(doc.tokens.id == null);
    try client.receive(frame); // duplicate response to the rejected delta
    try t.expect(out.pop(t.io) == null);
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":5,"result":{"resultId":"recovered","data":[0,0,4,0,0]}}
    , .{});
    try client.receive(frame);
    const recovered = out.pop(t.io).?;
    defer recovered.destroy();
    try t.expectEqualStrings("recovered", doc.tokens.id.?);
    try t.expectEqual(1, recovered.data.answer.semantic.?.spans.len);
    try t.expectEqual(0, client.semantic_pending);
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp,
        \\{"id":"reload","method":"workspace/semanticTokens/refresh"}
    , .{});
    try client.receive(frame);
    const refresh = out.pop(t.io).?;
    defer refresh.destroy();
    try t.expect(refresh.data.answer == .refresh_semantic);
    try client.command(tmp, .{ .semantic = .{ .target = target } });
    const stale = doc.semantic.?.id;
    try client.expireSemantics(doc.semantic.?.started + 12_001);
    const expired = out.pop(t.io).?;
    defer expired.destroy();
    try t.expect(expired.data.answer.semantic == null);
    try t.expectEqual(3, client.pending.?.id);
    frame.data = try std.json.parseFromSliceLeaky(Value, tmp, try std.fmt.allocPrint(tmp, "{{\"id\":{d},\"result\":null}}", .{stale}), .{});
    try client.receive(frame);
    try t.expect(out.pop(t.io) == null and client.semantic_pending == 0);
    try client.command(tmp, .{ .semantic = .{ .target = target } });
    try client.command(tmp, .{ .close = 7 });
    try t.expect(client.open.items.len == 0 and client.semantic_pending == 0);
}
