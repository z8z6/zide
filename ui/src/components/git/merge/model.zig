//! Merge the worktree Git produced, preserving its automatic merges and any
//! edits outside the conflict markers. Stage 2 and 3 remain read-only.
//! Slices and line maps belong to the caller's snapshot arena.
const std = @import("std");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
pub const limit = 4 * 1024 * 1024;
const max_lines = 160_000;
pub const bom = "\xef\xbb\xbf";
pub const Operation = enum { merge, pick, rebase, revert, other };
pub const Decision = enum { common, pending, left, right, both, manual };
pub const Side = enum { left, result, right };
pub const Inputs = struct {
    path: []const u8,
    operation: Operation = .other,
    working: []const u8,
    ours: []const u8,
    theirs: []const u8,
    base: ?[]const u8 = null,
    /// Optional diff3 produced from the index blobs. Used only to recover
    /// the common ancestor for a matching hunk, never to replace local edits.
    diff3: ?[]const u8 = null,
};

pub fn validate(raw: []const u8) !void {
    if (raw.len > limit or std.mem.countScalar(u8, raw, '\n') > max_lines) return error.MergeTooLarge;
    if (std.mem.findScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.MergeBinary;
}

pub fn normalize(a: Allocator, raw: []const u8) ![]const u8 {
    try validate(raw);
    const text = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    if (std.mem.find(u8, text, "\r\n") == null) return text;
    return std.mem.replaceOwned(u8, a, text, "\r\n", "\n");
}

pub const Lines = struct {
    text: []const u8 = "",
    starts: []const u32 = &.{},
    // Immutable with this revision. The render path never needs to rescan
    // an entire resolved file to decide whether Apply is available.
    markers: bool = false,

    pub fn init(a: Allocator, text: []const u8) !Lines {
        const starts = try a.alloc(u32, count(text));
        var i: usize = 0;
        var n: usize = 0;
        while (i < text.len) : (n += 1) {
            starts[n] = @intCast(i);
            i = nextLine(text, i);
        }
        return .{ .text = text, .starts = starts, .markers = hasMarkers(text) };
    }
    pub fn count(text: []const u8) usize {
        return std.mem.countScalar(u8, text, '\n') + @as(usize, @intFromBool(text.len > 0 and text[text.len - 1] != '\n'));
    }
    pub fn start(self: Lines, row: usize) usize {
        return if (row < self.starts.len) self.starts[row] else self.text.len;
    }
    pub fn line(self: Lines, row: usize) []const u8 {
        return std.mem.trimEnd(u8, self.text[self.start(row)..self.start(row + 1)], "\n");
    }
    pub fn rowAt(self: Lines, pos: usize) usize {
        var low: usize = 0;
        var high = self.starts.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.starts[mid] > pos) high = mid else low = mid + 1;
        }
        return low -| 1;
    }
};

pub const Block = struct {
    left: Lines,
    right: Lines,
    result: Lines,
    base: ?[]const u8 = null,
    decision: Decision,
    /// 1-based conflict number. Common spans do not consume a number.
    number: usize = 0,
    first: [3]usize = @splat(0),
    y: usize = 0,

    pub fn height(self: *const Block) usize {
        return @max(@as(usize, 1), self.left.starts.len, self.right.starts.len, self.result.starts.len);
    }
    pub fn end(self: *const Block) usize {
        return self.y + self.height();
    }
    pub fn side(self: *const Block, which: Side) Lines {
        return switch (which) {
            .left => self.left,
            .result => self.result,
            .right => self.right,
        };
    }
};
pub const Document = struct {
    source: Inputs,
    blocks: []Block,
    conflicts: usize,
    whole_file: bool,
    crlf: bool,
    has_bom: bool,
    rows: usize = 0,
    pending: usize = 0,
    bytes: usize = 0,

    pub fn init(a: Allocator, source: Inputs) !Document {
        const working = try normalize(a, source.working);
        const left = try normalize(a, source.ours);
        const right = try normalize(a, source.theirs);
        const base = if (source.base) |raw| try normalize(a, raw) else null;
        const diff3 = if (source.diff3) |raw| try normalize(a, raw) else "";
        var builder = Builder{ .a = a };
        const aligned = builder.parse(working, left, right, diff3) catch |err| switch (err) {
            error.Unaligned, error.MalformedMarkers => false,
            else => return err,
        };
        if (!aligned) {
            // A driver may leave no markers, or a human may have edited a
            // side. Keep every byte of that result for explicit review.
            builder.list.clearRetainingCapacity();
            builder.conflicts = 0;
            try builder.add(left, right, working, base, .pending);
        }
        var doc = Document{
            .source = source,
            .blocks = builder.list.items,
            .conflicts = builder.conflicts,
            .whole_file = !aligned,
            .crlf = std.mem.find(u8, source.working, "\r\n") != null,
            .has_bom = std.mem.startsWith(u8, source.working, bom),
        };
        doc.layout();
        return doc;
    }

    pub fn layout(self: *Document) void {
        var rows: usize = 0;
        var counters: [3]usize = @splat(1);
        self.pending = 0;
        self.bytes = 0;
        for (self.blocks) |*part| {
            part.y = rows;
            part.first = counters;
            counters[0] += part.left.starts.len;
            counters[1] += part.result.starts.len;
            counters[2] += part.right.starts.len;
            rows += part.height();
            self.bytes += part.result.text.len;
            if (part.decision == .pending) self.pending += 1;
        }
        self.rows = rows;
    }

    pub fn blockAt(self: *const Document, row: usize) usize {
        var lo: usize = 0;
        var hi = self.blocks.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.blocks[mid].end() <= row) lo = mid + 1 else hi = mid;
        }
        return @min(lo, self.blocks.len - 1);
    }

    pub fn encode(self: *const Document, a: Allocator) ![]const u8 {
        if (self.pending != 0) return error.UnresolvedConflict;
        if (self.bytes > limit) return error.MergeTooLarge;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        try out.ensureTotalCapacity(a, self.bytes);
        if (self.has_bom) try out.appendSlice(a, bom);
        var need_newline = false;
        const eol: []const u8 = if (self.crlf) "\r\n" else "\n";
        for (self.blocks) |part| {
            const content = part.result.text;
            if (content.len == 0) continue;
            if (need_newline) try out.appendSlice(a, eol);
            if (self.crlf) {
                var lines = std.mem.splitScalar(u8, content, '\n');
                try out.appendSlice(a, lines.first());
                while (lines.next()) |line| {
                    try out.appendSlice(a, eol);
                    try out.appendSlice(a, line);
                }
            } else try out.appendSlice(a, content);
            need_newline = content[content.len - 1] != '\n';
        }
        try validate(out.items);
        if (hasMarkers(out.items)) return error.UnresolvedConflict;
        return out.toOwnedSlice(a);
    }
};

