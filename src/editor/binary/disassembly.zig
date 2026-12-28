//! Offline disassembly of the live byte buffer. The same instruction model
//! is painted for LLDB and file views. Retain one bounded page, independent
//! of file size. Moving inside an instruction preserves its original PC.
const std = @import("std");
const Binary = @import("model.zig");
const Decoder = @import("../../llvm_tools/disassembler.zig");
const Debug = @import("../../debugger/model.zig");
const View = @This();
const Allocator = std.mem.Allocator;
const page_size = 256;

decoder: ?Decoder = null,
arena: ?std.heap.ArenaAllocator = null,
uid: ?u64 = null,
revision: u64 = 0,
from: usize = 0,
end: usize = 0,
cursor: usize = 0,
start_pc: u64 = 0,
section: usize = 0,
anchor: ?usize = null,
result: Debug.Disassembly = .{},
/// Last page boundaries let backward paging avoid guessing x86 lengths.
pages: std.ArrayList(usize) = .empty,
error_state: ?anyerror = null,

pub fn deinit(self: *View, a: Allocator) void {
    if (self.decoder) |*decoder| decoder.deinit();
    if (self.arena) |*arena| arena.deinit();
    self.pages.deinit(a);
    self.* = .{};
}

fn target(info: *const Binary.Info) ?Decoder.Target {
    const id = info.machine orelse return null;
    return switch (info.format) {
        .elf32, .elf64 => switch (id) {
            3 => if (info.endian == .little) .x86 else null,
            62 => if (info.endian == .little) .x64 else null,
            40 => if (info.endian == .big) null else if ((info.entry orelse 0) & 1 != 0) .thumb else .arm,
            183 => if (info.endian == .little) .arm64 else .arm64_be,
            243 => if (info.endian != .little) null else if (info.format == .elf64) .rv64 else .rv32,
            247 => if (info.endian == .little) .bpf_le else .bpf_be,
            else => null,
        },
        .pe32, .pe64, .coff => switch (id) {
            0x014c => .x86,
            0x8664 => .x64,
            0x01c0 => .arm,
            0x01c2, 0x01c4 => .thumb,
            0xaa64 => .arm64,
            0x5032 => .rv32,
            0x5064 => .rv64,
            else => null,
        },
        else => null,
    };
}

fn ensureDecoder(self: *View, scratch: Allocator, io: std.Io, env: *const std.process.Environ.Map, machine: Decoder.Target) !void {
    if (self.decoder) |*decoder| {
        if (decoder.target == machine) return;
        decoder.deinit();
        self.decoder = null;
    }
    const home = try @import("../../lsp/servers.zig").toolsPath(scratch, io, env);
    const dll = try std.fs.path.join(scratch, &.{ home, "llvm-disasm", "bin", "LLVM-C.dll" });
    self.decoder = try Decoder.init(dll, machine);
}

pub fn offset(self: *const View, i: usize) ?usize {
    if (i >= self.result.items.len) return null;
    return self.from + @as(usize, @intCast(self.result.items[i].pc - self.start_pc));
}

/// Half-open byte range in the original file, including instruction operands.
pub const Span = struct {
    first: usize,
    end: usize,
    pc: u64,
};

pub fn instructionSpan(self: *const View) ?Span {
    const i = self.result.current orelse return null;
    return .{
        .first = self.offset(i) orelse return null,
        .end = self.offset(i + 1) orelse self.end,
        .pc = self.result.items[i].pc,
    };
}

fn locate(self: *const View, pos: usize) ?usize {
    if (self.result.items.len == 0 or pos < self.from or pos >= self.end) return null;
    var left: usize = 0;
    var right = self.result.items.len;
    while (left < right) {
        const mid = left + (right - left) / 2;
        if (self.offset(mid).? <= pos) left = mid + 1 else right = mid;
    }
    return left -| 1;
}

pub fn adjacent(self: *const View, b: *const Binary, forward: bool) ?usize {
    if (self.result.items.len == 0 or self.revision != b.revision) return null;
    const code = b.info.codeAt(self.cursor) orelse return null;
    if (forward) return if (code.contains(self.end)) self.end else null;
    return self.previousOffset(code);
}

fn previousOffset(self: *const View, code: Binary.Info.Code) ?usize {
    if (self.from <= code.offset) return null;
    if (self.pages.getLastOrNull()) |prev| return prev;
    return @max(code.offset, self.from -| page_size);
}

fn remember(self: *View, a: Allocator, origin: usize) !void {
    // Bound history on huge sections without losing the most recent boundary.
    if (self.pages.items.len == 8192) {
        @memmove(self.pages.items[0..4096], self.pages.items[4096..]);
        self.pages.shrinkRetainingCapacity(4096);
    }
    try self.pages.append(a, origin);
}

