//! Map editor operations onto the public UI picker.
const std = @import("std");
const App = @import("../app.zig");
const FilePicker = @import("zide_ui").components.FilePicker;
const Directory = @import("directory.zig");
const Folders = @import("../../editor/folders.zig");
const Allocator = std.mem.Allocator;

pub const Mode = enum {
    open_file,
    save_file,
    open_workspace,
    save_workspace,
    open_folders,
    add_folders,
    build_root,
    work_dir,
    launch_program,
    data,
    language_dir,
    language_file,
    debug_target,
    remote_root,

    pub fn folders(self: Mode) bool {
        return switch (self) {
            .open_folders, .add_folders, .build_root, .work_dir, .data, .language_dir, .remote_root => true,
            else => false,
        };
    }
    pub fn multi(self: Mode) bool {
        return self == .open_folders or self == .add_folders;
    }
    fn manifest(self: Mode) bool {
        return self == .open_workspace or self == .save_workspace;
    }
    pub fn saving(self: Mode) bool {
        return self == .save_file or self == .save_workspace;
    }
    pub fn title(self: Mode) []const u8 {
        return switch (self) {
            .open_file => "打开文件",
            .save_file => "另存为",
            .open_folders => "在新工作层打开文件夹",
            .add_folders => "添加文件夹到工作区",
            .build_root => "选择源码或构建目录",
            .work_dir => "选择工作目录",
            .launch_program => "选择程序",
            .data => "选择数据目录",
            .language_dir => "选择语言目录",
            .language_file => "选择语言文件",
            .debug_target => "选择调试目标",
            .open_workspace => "打开工作区",
            .save_workspace => "保存工作区",
            .remote_root => "打开远程项目",
        };
    }
    pub fn acceptLabel(self: Mode) []const u8 {
        return switch (self) {
            .data, .language_dir, .build_root, .work_dir => "使用此目录",
            .add_folders => "添加",
            .save_workspace, .save_file => "保存",
            else => "打开",
        };
    }
};

pub const Options = struct {
    mode: Mode,
    initial: []const u8,
    name: []const u8 = "",
    remote: ?Directory.Remote = null,
};

pub fn pick(app: *App, output: Allocator, options: Options) !?[]const []const u8 {
    const mode = options.mode;
    var config = FilePicker.Options{
        .file_icon = @import("../icons.zig").file,
        .mode = if (mode.multi()) .folders else if (mode.folders()) .folder else if (mode.saving()) .save_file else .open_file,
        .initial = options.initial,
        .name = options.name,
        .title = mode.title(),
        .accept_label = mode.acceptLabel(),
        .extension = if (mode.manifest()) Folders.extension else null,
        .allow_missing_folder = mode == .data,
        .resolve_root = if (mode == .remote_root) Directory.hostPath else null,
        .hint = switch (mode) {
            .debug_target => "选择本地 .exe 程序或调试配置 .json",
            .data => "原目录的数据将保留",
            .remote_root => "选择远程项目的根目录",
            else => null,
        },
    };
    if (options.remote) |remote| {
        var reader = Directory{ .a = app.allocator, .remote = remote };
        defer reader.deinit();
        const label = try std.fmt.allocPrint(app.allocator, "{s}  ·  {s}", .{ remote.connection.profile.transport(), remote.connection.profile.name });
        defer app.allocator.free(label);
        config.provider = reader.provider(label);
        return FilePicker.pick(app.dialogs(), output, config);
    }
    if (app.layer.ws.remote() == null) config.shortcuts = app.layer.ws.folders.paths;
    return FilePicker.pick(app.dialogs(), output, config);
}
