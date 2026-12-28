//! One LLDB DAP session per local workspace layer. All model mutations happen
//! in poll() or input handlers on the window thread. Each stop, thread switch
//! and frame switch invalidates older replies before releasing their storage.
const std = @import("std");
const Adapter = @import("adapter.zig");
pub const model = @import("model.zig");
const wire = @import("../lsp/protocol.zig");
const api = @import("win").api;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Value = std.json.Value;
const get = model.get;
const field = model.field;
const integer = model.integer;
const array = model.array;
const flag = model.flag;
const Session = @This();

const Request = enum {
    initialize,
    launch,
    setBreakpoints,
    configurationDone,
    pause,
    @"continue",
    next,
    stepIn,
    stepOut,
    disconnect,
    threads,
    stackTrace,
    scopes,
    variables,
    disassemble,
    fn snapshot(kind: Request) bool {
        return switch (kind) {
            .threads, .stackTrace, .scopes, .variables, .disassemble => true,
            else => false,
        };
    }
    fn execution(kind: Request) bool {
        return switch (kind) {
            .@"continue", .next, .stepIn, .stepOut => true,
            else => false,
        };
    }
};
pub const Step = enum { run, over, into, out, over_instruction, into_instruction };
const Pending = struct {
    kind: Request,
    seq: u32,
    epoch: u64,
    variable: ?*model.Variable = null,
    retry: bool = false,
};
const Args = struct {
    variable: ?*model.Variable = null,
    retry: bool = false,
};
const max_breakpoints = 96;
const max_variables = 4096;
const max_output = 128;

a: Allocator,
io: Io,
env: *const Env,
adapter: ?*Adapter = null,
state: model.State = .idle,
target: []const u8 = "",
native_main: bool = false,
cwd: []const u8 = "",
arguments: []const []const u8 = &.{},
environment: []const []const u8 = &.{},
seq: u32 = 0,
pending: std.ArrayList(Pending) = .empty,
initialized: bool = false,
configured: bool = false,
can_disassemble: bool = false,
can_step_instruction: bool = false,
stop_ms: u64 = 0,
launch_ms: u64 = 0,
restart_after_close: bool = false,
exit_code: ?i64 = null,
reason: []const u8 = "",
console: model.Console = .{},
/// Invoked synchronously for adapter failures, never for the program's stderr.
on_failure: ?struct {
    context: *anyopaque,
    send: *const fn (*anyopaque, []const u8) void,
} = null,
breakpoints: std.ArrayList(model.Breakpoint) = .empty,
threads: []const model.Thread = &.{},
thread_id: i64 = 0,
frames: []const model.Frame = &.{},
selected: usize = 0,
scopes: []model.Variable = &.{},
variable_count: usize = 0,
disassembly: model.Disassembly = .{},
instruction_unavailable: bool = false,
epoch: u64 = 0,
stop_data: Arena,
stack_data: Arena,
details: Arena,
follow: bool = false,
stop_count: usize = 0,