pub fn update(self: *View, a: Allocator, scratch: Allocator, io: std.Io, env: *const std.process.Environ.Map, uid: u64, b: *const Binary) !bool {
    const same = self.uid == uid and self.revision == b.revision;
    if (same and self.cursor == b.cursor and self.anchor == b.anchor) return false;
    const code = b.info.codeAt(b.cursor);
    if (same and code != null and self.section == code.?.offset) {
        if (self.locate(b.cursor)) |i| {
            if (b.anchor == null or b.anchor == self.anchor or self.offset(i) == b.cursor) {
                self.cursor = b.cursor;
                self.anchor = b.anchor;
                const moved = self.result.current != i;
                self.result.current = i;
                return moved;
            }
        }
    }
    const old_from = self.from;
    const old_end = self.end;
    const old_section = self.section;
    const old_anchor = self.anchor;
    const previous = self.uid == uid and self.result.items.len != 0;
    self.result = .{};
    self.uid = uid;
    self.cursor = b.cursor;
    self.revision = b.revision;
    self.anchor = b.anchor;
    self.error_state = null;
    if (code == null) {
        self.pages.clearRetainingCapacity();
        return true;
    }
    const range = code.?;
    self.section = range.offset;
    var start = if (b.anchor) |anchor| (if (range.contains(anchor) and anchor <= b.cursor) anchor else range.offset) else range.offset;
    // An edit to the operand of a long instruction must not turn that byte into
    // an opcode. Reuse the known origin even near the end of a variable-size page.
    const reuse_origin = previous and old_anchor == b.anchor and old_section == range.offset and
        range.contains(old_from) and b.cursor >= old_from and b.cursor < old_end;
    const continuous = same and previous and old_section == range.offset;
    const byte_selection = b.anchor != b.cursor;
    if (reuse_origin) {
        start = old_from;
    } else if (continuous and byte_selection and b.cursor >= old_end and b.cursor - old_end < page_size) {
        // One page can always reach the first page_size bytes after its
        // origin. Start at the last decoded end, even for a click on an operand.
        start = old_end;
    } else if (b.cursor - start >= page_size) {
        // For a distant Ctrl+G the chosen byte is a new origin. The amount of
        // work per navigation is independent of the file size.
        start = b.cursor;
    }
    var limit = range.offset + range.size;
    if (continuous and start == old_end) {
        try self.remember(a, old_from);
    } else if (continuous and byte_selection and b.cursor < old_from and
        self.pages.items.len != 0 and b.cursor >= self.pages.items[0])
    {
        // A reverse hex selection can skip whole pages. Restore both ends
        // of the containing page, keeping earlier origins for further jumps.
        limit = old_from;
        while (self.pages.pop()) |origin| {
            start = origin;
            if (start <= b.cursor) break;
            limit = start;
        }
    } else if (continuous and b.cursor < old_from and self.previousOffset(range) == start) {
        // If we entered via a symbol, an earlier page has no known end other
        // than that symbol. Keep it a hard boundary when paging back and forth.
        if (self.pages.items.len != 0) _ = self.pages.pop();
        limit = old_from;
    } else self.pages.clearRetainingCapacity();
    const machine = target(&b.info) orelse {
        self.error_state = error.UnsupportedArchitecture;
        return true;
    };
    self.ensureDecoder(scratch, io, env, machine) catch |err| {
        self.error_state = err;
        return true;
    };
    try self.fill(a, b.bytes, range, start, limit);
    // Splitting a previous instruction with an edit can move the selection
    // beyond the first 256 rows. Continue from decoded boundaries, never
    // from the middle of the operand.
    while (self.end <= b.cursor and self.end < limit) {
        try self.remember(a, self.from);
        try self.fill(a, b.bytes, range, self.end, limit);
    }
    return true;
}

fn fill(self: *View, allocator: Allocator, raw: []const u8, code: Binary.Info.Code, start: usize, end: usize) !void {
    if (self.arena == null) self.arena = .init(allocator);
    _ = self.arena.?.reset(.retain_capacity);
    const a = self.arena.?.allocator();
    const items = try a.alloc(Debug.Instruction, page_size);
    self.from = start;
    self.start_pc = code.address + (start - code.offset);
    std.debug.assert(start < end and end <= raw.len);
    var count: usize = 0;
    var pos = start;
    while (pos < end and count < page_size) : (count += 1) {
        const pc = code.address + (pos - code.offset);
        var output: [512]u8 = undefined;
        const instruction = self.decoder.?.decode(raw[pos..end], pc, &output);
        const hex = try a.alloc(u8, instruction.size * 3 - 1);
        for (raw[pos..][0..instruction.size], 0..) |byte, index| {
            if (index != 0) hex[index * 3 - 1] = ' ';
            const digits = "0123456789ABCDEF";
            hex[index * 3] = digits[byte >> 4];
            hex[index * 3 + 1] = digits[byte & 15];
        }
        items[count] = .{ .pc = pc, .bytes = hex, .text = try a.dupe(u8, instruction.text), .symbol = "", .source = .{} };
        pos += instruction.size;
    }
    self.end = pos;
    self.result.items = items[0..count];
    self.result.current = self.locate(self.cursor);
}

