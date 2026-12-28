//! Shared UTF-8 interface messages. Install the application's static catalog
//! once, then change the language on the UI thread and redraw the application.
//! Resolve captions before measuring or filtering. Never translate user content.
const std = @import("std");

pub const Language = enum(u8) { zh, en };

/// Formats stay known at compile time so Zig checks both sets of arguments.
pub const Message = struct {
    zh: []const u8,
    en: []const u8,

    pub fn text(self: Message, lang: Language) []const u8 {
        return switch (lang) {
            .zh => self.zh,
            .en => self.en,
        };
    }

    pub fn format(comptime self: Message, lang: Language, a: std.mem.Allocator, args: anytype) ![]const u8 {
        return switch (lang) {
            .zh => std.fmt.allocPrint(a, self.zh, args),
            .en => std.fmt.allocPrint(a, self.en, args),
        };
    }
};

pub const Catalog = struct {
    const Map = std.StaticStringMap([]const u8);
    entries: Map,

    /// Pairs of source text and English translation. The source is also
    /// the fallback, so a host can supply only the messages it needs.
    pub fn init(comptime pairs: anytype) Catalog {
        return comptime blk: {
            @setEvalBranchQuota(8_000_000);
            const entries = Map.initComptime(pairs);
            for (pairs) |pair| {
                if (pair[0].len == 0 or pair[1].len == 0 or
                    !std.unicode.utf8ValidateSlice(pair[0]) or !std.unicode.utf8ValidateSlice(pair[1]))
                    @compileError("UI translations must be nonempty UTF-8");
                if (!std.mem.eql(u8, entries.get(pair[0]).?, pair[1]))
                    @compileError("Conflicting translations for " ++ pair[0]);
            }
            break :blk .{ .entries = entries };
        };
    }

    /// Chinese and English counts need separate singular and plural copy.
    /// The one form is a literal. The other form takes the count.
    pub fn count(comptime self: Catalog, a: std.mem.Allocator, n: usize, comptime one: []const u8, comptime other: []const u8) ![]const u8 {
        if (n == 1) return self.message(one).text(language());
        return format(a, self.message(other), .{n});
    }

    /// Adapters that also receive diagnostics or test messages may accept
    /// literal format strings with no catalog entry.
    pub fn messageOrSource(comptime self: Catalog, comptime source: []const u8) Message {
        return comptime .{ .zh = source, .en = self.entries.get(source) orelse source };
    }

    /// This version is for format strings and known compile-time keys.
    /// A miss here is a typo, unlike a dynamic caption with no translation.
    pub fn message(comptime self: Catalog, comptime source: []const u8) Message {
        return comptime .{ .zh = source, .en = self.entries.get(source) orelse
            @compileError("Missing UI translation for " ++ source) };
    }
};

/// One setting for the application, including detached windows and dialogs.
/// Workers can read this setting to format messages. No window owns a copy.
var active_language = std.atomic.Value(Language).init(.zh);
var active_catalog = std.atomic.Value(?*const Catalog).init(null);

pub fn language() Language {
    return active_language.load(.monotonic);
}

pub fn setLanguage(value: Language) void {
    active_language.store(value, .monotonic);
}

/// Install immutable, program-lifetime application messages. Pass null to
/// use only the library's own captions. The default language is Chinese.
pub fn setCatalog(comptime catalog: ?*const Catalog) void {
    active_catalog.store(catalog, .release);
}

pub const shared = Catalog.init(@import("messages.zig").translations);

fn english(source: []const u8) []const u8 {
    if (active_catalog.load(.acquire)) |catalog| {
        if (catalog.entries.get(source)) |value| return value;
    }
    return shared.entries.get(source) orelse source;
}

/// Application overrides take precedence. Unknown captions are returned
/// unchanged. Returned strings borrow the input or the read-only catalog.
pub fn text(source: []const u8) []const u8 {
    if (language() == .zh or source.len == 0) return source;
    return english(source);
}

/// Resolve a runtime caption once for messages that outlive the current language.
pub fn caption(source: []const u8) Message {
    return .{ .zh = source, .en = english(source) };
}

/// Search both languages so a filter remains valid across language changes.
pub fn matches(source: []const u8, term: []const u8) bool {
    return std.ascii.findIgnoreCase(source, term) != null or
        std.ascii.findIgnoreCase(english(source), term) != null;
}

/// Static UTF-16 for native window titles without temporary allocations.
pub fn wide(comptime message: Message) [:0]const u16 {
    return switch (language()) {
        .zh => std.unicode.utf8ToUtf16LeStringLiteral(message.zh),
        .en => std.unicode.utf8ToUtf16LeStringLiteral(message.en),
    };
}

pub fn format(a: std.mem.Allocator, comptime pattern: Message, args: anytype) ![]const u8 {
    return pattern.format(language(), a, args);
}

test "application language, component fallback, overrides and untouched arguments" {
    const t = std.testing;
    const extra = comptime Catalog.init(.{ .{ "保存", "Store" }, .{ "画布", "Canvas" } });
    const initial = language();
    defer setLanguage(initial);
    setLanguage(.zh);
    try t.expectEqualStrings("保存", text("保存"));
    setLanguage(.en);
    try t.expectEqualStrings("Save", text("保存"));
    setCatalog(&extra);
    defer setCatalog(null);
    try t.expectEqualStrings("Store", text("保存"));
    try t.expectEqualStrings("Canvas", text("画布"));
    try t.expectEqualStrings("Cancel", text("取消"));
    try t.expectEqualStrings("未翻译", text("未翻译"));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("1 item", try shared.count(arena.allocator(), 1, "1 项", "{d} 项"));
    try t.expectEqualStrings("0 items", try shared.count(arena.allocator(), 0, "1 项", "{d} 项"));
    try t.expect(matches("画布", "CANV"));
    try t.expect(matches("画布", "画"));
    const out = try format(t.allocator, shared.message("新建 {s}{s}"), .{ "画布", ".zig" });
    defer t.allocator.free(out);
    try t.expectEqualStrings("New 画布.zig", out);
}