pub fn init(a: Allocator, io: Io, env: *const Env) Session {
    return .{ .a = a, .io = io, .env = env, .stop_data = .init(a), .stack_data = .init(a), .details = .init(a) };
}
pub fn deinit(self: *Session) void {
    self.restart_after_close = false;
    if (self.adapter) |adapter| {
        self.disconnect() catch {};
        adapter.finish(1000);
    }
    self.pending.deinit(self.a);
    self.stop_data.deinit();
    self.stack_data.deinit();
    self.details.deinit();
    self.console.clear(self.a);
    for (self.breakpoints.items) |bp| self.a.free(bp.source.file);
    self.breakpoints.deinit(self.a);
    self.freeTarget();
}
fn freeTarget(self: *Session) void {
    self.a.free(self.target);
    self.a.free(self.cwd);
    for (self.arguments) |arg| self.a.free(arg);
    self.a.free(self.arguments);
    for (self.environment) |pair| self.a.free(pair);
    self.a.free(self.environment);
}
pub fn configure(self: *Session, file: []const u8, cwd: []const u8, args: []const []const u8) !void {
    return self.configureLaunch(file, cwd, args, &.{});
}
pub fn configureLaunch(self: *Session, file: []const u8, cwd: []const u8, args: []const []const u8, environment: []const []const u8) !void {
    if (self.adapter != null) return error.DebugSessionActive;
    if (!std.fs.path.isAbsolute(file) or !std.ascii.endsWithIgnoreCase(file, ".exe") or
        !std.fs.path.isAbsolute(cwd) or args.len > 256) return error.InvalidDebugTarget;
    if ((try Io.Dir.cwd().statFile(self.io, file, .{})).kind != .file or
        (try Io.Dir.cwd().statFile(self.io, cwd, .{})).kind != .directory) return error.InvalidDebugTarget;
    const program = try self.a.dupe(u8, file);
    errdefer self.a.free(program);
    const directory = try self.a.dupe(u8, cwd);
    errdefer self.a.free(directory);
    const copy = try duplicateStrings(self.a, args);
    errdefer {
        for (copy) |arg| self.a.free(arg);
        self.a.free(copy);
    }
    const vars = try duplicateStrings(self.a, environment);
    self.freeTarget();
    self.environment = vars;
    self.target = program;
    self.native_main = false;
    self.cwd = directory;
    self.arguments = copy;
    self.state = .idle;
    self.exit_code = null;
}

fn duplicateStrings(a: Allocator, args: []const []const u8) ![]const []const u8 {
    const copy = try a.alloc([]const u8, args.len);
    errdefer a.free(copy);
    var n: usize = 0;
    errdefer for (copy[0..n]) |arg| a.free(arg);
    for (args) |arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidDebugTarget;
        copy[n] = try a.dupe(u8, arg);
        n += 1;
    }
    return copy;
}

fn send(self: *Session, kind: Request, args: anytype, extra: Args) !u32 {
    const adapter = self.adapter orelse return error.NoDebugSession;
    try self.pending.ensureUnusedCapacity(self.a, 1);
    self.seq += 1;
    try adapter.send(.{ .seq = self.seq, .type = "request", .command = @tagName(kind), .arguments = args });
    self.pending.appendAssumeCapacity(.{
        .kind = kind,
        .seq = self.seq,
        .epoch = self.epoch,
        .variable = extra.variable,
        .retry = extra.retry,
    });
    return self.seq;
}