fn nextLine(text: []const u8, pos: usize) usize {
    return if (std.mem.findScalarPos(u8, text, pos, '\n')) |end| end + 1 else text.len;
}
const Marker = struct { kind: u8, width: usize };
fn marker(raw: []const u8) ?Marker {
    const line = std.mem.trimEnd(u8, raw, "\r\n");
    if (line.len < 7) return null;
    switch (line[0]) {
        '<', '>', '=', '|' => {},
        else => return null,
    }
    var i: usize = 1;
    while (i < line.len and line[i] == line[0]) i += 1;
    if (i < 7 or (i < line.len and line[i] != ' ' and line[i] != '\t')) return null;
    return .{ .kind = line[0], .width = i };
}
pub fn hasMarkers(raw: []const u8) bool {
    const text = if (std.mem.startsWith(u8, raw, bom)) raw[bom.len..] else raw;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (marker(line)) |m| {
        // An underline of '=' alone is valid text, e.g. Markdown headings.
        if (m.kind == '<' or m.kind == '>') return true;
    };
    return false;
}

const Chunk = struct {
    before: []const u8,
    left: []const u8,
    right: []const u8,
    base: ?[]const u8,
    next: usize,

    fn read(text: []const u8, pos: usize) !?Chunk {
        var open = pos;
        while (open < text.len) : (open = nextLine(text, open)) {
            const after = nextLine(text, open);
            const m = marker(text[open..after]) orelse continue;
            if (m.kind == '>') return error.MalformedMarkers;
            if (m.kind != '<') continue;
            var base: ?usize = null;
            var separator: ?usize = null;
            var row = after;
            while (row < text.len) : (row = nextLine(text, row)) {
                const end = nextLine(text, row);
                const flag = marker(text[row..end]) orelse continue;
                if (flag.width != m.width) continue;
                switch (flag.kind) {
                    '|' => if (base == null and separator == null) {
                        base = row;
                    } else return error.MalformedMarkers,
                    '=' => if (separator == null) {
                        separator = row;
                    } else return error.MalformedMarkers,
                    '>' => {
                        const sep = separator orelse return error.MalformedMarkers;
                        return .{
                            .before = text[pos..open],
                            .left = text[after .. base orelse sep],
                            .base = if (base) |i| text[nextLine(text, i)..sep] else null,
                            .right = text[nextLine(text, sep)..row],
                            .next = end,
                        };
                    },
                    else => return error.MalformedMarkers,
                }
            }
            return error.MalformedMarkers;
        }
        return null;
    }
};

