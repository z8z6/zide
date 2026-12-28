const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("../lsp/protocol.zig");
pub const get = wire.get;

pub fn field(v: Value, key: []const u8) []const u8 {
    return wire.string(v, key) orelse "";
}
pub fn integer(v: Value, key: []const u8) ?i64 {
    const f = get(v, key) orelse return null;
    return if (f == .integer) f.integer else null;
}
pub fn flag(v: Value, key: []const u8) bool {
    const f = get(v, key) orelse return false;
    return f == .bool and f.bool;
}
pub fn array(v: Value, key: []const u8) []const Value {
    const f = get(v, key) orelse return &.{};
    return if (f == .array) f.array.items else &.{};
}
pub fn address(input: []const u8) ?u64 {
    const bytes = std.mem.trim(u8, input, " \t");
    if (bytes.len == 0) return null;
    const result = if (std.ascii.startsWithIgnoreCase(bytes, "0x"))
        std.fmt.parseInt(u64, bytes[2..], 16) catch return null
    else
        std.fmt.parseInt(u64, bytes, 10) catch return null;
    return if (result == std.math.maxInt(u64)) null else result;
}
pub fn samePath(a: []const u8, b: []const u8) bool {
    // Two frames without source locations are not in the same file.
    return a.len != 0 and @import("../workspace/path.zig").equal(a, b);
}

pub const State = enum {
    idle,
    starting,
    running,
    pausing,
    paused,
    stopping,
    exited,
    failed,
    pub fn label(self: State) []const u8 {
        return switch (self) {
            .idle => "未启动",
            .starting => "正在启动",
            .running => "运行中",
            .pausing => "正在暂停",
            .paused => "已暂停",
            .stopping => "正在停止",
            .exited => "已结束",
            .failed => "启动失败",
        };
    }
};
pub const Source = struct {
    file: []const u8 = "",
    line: usize = 0,

    pub fn from(a: Allocator, entry: Value, key: []const u8) !Source {
        const src = get(entry, key) orelse return .{};
        const name = field(src, "path");
        if (name.len == 0 or !std.fs.path.isAbsolute(name)) return .{};
        return .{ .file = try a.dupe(u8, name), .line = wire.number(entry, "line") orelse 0 };
    }
    pub fn valid(self: Source) bool {
        return self.line > 0 and self.file.len > 0;
    }
};
pub const Breakpoint = struct {
    source: Source,
    actual: usize = 0,
    id: ?i64 = null,
    verified: bool = false,
    sequence: u32 = 0,

    pub fn resolved(self: Breakpoint) usize {
        return if (self.actual == 0) self.source.line else self.actual;
    }
    pub fn update(self: *Breakpoint, bp: Value) void {
        self.id = integer(bp, "id") orelse self.id;
        self.actual = wire.number(bp, "line") orelse self.source.line;
        self.verified = flag(bp, "verified");
    }
};
pub const Thread = struct { id: i64, name: []const u8 };
pub const Frame = struct { id: i64, name: []const u8, source: Source, pc: ?u64 };
pub const Variable = struct {
    name: []const u8,
    value: []const u8 = "",
    type_name: []const u8 = "",
    ref: i64 = 0,
    open: bool = false,
    loading: bool = false,
    children: ?[]Variable = null,
    registers: bool = false,

    pub fn from(a: Allocator, item: Value) !Variable {
        const name = field(item, "name");
        return .{
            .name = try a.dupe(u8, name),
            .value = try a.dupe(u8, field(item, "value")),
            .type_name = try a.dupe(u8, field(item, "type")),
            .ref = integer(item, "variablesReference") orelse 0,
            .registers = std.ascii.eqlIgnoreCase(name, "Registers") or std.mem.eql(u8, field(item, "presentationHint"), "registers"),
        };
    }
    pub fn find(list: []Variable, ref: i64) ?*Variable {
        if (ref <= 0) return null;
        for (list) |*node| {
            if (node.ref == ref) return node;
            if (node.children) |children| if (find(children, ref)) |match| return match;
        }
        return null;
    }
};
pub const Instruction = struct {
    pc: u64,
    bytes: []const u8,
    text: []const u8,
    symbol: []const u8,
    source: Source,
};
pub const Disassembly = struct {
    items: []const Instruction = &.{},
    current: ?usize = null,

    pub fn parse(a: Allocator, body: Value, pc: u64) !Disassembly {
        var list: std.ArrayList(Instruction) = .empty;
        var current: ?usize = null;
        var location: Source = .{};
        for (array(body, "instructions")) |row| {
            if (std.mem.eql(u8, field(row, "presentationHint"), "invalid")) continue;
            const addr = address(field(row, "address")) orelse continue;
            if (addr == pc) current = list.items.len;
            const source = try Source.from(a, row, "location");
            if (source.valid()) location = source;
            try list.append(a, .{
                .pc = addr,
                .bytes = try a.dupe(u8, field(row, "instructionBytes")),
                .text = try a.dupe(u8, std.mem.trim(u8, field(row, "instruction"), " \t")),
                .symbol = try a.dupe(u8, field(row, "symbol")),
                .source = location,
            });
        }
        return .{ .items = list.items, .current = current };
    }
};