pub fn start(self: *Session) !void {
    if (self.adapter != null) return error.DebugSessionActive;
    if (self.target.len == 0) return error.InvalidDebugTarget;
    self.clearStop();
    self.console.clear(self.a);
    self.exit_code = null;
    self.restart_after_close = false;
    self.stop_count = 0;
    self.stop_ms = 0;
    self.launch_ms = api.GetTickCount64();
    self.initialized = false;
    self.configured = false;
    self.can_disassemble = false;
    self.can_step_instruction = false;
    self.state = .starting;
    errdefer self.state = .failed;
    self.adapter = try Adapter.start(self.a, self.io, self.env);
    errdefer self.finish();
    _ = try self.send(.initialize, .{
        .clientID = "zide",
        .clientName = "Zide",
        .adapterID = "lldb-dap",
        .pathFormat = "path",
        .linesStartAt1 = true,
        .columnsStartAt1 = true,
        .supportsVariableType = true,
        .supportsVariablePaging = false,
        .supportsMemoryReferences = true,
        .supportsRunInTerminalRequest = false,
        .supportsProgressReporting = false,
    }, .{});
}
fn finish(self: *Session) void {
    if (self.adapter) |adapter| adapter.finish(0);
    self.adapter = null;
    self.initialized = false;
    self.pending.clearRetainingCapacity();
    for (self.breakpoints.items) |*bp| {
        bp.id = null;
        bp.sequence = 0;
        bp.verified = false;
        bp.actual = 0;
    }
    self.clearStop();
    if (self.state != .failed) self.state = .exited;
}
fn disconnect(self: *Session) !void {
    if (self.adapter == null or self.stop_ms != 0) return;
    self.stop_ms = api.GetTickCount64();
    _ = try self.send(.disconnect, .{ .terminateDebuggee = true }, .{});
}
pub fn stop(self: *Session, restart: bool) !void {
    self.restart_after_close = restart;
    if (self.adapter == null) {
        if (restart) try self.start();
        return;
    }
    self.state = .stopping;
    self.clearStop();
    try self.disconnect();
}
fn reportFailure(self: *Session, message: []const u8) !void {
    if (self.on_failure) |sink| sink.send(sink.context, message);
    self.console.partial = false;
    defer self.console.partial = false;
    try self.console.append(self.a, message, true);
}
fn fail(self: *Session, message: []const u8) !void {
    self.state = .failed;
    self.restart_after_close = false;
    self.clearStop();
    try self.reportFailure(message);
    self.disconnect() catch self.finish();
}
pub fn pause(self: *Session) !void {
    if (self.state != .running) return;
    _ = try self.send(.pause, .{ .threadId = self.thread_id }, .{});
    self.state = .pausing;
}
pub fn step(self: *Session, action: Step) !void {
    if (self.state != .paused or self.thread_id == 0) return;
    const instruction = action == .into_instruction or action == .over_instruction;
    if (instruction and !self.can_step_instruction) return error.NoInstructionStepping;
    const request: Request = switch (action) {
        .run => .@"continue",
        .into, .into_instruction => .stepIn,
        .over, .over_instruction => .next,
        .out => .stepOut,
    };
    if (request == .@"continue") {
        _ = try self.send(request, .{ .threadId = self.thread_id }, .{});
    } else {
        _ = try self.send(request, .{ .threadId = self.thread_id, .granularity = @as([]const u8, if (instruction) "instruction" else "statement") }, .{});
    }
    self.state = .running;
    self.clearStop();
}
pub fn breakpoint(self: *const Session, file: []const u8, line: usize) ?usize {
    for (self.breakpoints.items, 0..) |bp, n| {
        if (bp.source.line == line and model.samePath(file, bp.source.file)) return n;
    }
    return null;
}
pub fn toggle(self: *Session, file: []const u8, line: usize) !void {
    if (line == 0 or !std.fs.path.isAbsolute(file)) return error.InvalidBreakpoint;
    if (self.breakpoint(file, line)) |n| {
        const old = self.breakpoints.orderedRemove(n);
        defer self.a.free(old.source.file);
        try self.syncBreakpoints(old.source.file);
    } else {
        if (self.breakpoints.items.len >= max_breakpoints) return error.TooManyBreakpoints;
        try self.breakpoints.ensureUnusedCapacity(self.a, 1);
        self.breakpoints.appendAssumeCapacity(.{ .source = .{ .file = try self.a.dupe(u8, file), .line = line } });
        try self.syncBreakpoints(file);
    }
}

