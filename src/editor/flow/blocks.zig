//! A source CFG for one function / MLIR region. Resolve successors only
//! after all labels are known. Never consult the LSP or lower user code.
const std = @import("std");
const Doc = @import("../document.zig");
const syntax = @import("../syntax.zig");
const regions = @import("regions.zig");
const Span = regions.Span;
const Allocator = std.mem.Allocator;
const starts = std.mem.startsWith;
const eq = std.mem.eql;

pub const max_blocks = 2048;
const max_edges = max_blocks * 4;
pub const Branch = enum { direct, on_true, on_false, fallback, case, normal, unwind, inferred, fallthrough };
pub const Edge = struct { from: usize, to: usize, kind: Branch, input: usize };
pub const Block = struct {
    at: usize,
    row: usize,
    name: ?Span,
    first: ?Span = null,
    last: ?Span = null,
    terminator: ?Span = null,
    incoming: usize = 0,
    edge_start: usize = 0,
    outgoing: usize = 0,
    unresolved: usize = 0,
    explicit: bool = false,

    pub fn title(self: Block, doc: *const Doc) []const u8 {
        return if (self.name) |span| span.text(doc) else "entry";
    }
    pub fn target(self: Block, end: bool) usize {
        if (end) {
            if (self.terminator) |span| return span.start;
            if (self.last) |span| return span.start;
        }
        return self.at;
    }
    fn instruction(self: *Block, span: Span) void {
        if (self.first == null) self.first = span;
        self.last = span;
    }
};

pub const Graph = struct {
    blocks: []const Block = &.{},
    edges: []const Edge = &.{},
    missing: usize = 0,
    truncated: bool = false,

    pub fn active(self: Graph, pos: usize) ?usize {
        if (self.blocks.len == 0) return null;
        var low: usize = 0;
        var high = self.blocks.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (self.blocks[mid].at > pos) high = mid else low = mid + 1;
        }
        return low -| 1;
    }
};

const Pending = struct { from: usize, key: []const u8, kind: Branch };
const Builder = struct {
    a: Allocator,
    doc: *const Doc,
    blocks: std.ArrayList(Block) = .empty,
    labels: std.StringHashMapUnmanaged(usize) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    truncated: bool = false,
    start: usize = 0,

    fn current(self: *Builder) *Block {
        return &self.blocks.items[self.blocks.items.len - 1];
    }
    fn begin(self: *Builder, at: usize, row: usize, name: ?Span, key: []const u8) !void {
        if (self.blocks.items.len >= max_blocks) {
            self.truncated = true;
            return;
        }
        if (key.len != 0) try self.labels.put(self.a, key, self.blocks.items.len);
        self.start = self.pending.items.len;
        try self.blocks.append(self.a, .{ .at = at, .row = row, .name = name });
    }
    fn link(self: *Builder, key: []const u8, kind: Branch) !void {
        if (self.pending.items.len >= max_edges) {
            self.truncated = true;
            return;
        }
        if (kind == .inferred or kind == .fallthrough) {
            for (self.pending.items[self.start..]) |other| if (eq(u8, key, other.key)) return;
        }
        try self.pending.append(self.a, .{ .from = self.blocks.items.len - 1, .key = key, .kind = kind });
    }
    fn finish(self: *Builder) !Graph {
        const edges = try self.a.alloc(Edge, self.pending.items.len);
        var count: usize = 0;
        var missing: usize = 0;
        for (self.pending.items) |ref| {
            const block = &self.blocks.items[ref.from];
            const to = self.labels.get(ref.key) orelse {
                block.unresolved += 1;
                missing += 1;
                continue;
            };
            const target = &self.blocks.items[to];
            edges[count] = .{ .from = ref.from, .to = to, .kind = ref.kind, .input = target.incoming };
            target.incoming += 1;
            if (block.outgoing == 0) block.edge_start = count;
            block.outgoing += 1;
            count += 1;
        }
        return .{ .blocks = self.blocks.items, .edges = edges[0..count], .missing = missing, .truncated = self.truncated };
    }
};

/// Use the editor lexer, including its handling of comments, escaped
/// strings and quoted operands. A function can open and close on one line.
pub fn build(a: Allocator, doc: *const Doc, region: regions.Region) !Graph {
    var builder = Builder{ .a = a, .doc = doc };
    if (region.end <= region.body) return .{};
    var ir = Ir{};
    var mir = Machine{};
    const begin_row = doc.rowAt(region.body);
    const end_row = doc.rowAt(region.end);
    for (begin_row..end_row + 1) |row| {
        const start = @max(region.body, doc.startOf(row));
        const end = @min(region.end, doc.endOf(row));
        if (end <= start) continue;
        var line = syntax.Lexer{ .line = doc.text()[start..end], .lang = doc.index.lang, .base = start };
        if (line.lang == .mir) try mir.read(&builder, &line, row) else try ir.read(&builder, &line, row);
        if (builder.truncated) break;
    }
    return builder.finish();
}