/// Bounded per-session console. Preserve partial lines split across output
/// events, cap line size without splitting a UTF-8 code point.
pub const Console = struct {
    pub const Line = struct { text: []const u8, err: bool };
    const capacity = 512;
    items: [capacity]Line = undefined,
    head: usize = 0,
    len: usize = 0,
    partial: bool = false,
    revision: u64 = 0,

    pub fn at(self: *const Console, index: usize) Line {
        return self.items[(self.head + index) % capacity];
    }
    pub fn clear(self: *Console, a: Allocator) void {
        for (0..self.len) |i| a.free(self.at(i).text);
        self.len = 0;
        self.partial = false;
        self.revision +%= 1;
    }
    pub fn append(self: *Console, a: Allocator, message: []const u8, err: bool) !void {
        var rest = message;
        while (rest.len != 0) {
            const n = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const partial = n == rest.len;
            var line = std.mem.trimEnd(u8, rest[0..n], "\r");
            rest = rest[@min(n + 1, rest.len)..];
            if (line.len > 2048) {
                var end: usize = 2048;
                while ((line[end] & 0xc0) == 0x80) end -= 1;
                line = line[0..end];
            }
            if (self.partial and self.len > 0 and self.at(self.len - 1).err == err) {
                const last = &self.items[(self.head + self.len - 1) % capacity];
                if (last.text.len < 2048 and line.len != 0) {
                    const joined = try std.mem.concat(a, u8, &.{ last.text, line });
                    a.free(last.text);
                    last.text = joined;
                }
            } else {
                const copy = try a.dupe(u8, line);
                if (self.len == capacity) {
                    a.free(self.items[self.head].text);
                    self.head = (self.head + 1) % capacity;
                    self.len -= 1;
                }
                self.items[(self.head + self.len) % capacity] = .{ .text = copy, .err = err };
                self.len += 1;
            }
            self.partial = partial;
        }
        self.revision +%= 1;
    }
};

test "PC highlighting uses full 64-bit addresses, not row numbers or text formatting" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try std.json.parseFromSliceLeaky(Value, a,
        \\{"instructions":[{"address":"0xffffffffffffffff","presentationHint":"invalid"},{"address":"0x00007FF7A5B04000","instruction":"mov eax, 1","instructionBytes":"b8 01 00 00 00"},{"address":"0x7ff7a5b04005","instruction":"ret"}]}
    , .{});
    const view = try Disassembly.parse(a, body, 0x7FF7A5B04005);
    try t.expectEqual(2, view.items.len);
    try t.expectEqual(1, view.current.?);
    try t.expectEqualStrings("ret", view.items[view.current.?].text);
    try t.expect(samePath("E:\\Tree\\main.zig", "e:/tree/main.zig"));
}

test "console combines output fragments, handles CRLF and drops oldest entries" {
    var log = Console{};
    const t = std.testing;
    defer log.clear(t.allocator);
    try log.append(t.allocator, "start ", false);
    try log.append(t.allocator, "done\r\nend\n", false);
    try t.expectEqualStrings("start done", log.at(0).text);
    try t.expectEqualStrings("end", log.at(1).text);
    for (0..530) |_| try log.append(t.allocator, "example\n", false);
    try t.expectEqual(512, log.len);
}
