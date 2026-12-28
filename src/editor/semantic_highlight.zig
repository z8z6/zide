//! Immutable byte spans from the language worker. The editor holds only the
//! most recent result. Edits invalidate whole touched lines in constant time.
const std = @import("std");
const Role = @import("colors.zig").Role;
const Highlight = @This();

pub const Span = struct {
    start: u32,
    end: u32,
    role: Role,
};

spans: []const Span = &.{},
storage: ?std.heap.ArenaAllocator = null,
revision: ?u64 = null,
source_len: usize = 0,
prefix: usize = 0,
suffix: usize = 0,

pub fn clear(self: *Highlight) void {
    if (self.storage) |memory| memory.deinit();
    self.* = .{};
}

/// Transfer the result arena instead of copying thousands of tokens on the UI
/// thread. Only the decoded spans live here, never the JSON or delta baseline.
pub fn adopt(self: *Highlight, arena: *std.heap.ArenaAllocator, spans: []const Span, revision: u64, len: usize) void {
    self.clear();
    self.* = .{ .spans = spans, .storage = arena.*, .revision = revision, .source_len = len, .prefix = len, .suffix = len };
    arena.* = .init(arena.child_allocator);
}

/// The common prefix and suffix only shrink until the next server reply.
/// Unchanged lines keep their colors even while the user is typing quickly.
pub fn edited(self: *Highlight, prefix: usize, suffix: usize) void {
    self.prefix = @min(self.prefix, prefix);
    self.suffix = @min(self.suffix, suffix);
}

pub const Line = struct {
    remaining: []const Span = &.{},
    base: usize = 0,

    /// Split only at semantic boundaries. The lexer continues to supply text
    /// in gaps, including pieces of a longer token and wrapped fragments.
    pub fn overlay(self: *Line, start: usize, end: *usize, local: Role) Role {
        if (self.remaining.len == 0 or local == .literal or local == .comment) return local;
        const pos = self.base + start;
        while (self.remaining.len != 0 and self.remaining[0].end <= pos) self.remaining = self.remaining[1..];
        if (self.remaining.len == 0) return local;
        const span = self.remaining[0];
        if (span.start >= self.base + end.*) return local;
        // Keep language-specific choices such as Zig's 'try' and C++'s
        // preprocessor when a server only reiterates their lexical category.
        if (local.base() != local and (span.role == local.base() or local == .preprocessor or local == .python_self)) return local;
        if (span.start > pos) {
            end.* = span.start - self.base;
            return local;
        }
        end.* = @min(end.*, span.end - self.base);
        return span.role;
    }
};

pub fn line(self: *const Highlight, revision: u64, len: usize, start: usize) Line {
    if (self.spans.len == 0) return .{};
    const base = if (self.revision == revision or start < self.prefix)
        start
    else if (len - start <= self.suffix)
        self.source_len - (len - start)
    else
        return .{};
    var lo: usize = 0;
    var hi = self.spans.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (self.spans[mid].end <= base) lo = mid + 1 else hi = mid;
    }
    return .{ .base = base, .remaining = self.spans[lo..] };
}