fn syncBreakpoints(self: *Session, file: []const u8) !void {
    if (!self.initialized or self.stop_ms != 0) return;
    var requested: [max_breakpoints]struct { line: usize } = undefined;
    var n: usize = 0;
    for (self.breakpoints.items) |bp| {
        if (!model.samePath(bp.source.file, file)) continue;
        requested[n] = .{ .line = bp.source.line };
        n += 1;
    }
    const seq = try self.send(.setBreakpoints, .{
        .source = .{ .path = file, .name = std.fs.path.basename(file) },
        .breakpoints = requested[0..n],
        .sourceModified = false,
    }, .{});
    for (self.breakpoints.items) |*bp| {
        if (model.samePath(file, bp.source.file)) bp.sequence = seq;
    }
}
fn configuredIfReady(self: *Session) !void {
    if (!self.initialized or self.configured or self.stop_ms != 0) return;
    for (self.pending.items) |item| if (item.kind == .setBreakpoints) return;
    self.configured = true;
    _ = try self.send(.configurationDone, struct {}{}, .{});
}
fn resetDetails(self: *Session) void {
    self.epoch +%= 1;
    self.follow = false;
    self.scopes = &.{};
    self.variable_count = 0;
    self.disassembly = .{};
    self.instruction_unavailable = false;
    _ = self.details.reset(.free_all);
}
fn resetFrames(self: *Session) void {
    self.resetDetails();
    self.frames = &.{};
    self.selected = 0;
    _ = self.stack_data.reset(.free_all);
}
fn clearStop(self: *Session) void {
    self.resetFrames();
    self.threads = &.{};
    self.reason = "";
    _ = self.stop_data.reset(.free_all);
}
pub fn frame(self: *const Session) ?model.Frame {
    return if (self.selected < self.frames.len) self.frames[self.selected] else null;
}
pub fn selectThread(self: *Session, id: i64) !void {
    if (self.state != .paused) return;
    self.resetFrames();
    self.thread_id = id;
    _ = try self.send(.stackTrace, .{ .threadId = id, .startFrame = 0, .levels = 96 }, .{});
}
pub fn selectFrame(self: *Session, i: usize) !void {
    if (self.state != .paused or i >= self.frames.len) return;
    self.resetDetails();
    self.selected = i;
    self.follow = true;
    const selected = self.frames[i];
    _ = try self.send(.scopes, .{ .frameId = selected.id }, .{});
    if (selected.pc) |pc| if (self.can_disassemble) try self.readInstructions(pc, false);
}
fn readInstructions(self: *Session, pc: u64, retry: bool) !void {
    var buf: [20]u8 = undefined;
    _ = try self.send(.disassemble, .{
        .memoryReference = try std.fmt.bufPrint(&buf, "0x{x}", .{pc}),
        .instructionOffset = if (retry) @as(i32, 0) else -12,
        .instructionCount = 96,
        .resolveSymbols = true,
    }, .{ .retry = retry });
}
/// Request children without changing the expansion state of the variables pane.
pub fn loadChildren(self: *Session, variable: *model.Variable) !void {
    if (variable.ref <= 0 or variable.loading or variable.children != null or self.variable_count >= max_variables) return;
    _ = try self.send(.variables, .{ .variablesReference = variable.ref, .start = 0, .count = @min(max_variables - self.variable_count, 256) }, .{ .variable = variable });
    variable.loading = true;
}
pub fn toggleVariable(self: *Session, ref: i64) !void {
    const variable = model.Variable.find(self.scopes, ref) orelse return;
    variable.open = !variable.open;
    if (variable.open) try self.loadChildren(variable);
}
pub fn loadRegisters(self: *Session) !void {
    for (self.scopes) |*scope| if (scope.registers) {
        scope.open = true;
        try self.loadChildren(scope);
    };
}

fn stopped(self: *Session, body: Value) !void {
    self.clearStop();
    self.state = .paused;
    self.stop_count += 1;
    const desc = field(body, "description");
    self.reason = try self.stop_data.allocator().dupe(u8, if (desc.len != 0) desc else field(body, "reason"));
    self.thread_id = integer(body, "threadId") orelse 0;
    _ = try self.send(.threads, struct {}{}, .{});
}