fn rest(lex: *const syntax.Lexer, tok: syntax.Token) Span {
    const s = std.mem.trimEnd(u8, lex.line, " \r\t");
    return .{ .start = lex.base + tok.start, .end = lex.base + s.len };
}

const Term = enum { none, jump, conditional, multi, invoke, other, exit };
fn operation(word: []const u8, mlir: bool) Term {
    const raw = if (mlir) std.mem.trim(u8, word, "\"") else word;
    const op = if (mlir) if (std.mem.findScalarLast(u8, raw, '.')) |i| raw[i + 1 ..] else raw else raw;
    if (eq(u8, op, "br")) return .jump;
    if (mlir and eq(u8, op, "cond_br")) return .conditional;
    if (eq(u8, op, "switch")) return .multi;
    if (eq(u8, op, "invoke")) return .invoke;
    if (eq(u8, op, "indirectbr") or eq(u8, op, "callbr") or eq(u8, op, "catchswitch") or eq(u8, op, "catchret") or eq(u8, op, "cleanupret")) return .other;
    if (eq(u8, op, "ret") or eq(u8, op, "resume") or eq(u8, op, "unreachable") or
        (mlir and (eq(u8, op, "return") or eq(u8, op, "yield")))) return .exit;
    return .none;
}

fn labelEnd(lex: syntax.Lexer, name: []const u8, mlir: bool) ?usize {
    if (mlir and !starts(u8, name, "^")) return null;
    var cursor = lex;
    var tok = cursor.next() orelse return null;
    if (mlir and cursor.line[tok.start] == '(') {
        var depth: usize = 1;
        while (depth > 0) {
            tok = cursor.next() orelse return null;
            switch (cursor.line[tok.start]) {
                '(' => depth += 1,
                ')' => depth -= 1,
                else => {},
            }
        }
        tok = cursor.next() orelse return null;
    }
    return if (cursor.line[tok.start] == ':') tok.end else null;
}

const Ir = struct {
    depth: usize = 0,
    term: Term = .none,
    expect_label: bool = false,
    unwind: bool = false,

    fn read(self: *Ir, b: *Builder, lex: *syntax.Lexer, row: usize) !void {
        const mlir = lex.lang == .mlir;
        var first = true;
        var after_equal = false;
        var instruction: ?Span = null;
        while (lex.next()) |tok| {
            if (tok.kind == .comment) {
                if (instruction) |*span| span.end = lex.base + std.mem.trimEnd(u8, lex.line[0..tok.start], " \t").len;
                break;
            }
            const value = lex.line[tok.start..tok.end];
            if (eq(u8, value, "{")) {
                self.depth += 1;
                continue;
            }
            if (eq(u8, value, "}")) {
                self.depth -|= 1;
                continue;
            }
            if (self.depth > 0) continue;
            if (first) {
                if (labelEnd(lex.*, value, mlir)) |end| {
                    const label = Span.token(lex.base, tok);
                    try b.begin(label.start, row, label, value);
                    if (b.truncated) return;
                    self.* = .{};
                    lex.pos = end;
                    continue;
                }
                // The first unlabeled operation is the implicit entry.
                // A leading explicit label must not create an empty block.
                if (b.blocks.items.len == 0) try b.begin(lex.base + tok.start, row, null, "");
                instruction = rest(lex, tok);
            }
            const block = b.current();
            if (first or after_equal) {
                const term = operation(value, mlir);
                if (term != .none) {
                    self.term = term;
                    self.unwind = false;
                    self.expect_label = false;
                    block.terminator = rest(lex, tok);
                }
            }
            first = false;
            after_equal = eq(u8, value, "=");
            if (mlir) {
                // In custom and generic MLIR assembly a block operand has
                // its own sigil. Never treat SSA values (%) as successors.
                if (value[0] != '^' or value.len == 1) continue;
                if (block.terminator == null) block.terminator = instruction;
                try self.successor(b, value);
            } else {
                // Only a terminator's "label %name" can introduce an arc.
                // In particular, PHI operands and blockaddress are not arcs.
                if (self.term == .none or self.term == .exit) continue;
                if (self.expect_label and value[0] == '%' and value.len > 1) try self.successor(b, value[1..]);
                self.expect_label = eq(u8, value, "label");
                if (eq(u8, value, "unwind")) self.unwind = true;
            }
        }
        if (instruction) |span| {
            const block = b.current();
            block.instruction(span);
            if (block.terminator) |*term| {
                if (term.start >= span.start and term.start < span.end) term.end = span.end;
            }
        }
    }
    fn successor(self: *Ir, b: *Builder, key: []const u8) !void {
        const n = b.pending.items.len - b.start;
        const kind: Branch = switch (self.term) {
            .jump => blk: {
                if (n == 1 and b.doc.index.lang == .llvm_ir) {
                    b.pending.items[b.start].kind = .on_true;
                    break :blk .on_false;
                }
                break :blk .direct;
            },
            .conditional => if (n == 0) .on_true else .on_false,
            .multi => if (n == 0) .fallback else .case,
            .invoke => if (n == 0) .normal else .unwind,
            else => if (self.unwind) .unwind else .direct,
        };
        try b.link(key, kind);
    }
};

