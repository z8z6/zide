//! Default captions used by the reusable UI components.
pub const catalog = @import("i18n.zig").Catalog(.{
    .zh = @import("locales/zh_CN.zig").texts,
    .en = @import("locales/en_US.zig").texts,
});
pub const TextId = catalog.TextId;
pub const tr = catalog.tr;
