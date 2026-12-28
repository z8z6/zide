//! Switch global settings and refresh the per-layer panels as one operation.
const std = @import("std");
const App = @import("../app.zig");
const Storage = @import("../../storage/paths.zig");
const Registry = @import("../../remote/registry.zig");
const Remotes = @import("../remote/actions.zig");
const Preferences = @import("store.zig");
const Dialogs = @import("../dialogs.zig");
const ui = @import("../interface.zig");

pub fn choose(app: *App, use_default: bool) !void {
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const path = if (use_default)
        app.layers.storage.default_root
    else
        try Dialogs.dataFolder(app, scratch.allocator()) orelse return;
    try change(app, path);
}

pub fn change(app: *App, path: []const u8) !void {
    const storage = app.layers.storage;
    const io = app.process.io;
    const a = app.allocator;
    if (storage.problem == null and !storage.temporary and std.ascii.eqlIgnoreCase(storage.location.root, path)) {
        app.layer.cache.usage.refresh();
        return;
    }
    try Remotes.checkConfigClosed(app);
    var next = Storage.prepare(a, io, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.DataPathNotWritable,
    };
    errdefer next.deinit(a);
    // Read the new configuration before switching. An invalid file must not
    // replace a working directory or be silently overwritten with defaults.
    const config = next.dir(.config);
    var registry = Registry{};
    errdefer registry.deinit(a);
    const legacy = storage.legacyFor(next.root);
    try registry.reload(app.process, config, legacy);
    const settings: ?Preferences = Preferences.read(io, a, config, if (legacy != null) app.layer.session.legacy_preferences else null) catch |err| switch (err) {
        error.FileNotFound => null,
        error.InvalidPreferences => return error.InvalidTargetPreferences,
        else => return err,
    };
    var languages = try @import("../../lsp/settings.zig").read(a, io, config);
    errdefer if (languages) |*loaded| loaded.deinit(a);
    var formatters = try @import("../../format/settings.zig").read(a, io, config);
    errdefer if (formatters) |*loaded| loaded.deinit(a);
    if (formatters == null) try app.formatters.write(a, io, config);
    if (languages == null) try app.language_settings.write(a, io, config);
    if (settings == null) try Preferences.snapshot(app).write(app, config);
    storage.activate(a, io, next);
    app.remotes.deinit(a);
    app.remotes = registry;
    if (languages) |loaded| {
        app.language_settings.deinit(a);
        app.language_settings = loaded;
    }
    if (formatters) |loaded| {
        app.formatters.deinit(a);
        app.formatters = loaded;
        formatters = null;
        app.applyIndentation();
    }
    for (app.layers.items()) |layer| layer.language.manager.reconfigure(&layer.ws, null);
    if (settings) |prefs| prefs.apply(app);
    for (app.layers.items()) |layer| layer.cache.reset(a);
    Remotes.resetSelection(app);
    if (storage.temporary) {
        app.tell(true, "新目录已启用，程序目录无法保存路径，仅本次有效", .{});
    } else if (storage.isDefault()) {
        app.tell(false, "已恢复默认数据目录", .{});
    } else app.tell(false, "已切换数据目录，原目录的数据已保留", .{});
}

pub fn copyPath(app: *App, selection: @FieldType(ui.Action, "data_path")) !void {
    var scratch = std.heap.ArenaAllocator.init(app.allocator);
    defer scratch.deinit();
    const storage = app.layers.storage;
    const roots = app.layer.ws.folders.paths;
    const path = switch (selection) {
        .root => storage.location.root,
        .category => |kind| storage.location.dir(kind),
        .project => |i| if (i < roots.len and app.layer.ws.remote() == null)
            try std.fs.path.join(scratch.allocator(), &.{ roots[i], Storage.project_dir })
        else
            return,
    };
    try @import("win").desktop.putText(app.surface.window, app.allocator, path);
    app.tell(false, "已复制目录路径", .{});
}