fn event(self: *Session, name: []const u8, body: Value) !void {
    const eq = std.mem.eql;
    if (eq(u8, name, "output")) {
        const category = field(body, "category");
        if (!eq(u8, category, "telemetry"))
            try self.console.append(self.a, field(body, "output"), eq(u8, category, "stderr"));
    } else if (eq(u8, name, "exited") or eq(u8, name, "terminated")) {
        if (integer(body, "exitCode")) |code| self.exit_code = code;
        if (self.state != .failed) self.state = .exited;
        self.clearStop();
        try self.disconnect();
    } else if (self.stop_ms != 0) {
        return;
    } else if (eq(u8, name, "initialized")) {
        if (self.initialized) return;
        self.initialized = true;
        for (self.breakpoints.items) |bp| {
            if (bp.sequence == 0) try self.syncBreakpoints(bp.source.file);
        }
        try self.configuredIfReady();
    } else if (eq(u8, name, "stopped")) {
        try self.stopped(body);
    } else if (eq(u8, name, "continued")) {
        self.state = .running;
        self.clearStop();
    } else if (eq(u8, name, "breakpoint")) {
        const bp = get(body, "breakpoint") orelse return;
        const id = integer(bp, "id") orelse return;
        for (self.breakpoints.items) |*existing| if (existing.id == id) {
            existing.update(bp);
            if (eq(u8, field(body, "reason"), "removed")) existing.verified = false;
        };
    } else if (eq(u8, name, "capabilities")) {
        const caps = get(body, "capabilities") orelse return;
        if (get(caps, "supportsDisassembleRequest") != null) self.can_disassemble = flag(caps, "supportsDisassembleRequest");
        if (get(caps, "supportsSteppingGranularity") != null) self.can_step_instruction = flag(caps, "supportsSteppingGranularity");
    }
}

