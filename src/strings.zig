//! Application captions only. The UI library owns lookup and shared messages.
pub const catalog = @import("zide_ui").Catalog(.{
    .zh = @import("locales/zh_CN.zig").texts,
    .en = @import("locales/en_US.zig").texts,
});
pub const TextId = catalog.TextId;
pub const tr = catalog.tr;

/// Static menu and settings descriptors store the source-language caption.
pub fn source(comptime id: TextId) []const u8 {
    return comptime catalog.message(id).get(@import("zide_ui").i18n.source_language);
}

test "Zide text IDs preserve context, search both languages and format arguments" {
    const std = @import("std");
    const i18n = @import("zide_ui").i18n;
    const previous = i18n.language();
    defer i18n.setLanguage(previous);
    i18n.setLanguage(.zh);
    try std.testing.expectEqualStrings("固定", tr(.always_on_top));
    try std.testing.expectEqualStrings("固定", tr(.fixed_light));
    i18n.setLanguage(.en);
    try std.testing.expectEqualStrings("Always on top", tr(.always_on_top));
    try std.testing.expectEqualStrings("Fixed", tr(.fixed_light));
    try std.testing.expect(catalog.matches(.copy_path, "复制"));
    try std.testing.expect(catalog.matches(.copy_path, "PATH"));
    const path = try i18n.format(std.testing.allocator, catalog.message(.copy_path_with_value), .{"文件.zig"});
    defer std.testing.allocator.free(path);
    try std.testing.expectEqualStrings("Copy path   文件.zig", path);
}
