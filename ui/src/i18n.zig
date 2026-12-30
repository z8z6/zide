//! Shared UTF-8 interface messages. Install the application's static catalog
//! once, then change the language on the UI thread and redraw the application.
//! Resolve captions before measuring or filtering. Never translate user content.
//！i18n国际化语言支持，整体的设计是将每种文本固定一个key, 然后在单独的locale目录下，集中定义每种语言的翻译文本
//！所有绑定都在编译期完成，运行时使用key, 无需字符串查找
const std = @import("std");

/// 支持的语言枚举，目前只支持中文和英文
pub const Language = enum(u8) { zh, en };

/// 每个文本的不同语言表示，一维数组
pub const Message = std.EnumArray(Language, []const u8);

/// 默认语言
pub const source_language: Language = .zh;

pub const languages = std.enums.values(Language);

/// Each application owns a separate TextId type. Field names in the default
/// locale define the IDs. Other locales can declare them in any order.
/// 存放各语言文本的结构，每个应用是独立的，传入语言目录进行初始化
pub fn Catalog(comptime locales: anytype) type {
    @setEvalBranchQuota(8_000_000);

    // 检查默认语言的目录是否存在
    const source_tag = @tagName(source_language);
    if (!@hasField(@TypeOf(locales), source_tag)) @compileError("Missing UI language: " ++ source_tag);

    const Source = @TypeOf(@field(locales, source_tag));
    // 文本种类的枚举类型
    const Id = std.meta.FieldEnum(Source);
    const ids = std.enums.values(Id);
    if (ids.len == 0) @compileError("Empty UI catalog");
    // 检查key是否存在
    for (std.meta.fieldNames(@TypeOf(locales))) |key| {
        if (!@hasField(Language, key)) @compileError("Unknown UI language: " ++ key);
    }

    // Materialize the arrays here so even unused translations are checked.
    // 二维数组
    var data = std.EnumArray(Id, Message).initUndefined();
    // 遍历所有语言
    for (std.enums.values(Language)) |lang| {
        const tag = @tagName(lang);
        // 检查语言文件是否存在
        if (!@hasField(@TypeOf(locales), tag)) @compileError("Missing UI language: " ++ tag);
        const fields = @field(locales, tag);

        // 遍历所有文本
        for (ids) |id| {
            const name = @tagName(id);
            if (!@hasField(@TypeOf(fields), name)) @compileError("Missing translation: " ++ tag ++ "." ++ name);
            // 实际的文本
            const value: []const u8 = @field(fields, name);
            if (value.len == 0 or !std.unicode.utf8ValidateSlice(value))
                @compileError("Expected nonempty UTF-8 for " ++ tag ++ "." ++ name);
            // 写入 data 表
            data.getPtr(id).set(lang, value);
        }
        // 检查是否有多于基准语言的
        for (std.meta.fieldNames(@TypeOf(fields))) |name| {
            if (!@hasField(Source, name))
                @compileError("Unknown translation: " ++ tag ++ "." ++ name);
        }
    }
    const tables = data;
    return struct {
        /// 每个文本都有唯一的 ID
        pub const TextId = Id;

        fn get(lang: Language, id: TextId) []const u8 {
            return tables.getPtrConst(id).get(lang);
        }

        pub fn tr(id: TextId) []const u8 {
            return get(language(), id);
        }

        pub fn matches(id: TextId, term: []const u8) bool {
            for (languages) |lang| {
                if (std.ascii.findIgnoreCase(get(lang, id), term) != null) return true;
            }
            return false;
        }

        pub fn message(id: TextId) Message {
            return tables.getPtrConst(id).*;
        }

        pub fn count(a: std.mem.Allocator, n: usize, comptime one: TextId, comptime other: TextId) ![]const u8 {
            if (n == 1) return tr(one);
            return format(a, message(other), .{n});
        }

        // Legacy panels can supply captions as strings at runtime. Only
        // that adapter needs a reverse index. Stable ordering resolves an
        // ambiguous caption to its first ID. Typed callers use tr directly.
        const by_source = blk: {
            @setEvalBranchQuota(24_000_000);
            var sorted = ids[0..ids.len].*;
            std.mem.sort(TextId, &sorted, {}, less);
            break :blk sorted;
        };

        fn less(_: void, a: TextId, b: TextId) bool {
            return std.mem.lessThan(u8, get(source_language, a), get(source_language, b));
        }

        fn lookup(source: []const u8) ?Message {
            var lo: usize = 0;
            var hi: usize = by_source.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (std.mem.lessThan(u8, get(source_language, by_source[mid]), source)) lo = mid + 1 else hi = mid;
            }
            if (lo == by_source.len or !std.mem.eql(u8, get(source_language, by_source[lo]), source)) return null;
            return message(by_source[lo]);
        }

        /// Diagnostic adapters also accept uncatalogued literal formats.
        pub fn messageOrSource(comptime source: []const u8) Message {
            return comptime lookup(source) orelse .initFill(source);
        }
    };
}