fn readThreads(self: *Session, body: Value) !void {
    const a = self.stop_data.allocator();
    var list: std.ArrayList(model.Thread) = .empty;
    var found = false;
    for (array(body, "threads")) |item| {
        const id = integer(item, "id") orelse continue;
        found = found or id == self.thread_id;
        try list.append(a, .{ .id = id, .name = try a.dupe(u8, field(item, "name")) });
    }
    self.threads = list.items;
    if (!found and self.threads.len != 0) self.thread_id = self.threads[0].id;
    if (self.thread_id != 0) try self.selectThread(self.thread_id);
}
fn readFrames(self: *Session, body: Value) !void {
    const a = self.stack_data.allocator();
    var list: std.ArrayList(model.Frame) = .empty;
    for (array(body, "stackFrames")) |item| {
        const id = integer(item, "id") orelse continue;
        try list.append(a, .{
            .id = id,
            .name = try a.dupe(u8, field(item, "name")),
            .source = try .from(a, item, "source"),
            .pc = model.address(field(item, "instructionPointerReference")),
        });
    }
    self.frames = list.items;
    if (self.frames.len != 0) try self.selectFrame(0);
}
fn readVariables(self: *Session, body: Value, parent: ?*model.Variable) !void {
    const a = self.details.allocator();
    const values = array(body, if (parent == null) "scopes" else "variables");
    const n = @min(max_variables - self.variable_count, values.len);
    self.variable_count += n;
    const nodes = try a.alloc(model.Variable, n);
    for (values[0..n], nodes) |item, *node| node.* = try model.Variable.from(a, item);
    if (parent) |node| {
        node.loading = false;
        node.children = nodes;
        if (node.registers and nodes.len != 0 and nodes[0].ref != 0) {
            nodes[0].open = true;
            try self.loadChildren(&nodes[0]);
        }
    } else {
        self.scopes = nodes;
        for (nodes, values[0..n]) |*node, item| {
            if (node.registers or flag(item, "expensive")) continue;
            node.open = true;
            try self.loadChildren(node);
        }
    }
}
fn take(self: *Session, seq: i64) ?Pending {
    for (self.pending.items, 0..) |p, i| {
        if (p.seq != seq) continue;
        _ = self.pending.swapRemove(i);
        // Pending variable pointers refer to the frame arena. Reject stale
        // responses before inspecting any fields owned by that snapshot.
        if (p.kind.snapshot() and p.epoch != self.epoch) return null;
        return p;
    }
    return null;
}
fn answer(self: *Session, message: Value) !void {
    const p = self.take(integer(message, "request_seq") orelse return) orelse return;
    const body = get(message, "body") orelse Value.null;
    if (p.kind == .disconnect) {
        self.finish();
        return;
    }
    if (self.stop_ms != 0) return;
    if (!flag(message, "success")) {
        const error_text = field(message, "message");
        const reason = if (error_text.len != 0) error_text else @tagName(p.kind);
        if (p.kind == .initialize or p.kind == .launch or p.kind == .configurationDone) return self.fail(reason);
        if (p.kind == .disassemble) {
            const current = self.frame() orelse return;
            if (!p.retry) return self.readInstructions(current.pc orelse return, true);
            self.instruction_unavailable = true;
        }
        if (p.variable) |node| node.loading = false;
        try self.reportFailure(reason);
        if (p.kind == .setBreakpoints) try self.configuredIfReady();
        if (p.kind == .pause and self.state == .pausing) self.state = .running;
        if (p.kind.execution() and self.state == .running) try self.stopped(.null);
        return;
    }
    switch (p.kind) {
        .initialize => {
            self.can_disassemble = flag(body, "supportsDisassembleRequest");
            self.can_step_instruction = flag(body, "supportsSteppingGranularity");
            // On Windows the PE entry point is a CRT startup routine. For a
            // native CMake target without user breakpoints, stop once at the
            // program's own entry function. Do not persist this breakpoint.
            const stop_at_main = self.native_main and self.breakpoints.items.len == 0;
            const before_run: []const []const u8 = if (stop_at_main)
                &.{"breakpoint set --one-shot true --name main --name wmain --name WinMain --name wWinMain"}
            else
                &.{};
            _ = try self.send(.launch, .{
                .program = self.target,
                .cwd = self.cwd,
                .args = self.arguments,
                .env = self.environment,
                .stopOnEntry = self.breakpoints.items.len == 0 and !stop_at_main,
                .preRunCommands = before_run,
                .disableASLR = false,
                .initCommands = .{"settings set target.x86-disassembly-flavor intel"},
            }, .{});
        },
        .setBreakpoints => {
            const results = array(body, "breakpoints");
            var n: usize = 0;
            for (self.breakpoints.items) |*bp| {
                if (bp.sequence != p.seq) continue;
                if (n < results.len) bp.update(results[n]);
                n += 1;
            }
            try self.configuredIfReady();
        },
        .configurationDone => if (self.state == .starting) {
            self.state = .running;
        },
        .threads => try self.readThreads(body),
        .stackTrace => try self.readFrames(body),
        .scopes => try self.readVariables(body, null),
        .variables => try self.readVariables(body, p.variable orelse return),
        .disassemble => {
            const pc = (self.frame() orelse return).pc orelse return;
            const view = try model.Disassembly.parse(self.details.allocator(), body, pc);
            // Backward decoding of variable-width opcodes can fail at a
            // symbol boundary. Retry from the exact PC, never guess a row.
            if (view.current == null and !p.retry) return self.readInstructions(pc, true);
            self.instruction_unavailable = view.current == null;
            self.disassembly = view;
        },
        else => {},
    }
}
fn messageReceived(self: *Session, message: Value) !void {
    const kind = field(message, "type");
    if (std.mem.eql(u8, kind, "event")) return self.event(field(message, "event"), get(message, "body") orelse .null);
    if (std.mem.eql(u8, kind, "response")) return self.answer(message);
    if (std.mem.eql(u8, kind, "request")) {
        // No shell or reverse process-launch requests are supported.
        self.seq += 1;
        try self.adapter.?.send(.{
            .seq = self.seq,
            .type = "response",
            .request_seq = integer(message, "seq") orelse return,
            .command = field(message, "command"),
            .success = false,
            .message = "Unsupported reverse request",
        });
    }
}

pub fn poll(self: *Session) !bool {
    if (self.adapter == null) return false;
    var changed = false;
    var drained = false;
    for (0..max_output) |_| {
        const live = self.adapter orelse break;
        const message = live.pop() orelse {
            drained = true;
            break;
        };
        defer message.destroy();
        changed = true;
        self.messageReceived(message.data) catch |err| {
            try self.fail(@errorName(err));
            break;
        };
    }
    const now = api.GetTickCount64();
    if (self.adapter) |adapter| {
        const closing = self.stop_ms != 0;
        if ((drained and adapter.stopped()) or (closing and now -| self.stop_ms > 2000)) {
            if (!closing) {
                self.state = .failed;
                try self.reportFailure("LLDB exited unexpectedly. Check lldb-dap and its runtime dependencies.");
            }
            self.finish();
            changed = true;
        } else if (!closing and self.state == .starting and now -| self.launch_ms > 30000) {
            try self.fail("LLDB launch timed out");
            changed = true;
        }
    }
    if (self.adapter == null and self.restart_after_close) try self.start();
    return changed;
}