/// MIR references may omit or change a block's descriptive suffix. Its
/// numeric ID, scoped to one machine function, is the stable key.
fn machineKey(raw: []const u8) ?[]const u8 {
    const name = if (starts(u8, raw, "%")) raw[1..] else raw;
    if (!starts(u8, name, "bb.")) return null;
    var end: usize = 3;
    while (end < name.len and std.ascii.isDigit(name[end])) end += 1;
    return if (end > 3) name[3..end] else null;
}

fn barrier(op: []const u8) bool {
    if (starts(u8, op, "RET") or starts(u8, op, "JMP") or starts(u8, op, "TAILJMP") or
        starts(u8, op, "TCRETURN") or starts(u8, op, "G_BRINDIRECT") or starts(u8, op, "G_BRJT") or
        std.mem.endsWith(u8, op, "_RET") or std.mem.endsWith(u8, op, "PseudoRET")) return true;
    for ([_][]const u8{ "G_BR", "BR", "B", "Bcc_ALWAYS", "BRIND", "BR_JT", "J", "PseudoBR", "PseudoBRIND", "S_BRANCH", "S_ENDPGM", "TRAP", "UNREACHABLE", "tB", "t2B" }) |v| {
        if (eq(u8, op, v)) return true;
    }
    return false;
}

const Machine = struct {
    falls_through: bool = true,
    continuation: bool = false,

    fn read(self: *Machine, b: *Builder, lex: *syntax.Lexer, row: usize) !void {
        const head = lex.next() orelse return;
        if (head.kind == .comment) return;
        const name = lex.line[head.start..head.end];
        if (starts(u8, name, "bb.")) {
            const key = machineKey(name) orelse return;
            if (b.blocks.items.len != 0 and !b.current().explicit and self.falls_through) try b.link(key, .fallthrough);
            const label = Span.token(lex.base, head);
            try b.begin(label.start, row, label, key);
            self.* = .{};
            return;
        }
        if (b.blocks.items.len == 0) return;
        const block = b.current();
        const successors = eq(u8, name, "successors") or (self.continuation and starts(u8, name, "%bb."));
        self.continuation = false;
        if (successors) {
            if (!block.explicit) b.pending.shrinkRetainingCapacity(b.start);
            block.explicit = true;
        } else if (eq(u8, name, "liveins") or eq(u8, name, "liveouts") or starts(u8, name, "DBG_") or eq(u8, name, "CFI_INSTRUCTION")) return;

        var tok = head;
        var op = name;
        var seek_op = false;
        var referenced = false;
        var span = rest(lex, head);
        while (true) {
            const value = lex.line[tok.start..tok.end];
            if (tok.kind == .comment) {
                span.end = lex.base + std.mem.trimEnd(u8, lex.line[0..tok.start], " \t").len;
                break;
            }
            if (seek_op) op = value;
            seek_op = eq(u8, value, "=") or eq(u8, value, "frame-destroy") or eq(u8, value, "frame-setup");
            if (starts(u8, value, "%bb.") and !eq(u8, op, "PHI") and !eq(u8, op, "G_PHI")) {
                if (machineKey(value)) |key| {
                    referenced = true;
                    if (successors or !block.explicit) try b.link(key, if (successors) .direct else .inferred);
                }
            }
            if (successors) self.continuation = eq(u8, value, ",");
            tok = lex.next() orelse break;
        }
        if (successors) return;
        block.instruction(span);
        const stop = barrier(op);
        if ((referenced or stop) and block.terminator == null) block.terminator = span;
        if (stop) self.falls_through = false;
    }
};
