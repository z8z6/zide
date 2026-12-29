//! Application captions only. The UI library owns lookup and shared messages.
pub const catalog = @import("zide_ui").Catalog(.{
    .zh = @import("locales/zh_CN.zig").texts,
    .en = @import("locales/en_US.zig").texts,
});
pub const TextId = catalog.TextId;
pub const tr = catalog.tr;