test "pending requests from a resumed or changed frame cannot populate its successor" {
    const t = std.testing;
    var session = Session.init(t.allocator, t.io, undefined);
    defer session.deinit();
    try session.pending.append(t.allocator, .{ .kind = .variables, .seq = 2, .epoch = session.epoch });
    try session.pending.append(t.allocator, .{ .kind = .setBreakpoints, .seq = 3, .epoch = session.epoch });
    session.clearStop();
    try t.expect(session.take(2) == null);
    try t.expect(session.take(3) != null);
    try t.expect(session.take(3) == null);
}
test "breakpoints normalize Windows paths and own their file names" {
    const t = std.testing;
    var session = Session.init(t.allocator, t.io, undefined);
    defer session.deinit();
    try session.toggle("E:\\a\\src\\app.cpp", 6);
    try session.toggle("E:\\b\\src\\app.cpp", 6);
    try session.toggle("e:/a/src/app.cpp", 6);
    try t.expectEqual(1, session.breakpoints.items.len);
    try t.expectEqual(0, session.breakpoint("E:/b/src/app.cpp", 6).?);
}

test "LLDB failures reach the host once while program stderr stays in the console" {
    const t = std.testing;
    const Reporter = struct {
        count: usize = 0,
        fn send(context: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.debug.assert(std.mem.eql(u8, text, "unreadable address"));
            self.count += 1;
        }
    };
    var reporter: Reporter = .{};
    var session = Session.init(t.allocator, t.io, undefined);
    defer session.deinit();
    session.on_failure = .{ .context = &reporter, .send = Reporter.send };
    session.state = .paused;
    session.frames = &.{.{ .id = 1, .name = "external", .source = .{}, .pc = 0x140001000 }};
    const output = try std.json.parseFromSlice(Value, t.allocator,
        \\{"type":"event","event":"output","body":{"category":"stderr","output":"program output"}}
    , .{});
    defer output.deinit();
    try session.messageReceived(output.value);
    try t.expectEqual(0, reporter.count);
    try session.pending.append(t.allocator, .{ .kind = .disassemble, .seq = 6, .epoch = session.epoch, .retry = true });
    const response = try std.json.parseFromSlice(Value, t.allocator,
        \\{"type":"response","request_seq":6,"success":false,"message":"unreadable address"}
    , .{});
    defer response.deinit();
    try session.messageReceived(response.value);
    try session.messageReceived(response.value);
    try t.expectEqual(1, reporter.count);
    try t.expect(session.instruction_unavailable);
    try t.expectEqual(2, session.console.len);
    try t.expectEqualStrings("program output", session.console.at(0).text);
    try t.expectEqualStrings("unreadable address", session.console.at(1).text);
}

test "a retry with no exact instruction does not select a neighboring address or keep loading" {
    const t = std.testing;
    var session = Session.init(t.allocator, t.io, undefined);
    defer session.deinit();
    session.state = .paused;
    session.frames = &.{.{ .id = 1, .name = "external", .source = .{}, .pc = 0x140001000 }};
    try session.pending.append(t.allocator, .{ .kind = .disassemble, .seq = 5, .epoch = session.epoch, .retry = true });
    const reply = try std.json.parseFromSlice(Value, t.allocator,
        \\{"request_seq":5,"success":true,"body":{"instructions":[{"address":"0x140001004","instruction":"ret"}]}}
    , .{});
    defer reply.deinit();
    try session.answer(reply.value);
    try t.expect(session.disassembly.current == null);
    try t.expect(session.instruction_unavailable);
    session.clearStop();
    try t.expect(!session.instruction_unavailable);
    try t.expectEqual(0, session.disassembly.items.len);
}
