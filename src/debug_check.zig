//! Integration exercise against the real local lldb-dap, using only a small
//! deterministic executable built for this step. No process attachment.
const std = @import("std");
const api = @import("win").api;
const Session = @import("debugger/session.zig");
const model = Session.model;
const print = std.debug.print;

const Wait = enum { stopped, variables, registers, running, finished };
fn ready(s: *Session, condition: Wait) bool {
    return switch (condition) {
        .finished => s.adapter == null,
        .running => s.state == .running,
        .stopped => s.state == .paused and s.frame() != null and s.disassembly.current != null,
        .variables => s.state == .paused and s.disassembly.current != null and s.scopes.len != 0 and s.pending.items.len == 0,
        .registers => blk: {
            for (s.scopes) |scope| if (scope.registers and scope.children != null and scope.children.?.len != 0 and s.pending.items.len == 0) break :blk true;
            break :blk false;
        },
    };
}

fn wait(s: *Session, condition: Wait) !void {
    const start = api.GetTickCount64();
    while (!ready(s, condition)) {
        _ = try s.poll();
        if (s.state == .failed or (s.adapter == null and condition != .finished)) return error.UnexpectedExit;
        if (api.GetTickCount64() - start > 22000) {
            print("timeout waiting for {s}\n", .{@tagName(condition)});
            return error.DebugTimeout;
        }
        try std.Io.sleep(s.io, .fromMilliseconds(6), .awake);
    }
}
fn inspect(s: *Session) void {
    print("LLDB {s} stops {d} threads {d} frames {d} scopes {d} instructions {d} pending {d} {s}\n", .{
        @tagName(s.state), s.stop_count, s.threads.len, s.frames.len, s.scopes.len, s.disassembly.items.len, s.pending.items.len, s.reason,
    });
    for (s.frames[0..@min(s.frames.len, 6)], 0..) |frame, i| {
        print("frame {d} {s} @ 0x{x} {s}:{d}\n", .{ i, frame.name, frame.pc orelse 0, frame.source.file, frame.source.line });
    }
    if (s.disassembly.current) |row| {
        const inst = s.disassembly.items[row];
        print("PC 0x{x} {s}   {s}\n", .{ inst.pc, inst.bytes, inst.text });
    }
    for (s.scopes) |scope| {
        print("{s} ref={d}\n", .{ scope.name, scope.ref });
        if (scope.children) |children| for (children[0..@min(children.len, 10)]) |v| {
            print("  {s} {s} = {s}\n", .{ v.name, v.type_name, v.value });
        };
    }
    for (s.breakpoints.items) |bp| print("breakpoint {d} -> {d} verified {}\n", .{ bp.source.line, bp.resolved(), bp.verified });
    for (0..s.console.len) |i| print("{s}\n", .{s.console.at(i).text});
}

pub fn main(proc: std.process.Init) !void {
    const a = proc.arena.allocator();
    const args = try proc.minimal.args.toSlice(a);
    const file = try std.Io.Dir.cwd().realPathFileAlloc(proc.io, args[1], a);
    const program = proc.environ_map.get("ZIDE_DEBUG_PROGRAM") orelse return error.MissingProgram;
    const source = try std.Io.Dir.cwd().readFileAlloc(proc.io, file, a, .limited(1024 * 64));
    const mark = std.mem.find(u8, source, "const left =") orelse return error.InvalidFixture;
    const line = std.mem.countScalar(u8, source[0..mark], '\n') + 1;
    var s = Session.init(proc.gpa, proc.io, proc.environ_map);
    defer s.deinit();
    errdefer inspect(&s);
    try s.configure(program, std.fs.path.dirname(file).?, &.{});
    try s.toggle(file, line);
    try s.start();
    try wait(&s, .variables);
    inspect(&s);
    const start = s.frame().?;
    if (s.threads.len == 0 or s.frames.len < 2 or !model.samePath(file, start.source.file) or
        start.source.line != line or !s.breakpoints.items[0].verified) return error.MissingSourceStop;
    const inst = s.disassembly.items[s.disassembly.current.?];
    if (start.pc != inst.pc or inst.text.len == 0 or inst.bytes.len == 0) return error.NoCurrentInstruction;
    var locals: usize = 0;
    for (s.scopes) |scope| {
        if (!scope.registers) if (scope.children) |children| {
            locals += children.len;
        };
    }
    if (locals == 0) return error.MissingLocals;
    try s.loadRegisters();
    try wait(&s, .registers);
    try s.selectFrame(1);
    try wait(&s, .stopped);
    if (s.selected != 1 or s.frame().?.id == start.id or s.frame().?.pc != s.disassembly.items[s.disassembly.current.?].pc) return error.FrameMismatch;
    try s.selectFrame(0);
    try wait(&s, .variables);
    try s.step(.over_instruction);
    try wait(&s, .stopped);
    if (s.frame().?.pc == start.pc) return error.InstructionDidNotAdvance;
    try s.step(.over);
    try wait(&s, .stopped);
    if (s.frame().?.source.line == line) return error.SourceDidNotAdvance;
    try s.step(.out);
    try wait(&s, .stopped);
    try s.step(.run);
    try wait(&s, .finished);
    if (s.exit_code != 0) return error.BadExitStatus;
    print("source, machine code, execution point, registers, locals, caller, instruction and source stepping and exit OK\n", .{});

    try s.start();
    try wait(&s, .stopped);
    try s.stop(true);
    try wait(&s, .stopped);
    try s.toggle(file, line);
    try s.step(.run);
    try wait(&s, .running);
    try std.Io.sleep(proc.io, .fromMilliseconds(100), .awake);
    try s.pause();
    try wait(&s, .stopped);
    try s.stop(false);
    try wait(&s, .finished);
    if (s.breakpoints.items.len != 0) return error.BreakpointNotRemoved;
    print("LLDB restart, breakpoint removal, pause without application symbols and explicit stop OK\n", .{});
}
