//! Read-only source jobs use the existing workspace tree. Paths and live
//! drafts are copied before the worker starts, never borrowed from a tab.
const std = @import("std");
const Workspace = @import("../editor/workspace.zig");
const Doc = @import("../editor/document.zig");
const Language = @import("../languages/registry.zig").Language;
const Allocator = std.mem.Allocator;

pub const File = struct {
    path: []const u8,
    draft: ?[]const u8 = null,

    /// The caller uses one short-lived arena per source file.
    pub fn read(self: File, a: Allocator, io: std.Io) ![]const u8 {
        if (self.draft) |text| return text;
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, self.path, a, .limited(Doc.max_bytes));
        if (std.mem.findScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.NotUtf8Text;
        return if (std.mem.startsWith(u8, raw, "\xef\xbb\xbf")) raw[3..] else raw;
    }
};

pub const Family = union(enum) {
    classes: Language,
    native,

    pub fn matches(self: Family, path: []const u8) bool {
        const lang = Language.detect(path);
        return switch (self) {
            .native => lang == .c or lang == .cpp,
            .classes => |target| target == lang and @import("../editor/inheritance.zig").supports(target),
        };
    }
};

test "source family filters include all registered variants of each supported language" {
    const t = std.testing;
    const native: Family = .native;
    for (std.meta.tags(Language)) |lang| {
        const family = Family{ .classes = lang };
        const classes = @import("../editor/inheritance.zig").supports(lang);
        for (lang.patterns()) |pattern| {
            try t.expectEqual(classes, family.matches(pattern));
            try t.expectEqual(lang == .c or lang == .cpp, native.matches(pattern));
        }
    }
    const scripts = Family{ .classes = .typescript };
    try t.expect(scripts.matches("src/view.jsx"));
    try t.expect(scripts.matches("module.JS"));
    try t.expect(!scripts.matches("src/view.java"));
}

/// Snapshot disk candidates in tree order. For ad hoc lookups, open buffers
/// take precedence over the disk. Long-lived indexes use a separate overlay.
pub fn collect(a: Allocator, ws: *const Workspace, family: Family, drafts: bool) ![]File {
    var result: std.ArrayList(File) = .empty;
    var live: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer live.deinit(a);
    if (drafts) {
        for (ws.tabs.items) |*tab| {
            if (tab.untitled or !family.matches(tab.path)) continue;
            if (ws.findEntry(tab.path)) |id| try live.put(a, id, {});
            try result.append(a, .{ .path = try a.dupe(u8, tab.path), .draft = try a.dupe(u8, tab.text()) });
        }
    }
    if (ws.remote() == null) {
        for (ws.entries(), 0..) |entry, i| {
            if (entry.folder or !family.matches(entry.path) or live.contains(i)) continue;
            try result.append(a, .{ .path = try a.dupe(u8, entry.path) });
        }
    }
    return result.items;
}