test "file PC spans survive paging, in-place edits, a truncated final opcode and architecture changes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    cwd.access(t.io, "tools/lsp/llvm-disasm/bin/LLVM-C.dll", .{}) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var env = try t.environ.createMap(scratch);
    try env.put("ZIDE_LSP_DIR", try cwd.realPathFileAlloc(t.io, "tools/lsp", scratch));
    const start = 512;
    var raw: [start + 902]u8 = @splat(0);
    const fixture = @import("test.zig").image(true);
    @memcpy(raw[0..start], fixture[0..start]);
    for (0..300) |i| @memcpy(raw[start + 3 * i ..][0..3], "\x48\x89\xe5");
    raw[start + 900] = 0x0f;
    raw[start + 901] = 0x05; // outside the section, cannot complete the last opcode
    std.mem.writeInt(u32, raw[336..340], 901, .little);
    std.mem.writeInt(u32, raw[344..348], 901, .little);
    std.mem.writeInt(u32, raw[364..368], 0x60000020, .little);
    var bin = try Binary.init(t.allocator, &raw);
    defer bin.deinit();
    var view = View{};
    defer view.deinit(t.allocator);
    bin.selectSection(0);
    try t.expect(try view.update(t.allocator, scratch, t.io, &env, 1, &bin));
    try t.expectEqual(page_size, view.result.items.len);
    try t.expectEqual(start + 3 * page_size, view.end);
    try t.expectEqual(null, view.adjacent(&bin, false));
    const operand = start + 3 * 204 + 2;
    bin.jump(operand);
    try t.expect(try view.update(t.allocator, scratch, t.io, &env, 1, &bin));
    try t.expectEqual(Span{ .first = operand - 2, .end = operand + 1, .pc = 0x140001000 + 3 * 204 }, view.instructionSpan().?);
    try bin.setByte(operand, 0xe1);
    try t.expectEqual(null, view.adjacent(&bin, true));
    try t.expect(try view.update(t.allocator, scratch, t.io, &env, 1, &bin));
    try t.expectEqual(204, view.result.current.?);
    try t.expectEqualStrings("48 89 E1", view.result.items[204].bytes);
    bin.undo(false);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqualStrings("48 89 E5", view.result.items[204].bytes);
    bin.jumpCode(view.adjacent(&bin, true).?);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqual(null, view.adjacent(&bin, true));
    try t.expectEqualStrings(".byte 0x0F", view.result.items[44].text);
    bin.jumpCode(view.adjacent(&bin, false).?);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqual(start, view.from);
    try t.expectEqual(start + 3 * page_size, view.adjacent(&bin, true).?);

    // The hex grid can cross a page in a single click, including straight
    // into an operand. Both sides have a known instruction boundary.
    const boundary = start + 3 * page_size;
    bin.jump(boundary + 1);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqual(boundary, view.instructionSpan().?.first);
    bin.jump(boundary - 1);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqual(boundary - 3, view.instructionSpan().?.first);
    try t.expectEqual(boundary, view.adjacent(&bin, true).?);
    // Selecting a known symbol and then moving left clears the explicit
    // anchor in the model, but the decoded page is still valid.
    bin.jumpCode(boundary - 3);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    bin.jump(boundary - 4);
    _ = try view.update(t.allocator, scratch, t.io, &env, 1, &bin);
    try t.expectEqual(boundary - 6, view.instructionSpan().?.first);

    // Jump to a function with no page history. A backward and forward
    // round trip must return to that exact function, even on x86.
    const symbol = start + 3 * 233;
    bin.jumpCode(symbol);
    _ = try view.update(t.allocator, scratch, t.io, &env, 2, &bin);
    bin.jumpCode(view.adjacent(&bin, false).?);
    _ = try view.update(t.allocator, scratch, t.io, &env, 2, &bin);
    try t.expectEqual(symbol, view.adjacent(&bin, true).?);
    bin.jumpCode(symbol);
    _ = try view.update(t.allocator, scratch, t.io, &env, 2, &bin);
    try t.expectEqual(symbol, view.instructionSpan().?.first);

    bin.jump(0);
    _ = try view.update(t.allocator, scratch, t.io, &env, 2, &bin);
    try t.expectEqual(null, view.instructionSpan());
    // A data excursion invalidates the last instruction page even if the
    // next byte selection returns to the previous range without an anchor.
    bin.jump(symbol);
    _ = try view.update(t.allocator, scratch, t.io, &env, 2, &bin);
    try t.expectEqual(symbol, view.instructionSpan().?.first);
    try t.expectEqualStrings("48 89 E5", view.result.items[0].bytes);
    // A second document can use a completely different instruction set.
    std.mem.writeInt(u16, raw[68..70], 0xaa64, .little);
    @memcpy(raw[start..][0..4], "\xc0\x03\x5f\xd6");
    var arm = try Binary.init(t.allocator, &raw);
    defer arm.deinit();
    arm.selectSection(0);
    _ = try view.update(t.allocator, scratch, t.io, &env, 3, &arm);
    try t.expectEqualStrings("ret", view.result.items[0].text);
    try t.expectEqual(start + 4, view.instructionSpan().?.end);
}
