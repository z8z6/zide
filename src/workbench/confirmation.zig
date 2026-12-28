//! Zide-specific save prompt. Layout, interaction and ownership live in the UI library.
const App = @import("app.zig");
const Confirmation = @import("zide_ui").components.Confirmation;
pub const Choice = Confirmation.Choice;
pub const Options = Confirmation.Options;

pub fn ask(app: *App, options: Options) !Choice {
    return app.dialogs().ask(options);
}

pub fn confirm(app: *App, options: Options) !bool {
    return app.dialogs().confirm(options);
}

pub fn close(app: *App, name: []const u8) !Choice {
    return ask(app, .{
        .title = "关闭前保存更改？",
        .detail = name,
        .hint = "选择「不保存」会丢失尚未保存的更改。",
        .accept = "保存",
        .discard = true,
    });
}