/// One setting for the application, including detached windows and dialogs.
/// Workers can read this setting to format messages. No window owns a copy.
var active_language = std.atomic.Value(Language).init(source_language);
var active_catalog = std.atomic.Value(?*const fn ([]const u8) ?Message).init(null);

pub fn language() Language {
    return active_language.load(.monotonic);
}

pub fn setLanguage(value: Language) void {
    active_language.store(value, .monotonic);
}

/// Install immutable, program-lifetime application messages. Pass null to
/// use only the library's own captions. The default language is Chinese.
pub fn setCatalog(comptime catalog: ?type) void {
    active_catalog.store(if (catalog) |C| &C.lookup else null, .release);
}

pub const shared = @import("messages.zig").catalog;

fn dynamicMessage(source: []const u8) ?Message {
    if (active_catalog.load(.acquire)) |catalog| {
        if (catalog(source)) |value| return value;
    }
    return shared.lookup(source);
}

/// Application overrides take precedence. Unknown captions are returned
/// unchanged. Returned strings borrow the input or the read-only catalog.
pub fn text(source: []const u8) []const u8 {
    const lang = language();
    if (lang == source_language or source.len == 0) return source;
    return if (dynamicMessage(source)) |value| value.get(lang) else source;
}

/// Resolve a runtime caption once for messages that outlive the current language.
pub fn caption(source: []const u8) Message {
    return dynamicMessage(source) orelse .initFill(source);
}

/// Search all languages so a filter remains valid across language changes.
pub fn matches(source: []const u8, term: []const u8) bool {
    if (std.ascii.findIgnoreCase(source, term) != null) return true;
    const value = dynamicMessage(source) orelse return false;
    for (languages) |lang| {
        if (lang != source_language and std.ascii.findIgnoreCase(value.get(lang), term) != null) return true;
    }
    return false;
}

/// Static UTF-16 for native window titles without temporary allocations.
pub fn wide(comptime message: Message) [:0]const u16 {
    return switch (language()) {
        inline else => |tag| std.unicode.utf8ToUtf16LeStringLiteral(message.get(tag)),
    };
}

/// 编译期检查各语言的格式串，运行时只格式化当前语言。
pub fn format(a: std.mem.Allocator, comptime pattern: Message, args: anytype) ![]const u8 {
    return switch (language()) {
        inline else => |lang| std.fmt.allocPrint(a, pattern.get(lang), args),
    };
}

test "EnumArray messages cover all languages including literal fallbacks and native titles" {
    const t = std.testing;
    const previous = language();
    defer setLanguage(previous);
    const title = comptime shared.message(.notifications);
    const literal = "file{42}.zig";
    const unknown = comptime shared.messageOrSource(literal);
    inline for (languages) |lang| {
        setLanguage(lang);
        try t.expectEqualStrings(shared.tr(.notifications), title.get(lang));
        try t.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(title.get(lang)), wide(title));
        try t.expectEqualStrings(literal, unknown.get(lang));
        try t.expectEqualStrings(literal, caption(literal).get(lang));
    }
}

test "application language, component fallback, overrides and untouched arguments" {
    const t = std.testing;
    const extra = Catalog(.{
        .zh = .{ .save = "保存", .canvas = "画布", .save_game = "保存" },
        .en = .{ .canvas = "Canvas", .save_game = "Save game", .save = "Store" },
    });
    const initial = language();
    defer setLanguage(initial);
    setLanguage(.zh);
    try t.expectEqualStrings("保存", text("保存"));
    setLanguage(.en);
    try t.expectEqualStrings("Save", text("保存"));
    setCatalog(extra);
    try t.expectEqualStrings("Save game", extra.tr(.save_game));
    try t.expectEqualStrings("Store", extra.tr(.save));
    try t.expectEqualStrings("保存", extra.get(source_language, .save_game));
    defer setCatalog(null);
    try t.expectEqualStrings("Store", text("保存"));
    try t.expectEqualStrings("Canvas", text("画布"));
    try t.expectEqualStrings("Cancel", text("取消"));
    try t.expectEqualStrings("未翻译", text("未翻译"));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    try t.expectEqualStrings("1 item", try shared.count(arena.allocator(), 1, .one_item, .item_count));
    try t.expectEqualStrings("0 items", try shared.count(arena.allocator(), 0, .one_item, .item_count));
    try t.expect(matches("画布", "CANV"));
    try t.expect(matches("画布", "画"));
    const out = try format(t.allocator, shared.message(.new_file_with_extension), .{ "画布", ".zig" });
    defer t.allocator.free(out);
    try t.expectEqualStrings("New 画布.zig", out);
}