const Match = struct { before: []const u8, part: []const u8 };
/// The marker text is the anchor. Git may have independently merged other
/// edits between conflicts, so the three stretches of context can differ.
fn locate(rest: *[]const u8, before: []const u8, content: []const u8) !Match {
    const text = rest.*;
    var guess: usize = 0;
    var context = Lines.count(before);
    while (context > 0 and guess < text.len) : (context -= 1) guess = nextLine(text, guess);
    var start = guess;
    var len = content.len;
    if (len > 0 and !std.mem.startsWith(u8, text[guess..], content)) {
        var found: ?usize = null;
        var pos: usize = 0;
        while (std.mem.findPos(u8, text, pos, content)) |hit| {
            if (hit == 0 or text[hit - 1] == '\n') {
                if (hit >= guess) {
                    if (found == null or hit - guess < guess - found.?) found = hit;
                    break;
                }
                found = hit;
            }
            pos = hit + 1;
        }
        // Git adds a newline before a marker even for a final unterminated
        // line. Use the real end from the blob when the line is accepted.
        if (found == null and content[len - 1] == '\n' and std.mem.endsWith(u8, text, content[0 .. len - 1])) {
            len -= 1;
            found = text.len - len;
        }
        start = found orelse return error.Unaligned;
    }
    rest.* = text[start + len ..];
    return .{ .before = text[0..start], .part = text[start..][0..len] };
}

const Builder = struct {
    a: Allocator,
    list: std.ArrayList(Block) = .empty,
    conflicts: usize = 0,

    fn add(self: *Builder, left: []const u8, right: []const u8, value: []const u8, base: ?[]const u8, decision: Decision) !void {
        if (decision == .common and left.len == 0 and right.len == 0 and value.len == 0) return;
        if (decision != .common) self.conflicts += 1;
        if (self.conflicts > 4096) return error.MergeTooLarge;
        try self.list.append(self.a, .{
            .left = try .init(self.a, left),
            .right = try .init(self.a, right),
            .result = try .init(self.a, value),
            .base = base,
            .decision = decision,
            .number = if (decision == .common) 0 else self.conflicts,
        });
    }

    fn parse(self: *Builder, text: []const u8, left: []const u8, right: []const u8, diff3: []const u8) !bool {
        var l = left;
        var r = right;
        var pos: usize = 0;
        var base_pos: usize = 0;
        while (try Chunk.read(text, pos)) |chunk| {
            const lm = try locate(&l, chunk.before, chunk.left);
            const rm = try locate(&r, chunk.before, chunk.right);
            var base = chunk.base;
            if (Chunk.read(diff3, base_pos) catch null) |extra| {
                if (base == null and eql(u8, extra.left, chunk.left) and eql(u8, extra.right, chunk.right)) base = extra.base;
                base_pos = extra.next;
            }
            try self.add(lm.before, rm.before, chunk.before, null, .common);
            try self.add(lm.part, rm.part, base orelse lm.part, base, .pending);
            pos = chunk.next;
        }
        if (self.conflicts == 0) return false;
        try self.add(l, r, text[pos..], null, .common);
        return true;
    }
};

test "aligned merge preserves surrounding worktree edits, BOM, CRLF, diff3 and empty sides" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var doc = try Document.init(a, .{
        .path = "姿态.txt",
        .ours = "local\nleft\nshared\nold\n",
        .theirs = "other\nright\nshared\n",
        .working = bom ++ "edited\r\nline\r\n<<<<<<< HEAD\r\nleft\r\n||||||| base\r\ninitial\r\n=======\r\nright\r\n>>>>>>> feature\r\nshared\r\n<<<<<<< HEAD\r\nold\r\n=======\r\n>>>>>>> feature\r\n",
    });
    try t.expectEqual(2, doc.pending);
    try t.expectEqualStrings("initial\n", doc.blocks[1].result.text);
    try t.expectEqualStrings("local\n", doc.blocks[0].left.text);
    try t.expectEqualStrings("edited\nline\n", doc.blocks[0].result.text);
    try t.expectEqual(1, doc.blockAt(2));
    try t.expectError(error.UnresolvedConflict, doc.encode(a));
    for (doc.blocks) |*part| {
        if (part.decision != .pending) continue;
        part.result = part.right;
        part.decision = .right;
    }
    doc.layout();
    try t.expectEqualStrings(bom ++ "edited\r\nline\r\nright\r\nshared\r\n", try doc.encode(a));
}

test "unmarked worktree is never discarded, residual markers and unsupported files are rejected" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    var src = Inputs{ .path = "a", .working = "external edit", .ours = "left", .theirs = "right" };
    var doc = try Document.init(a, src);
    try t.expect(doc.whole_file);
    try t.expectEqualStrings("external edit", doc.blocks[0].result.text);
    src.working = "<<<<<<< HEAD\nunclosed\n";
    doc = try Document.init(a, src);
    doc.blocks[0].decision = .manual;
    doc.layout();
    try t.expectError(error.UnresolvedConflict, doc.encode(a));
    src.working = "\x00\xab";
    try t.expectError(error.MergeBinary, Document.init(a, src));
    try t.expect(!hasMarkers("Heading\n=======\n"));
}
