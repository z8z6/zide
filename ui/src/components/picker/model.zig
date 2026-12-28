//! Choose local files and folders or browse a caller-provided directory.
//! Only explicit "new folder" creates a directory. Saving/overwriting files
//! and connecting to remote hosts remain the responsibility of the caller.
const std = @import("std");
const win = @import("win");
const api = win.api;
const ui = @import("../controls.zig");
const Popup = @import("../popup.zig");
const Directory = @import("directory.zig");
const Field = @import("../text_field.zig");
const Allocator = std.mem.Allocator;
const Picker = @This();
pub const Entry = Directory.Entry;
pub const Provider = Directory.Provider;
pub const parent = Directory.parent;

pub const Mode = enum {
    open_file,
    save_file,
    folder,
    folders,

    pub fn isFolder(self: Mode) bool {
        return self == .folder or self == .folders;
    }
    pub fn multi(self: Mode) bool {
        return self == .folders;
    }
    pub fn saving(self: Mode) bool {
        return self == .save_file;
    }
    pub fn title(self: Mode) []const u8 {
        return switch (self) {
            .open_file => "打开文件",
            .save_file => "另存为",
            .folder, .folders => "选择文件夹",
        };
    }
    pub fn acceptLabel(self: Mode) []const u8 {
        return switch (self) {
            .open_file => "打开",
            .save_file => "保存",
            .folder, .folders => "选择",
        };
    }
};

pub const Options = struct {
    mode: Mode = .open_file,
    initial: []const u8,
    name: []const u8 = "",
    title: ?[]const u8 = null,
    accept_label: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    shortcuts: []const []const u8 = &.{},
    /// Include the dot, e.g. ".txt". Save mode adds a missing extension.
    extension: ?[]const u8 = null,
    allow_missing_folder: bool = false,
    provider: ?Provider = null,
    /// The same file presentation callback used by FileBrowser. Applies
    /// uniformly to local entries and those supplied by a remote provider.
    file_icon: ?*const fn (@import("../../theme.zig").Theme, []const u8) @import("../file_browser/root.zig").FileIcon = null,
    /// An explicit, separately validated choice of a new provider root.
    /// Ordinary pickers cannot leave their provider's root.
    resolve_root: ?*const fn (Allocator, []const u8) anyerror![]const u8 = null,

    fn matches(self: Options, name: []const u8) bool {
        const ext = self.extension orelse return true;
        return std.ascii.eqlIgnoreCase(std.fs.path.extension(name), ext);
    }
};

pub fn free(a: Allocator, paths: []const []const u8) void {
    for (paths) |p| a.free(p);
    a.free(paths);
}

fn validFolderName(name: []const u8) bool {
    if (name.len == 0 or !std.unicode.utf8ValidateSlice(name) or
        std.mem.findAny(u8, name, "/\\:*?\"<>|") != null or
        name[name.len - 1] == '.' or name[name.len - 1] == ' ') return false;
    for (name) |c| if (c < 32 or c == 127) return false;
    return true;
}

pub const Focus = enum { list, path, name };

a: Allocator,
result_allocator: Allocator,
options: Options,
reader: Directory,
roots: []const []const u8,
results: ?[]const []const u8 = null,
location: Field = .{ .placeholder = "输入路径", .path = true },
filename: Field = .{ .placeholder = "选择文件或键入路径", .path = true },
new_directory: Field = .{ .placeholder = "文件夹名称" },
focus: Focus = .list,
hidden: bool = false,
creating: bool = false,
visible: std.ArrayList(usize) = .empty,
selected: ?usize = null,
anchor: ?usize = null,
first: usize = 0,
rows: usize = 1,
validation: Popup.Validation(Focus) = .{},

/// Returns owned UTF-8 paths (release with free), or null on cancel.
/// The host is obtained from desktop.dialogs(owner).
pub fn pick(host: anytype, output: Allocator, options: Options) !?[]const []const u8 {
    if (options.resolve_root != null and (options.mode != .folder or options.provider == null)) return error.InvalidPickerOptions;
    const a = host.desk.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var roots: std.ArrayList([]const u8) = .empty;
    if (options.provider) |remote| {
        try roots.append(tmp, remote.root);
        if (!std.mem.eql(u8, options.initial, remote.root)) try roots.append(tmp, options.initial);
    } else {
        try roots.appendSlice(tmp, options.shortcuts);
        const drives = api.GetLogicalDrives();
        for (0..26) |i| {
            if (drives & (@as(u32, 1) << @intCast(i)) == 0) continue;
            const drive = try std.fmt.allocPrint(tmp, "{c}:\\", .{@as(u8, 'A') + @as(u8, @intCast(i))});
            try roots.append(tmp, drive);
        }
    }
    var self = Picker{
        .a = a,
        .result_allocator = output,
        .options = options,
        .roots = roots.items,
        .reader = .{ .a = a, .io = host.desk.io, .provider = options.provider },
        .focus = if (options.mode.saving()) .name else .list,
    };
    defer self.reader.deinit();
    defer self.filename.deinit(a);
    defer self.new_directory.deinit(a);
    defer self.location.deinit(a);
    defer self.visible.deinit(a);
    try self.filename.set(a, options.name);
    try self.location.set(a, options.initial);
    try self.reader.request(options.initial);
    errdefer if (self.results) |paths| free(output, paths);
    try host.run(&self, 754, 504);
    return self.results;
}

pub fn nameField(self: *Picker) *Field {
    return if (self.creating) &self.new_directory else &self.filename;
}

pub fn folder(self: *const Picker) []const u8 {
    return if (self.reader.page.folder.len > 0) self.reader.page.folder else self.options.initial;
}
pub fn row(self: *const Picker, i: usize) *Directory.Entry {
    return &self.reader.page.entries[self.visible.items[i]];
}
pub fn selectionCount(self: *const Picker) usize {
    var count: usize = 0;
    for (self.reader.page.entries) |entry| count += @intFromBool(entry.selected);
    return count;
}
fn filter(self: *Picker) !void {
    self.visible.clearRetainingCapacity();
    for (self.reader.page.entries, 0..) |*entry, i| {
        entry.selected = false;
        if (!self.hidden and entry.name[0] == '.') continue;
        if (!entry.folder and (self.options.mode.isFolder() or !self.options.matches(entry.name))) continue;
        try self.visible.append(self.a, i);
    }
    self.first = 0;
    self.selected = null;
    self.anchor = null;
}

fn describe(self: *const Picker, err: anyerror) []const u8 {
    if (self.options.provider) |p| {
        if (p.describe) |message| if (message(err)) |detail| return detail;
    }
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => "无法访问此目录，请检查权限",
        error.FileNotFound, error.NotDir => "找不到此目录或文件",
        error.PathAlreadyExists => "同名文件或目录已存在",
        error.InvalidPath, error.BadPathName => "路径无效，请检查名称",
        error.DirectoryBusy => "正在读取目录，请稍候",
        error.DirectoryTimeout => "读取目录超时，请刷新重试",
        else => "读取失败，请检查路径或连接后重试",
    };
}

pub fn poll(self: *Picker) !bool {
    const done = self.reader.poll() catch |err| {
        self.validation.reject(.path, self.describe(err));
        self.focus = .path;
        return true;
    };
    if (!done) return false;
    // Do not replace a path the user started typing while the worker was busy.
    if (self.focus != .path) try self.location.set(self.a, self.folder());
    try self.filter();
    self.validation = .{};
    return true;
}

fn navigate(self: *Picker, dir: []const u8) !void {
    if (self.reader.future != null) return;
    self.reader.request(dir) catch |err| {
        self.validation.reject(.path, self.describe(err));
        self.focus = .path;
        return;
    };
    self.creating = false;
    if (!self.options.mode.saving()) try self.filename.set(self.a, "");
    self.focus = .list;
    self.validation = .{};
}

fn up(self: *Picker) !void {
    const up_path = Directory.parent(self.folder(), self.reader.rootPath()) orelse return;
    try self.navigate(up_path);
}
fn select(self: *Picker, i: usize, toggle: bool, range: bool) !void {
    if (i >= self.visible.items.len) return;
    self.creating = false;
    const multi = self.options.mode.multi();
    if (!multi or !toggle) for (self.reader.page.entries) |*entry| {
        entry.selected = false;
    };
    const entry = self.row(i);
    if (range and multi) {
        const anchor = self.anchor orelse i;
        for (@min(i, anchor)..@max(i, anchor) + 1) |j| self.row(j).selected = true;
    } else {
        entry.selected = if (multi and toggle) !entry.selected else true;
        self.anchor = i;
    }
    self.selected = i;
    self.focus = .list;
    self.validation = .{};
    if (i < self.first) self.first = i;
    if (i >= self.first + self.rows) self.first = i + 1 - self.rows;
    if (!entry.folder) try self.filename.set(self.a, entry.name);
}

fn finish(self: *Picker, absolute: []const u8) !bool {
    const out = try self.result_allocator.alloc([]const u8, 1);
    errdefer self.result_allocator.free(out);
    out[0] = try self.result_allocator.dupe(u8, absolute);
    self.results = out;
    return true;
}

fn resolve(self: *Picker, tmp: Allocator, input: []const u8) ![]const u8 {
    return self.reader.resolve(tmp, self.folder(), input);
}

fn openPath(self: *Picker, tmp: Allocator, enter: bool) !bool {
    const typed = std.mem.trim(u8, self.location.value(), " \t\"");
    if (std.mem.eql(u8, typed, "..")) {
        try self.up();
        return false;
    }
    const mode = self.options.mode;
    if (self.options.resolve_root != null and (std.mem.startsWith(u8, typed, "/") or (typed.len >= 2 and typed[1] == ':'))) {
        const path = try self.options.resolve_root.?(tmp, typed);
        const boundary = self.reader.rootPath().?;
        // An explicit new root can use another drive or host namespace.
        if (!enter or self.reader.page.folder.len == 0 or !std.ascii.startsWithIgnoreCase(path, boundary)) {
            return self.finish(path);
        }
    }
    const absolute = try self.resolve(tmp, typed);
    if (self.options.provider == null) {
        const info = std.Io.Dir.cwd().statFile(self.reader.io, absolute, .{}) catch |err| {
            if (err == error.FileNotFound and mode == .folder and self.options.allow_missing_folder) return self.finish(absolute);
            return err;
        };
        if (info.kind == .file and !mode.isFolder()) {
            if (!self.options.matches(absolute)) return error.InvalidPath;
            return self.finish(absolute);
        }
        if (info.kind != .directory) return error.NotDir;
        if (!enter and mode.isFolder()) return self.finish(absolute);
    } else if (!mode.isFolder()) {
        // The filename field accepts full remote paths. Also recognize a
        // file pasted in the address bar when it is in the current listing.
        const root = self.reader.rootPath().?;
        const up_path = Directory.parent(absolute, root);
        if (up_path != null and std.mem.eql(u8, up_path.?, self.folder())) {
            const start = (std.mem.findScalarLast(u8, absolute, '/') orelse return error.InvalidPath) + 1;
            for (self.reader.page.entries) |entry| {
                if (!entry.folder and self.options.matches(entry.name) and std.mem.eql(u8, entry.name, absolute[start..])) return self.finish(absolute);
            }
        }
    }
    try self.navigate(absolute);
    return false;
}

fn accept(self: *Picker, tmp: Allocator, enter: bool) !bool {
    const mode = self.options.mode;
    if (self.reader.future != null and !(self.options.resolve_root != null and self.focus == .path and !enter)) return false;
    if (self.creating) {
        const name = self.new_directory.value();
        if (!validFolderName(name)) return error.InvalidPath;
        const dir = try self.resolve(tmp, name);
        if (self.options.provider != null) return error.AccessDenied;
        try std.Io.Dir.cwd().createDir(self.reader.io, dir, .default_dir);
        self.creating = false;
        try self.navigate(dir);
        return false;
    }
    if (self.focus == .path and (enter or mode.isFolder() or !std.mem.eql(u8, self.location.value(), self.folder()))) return self.openPath(tmp, enter);
    if (self.reader.page.folder.len == 0) return error.NotDir;
    if (self.focus == .list) if (self.selected) |i| {
        const entry = self.row(i);
        if (entry.folder and ((enter and (!mode.multi() or self.selectionCount() <= 1)) or !mode.isFolder())) {
            try self.navigate(try self.resolve(tmp, entry.name));
            return false;
        }
    };
    if (mode.isFolder()) {
        const n = self.selectionCount();
        if (n == 0) return self.finish(self.folder());
        const out = try self.result_allocator.alloc([]const u8, n);
        var i: usize = 0;
        errdefer {
            for (out[0..i]) |path| self.result_allocator.free(path);
            self.result_allocator.free(out);
        }
        for (self.reader.page.entries) |entry| if (entry.selected) {
            out[i] = try self.result_allocator.dupe(u8, try self.resolve(tmp, entry.name));
            i += 1;
        };
        self.results = out;
        return true;
    }
    var filename = std.mem.trim(u8, self.filename.value(), " \t\"");
    if (filename.len == 0) {
        self.validation.reject(.name, "请选择文件或输入文件名");
        self.focus = .name;
        return false;
    }
    if (mode.saving() and !self.options.matches(filename)) filename = try std.mem.concat(tmp, u8, &.{ filename, self.options.extension.? });
    const absolute = try self.resolve(tmp, filename);
    if (self.options.provider == null) {
        const info = std.Io.Dir.cwd().statFile(self.reader.io, absolute, .{}) catch |err| {
            if (err == error.FileNotFound and mode.saving()) return self.finish(absolute);
            return err;
        };
        if (info.kind == .directory) {
            try self.navigate(absolute);
            return false;
        }
        if (info.kind != .file) return error.InvalidPath;
    }
    if (!self.options.matches(absolute)) return error.InvalidPath;
    return self.finish(absolute);
}
fn submit(self: *Picker, enter: bool) !bool {
    var arena = std.heap.ArenaAllocator.init(self.a);
    defer arena.deinit();
    return self.accept(arena.allocator(), enter) catch |err| {
        self.focus = if (self.creating or self.focus == .name) .name else .path;
        self.validation.reject(self.focus, self.describe(err));
        return false;
    };
}

pub fn editing(self: *const Picker, item: Popup.Action) bool {
    return (item == .path and self.focus == .path) or (item == .name and self.focus == .name);
}

pub fn selectText(self: *Picker, item: Popup.Action, x: f32, extend: bool) void {
    self.focus = if (item == .path) .path else .name;
    if (self.focus == .path) self.creating = false;
    const field = if (self.focus == .path) &self.location else self.nameField();
    field.place(x, extend);
}

pub fn activate(self: *Picker, action: Popup.Action, mods: anytype, double: bool) !bool {
    switch (action) {
        .close => return true,
        .cancel => {
            if (!self.creating) return true;
            self.creating = false;
            self.validation = .{};
            self.focus = .list;
        },
        .accept => return self.submit(false),
        .path => {
            self.creating = false;
            self.focus = .path;
            self.location.selectAll();
        },
        .name => {
            self.focus = .name;
            self.nameField().selectAll();
        },
        .up => try self.up(),
        .refresh => try self.navigate(self.folder()),
        .hidden => {
            self.hidden = !self.hidden;
            try self.filter();
        },
        .new_folder => {
            if (self.options.provider != null or self.reader.future != null or self.reader.page.folder.len == 0) return false;
            self.creating = true;
            self.focus = .name;
            self.validation = .{};
            try self.new_directory.set(self.a, @import("../../i18n.zig").text("新建文件夹"));
        },
        .root => |i| if (i < self.roots.len) try self.navigate(self.roots[i]),
        .entry, .toggle => |i| {
            if (self.reader.future != null or i >= self.visible.items.len) return false;
            try self.select(i, action == .toggle or mods.control, mods.shift);
            if (double and action == .entry) return self.submit(true);
        },
        else => {},
    }
    return false;
}

pub fn key(self: *Picker, window: *win.Window, k: win.KeyEvent) !bool {
    const code = k.virtual_key;
    const ctrl = k.modifiers.control;
    if (code == api.VK_ESCAPE) return self.activate(.cancel, k.modifiers, false);
    if (code == api.VK_RETURN) return if (k.action == .press) self.submit(!ctrl) else false;
    if (ctrl and code == 'L') return self.activate(.path, k.modifiers, false);
    if (ctrl and code == 'H') return self.activate(.hidden, k.modifiers, false);
    if (code == api.VK_F5) return self.activate(.refresh, k.modifiers, false);
    if (k.modifiers.alt and code == api.VK_UP) return self.activate(.up, k.modifiers, false);
    if (code == api.VK_TAB) {
        if (self.creating) return false;
        const has_name = !self.options.mode.isFolder();
        self.focus = if (k.modifiers.shift) switch (self.focus) {
            .path => if (has_name) .name else .list,
            .list => .path,
            .name => .list,
        } else switch (self.focus) {
            .path => .list,
            .list => if (has_name) .name else .path,
            .name => .path,
        };
        return false;
    }
    if (self.focus != .list and code != api.VK_UP and code != api.VK_DOWN) {
        const field = if (self.focus == .path) &self.location else self.nameField();
        try field.key(self.a, window, k);
        if (code == api.VK_DELETE or code == api.VK_BACK or (ctrl and (code == 'V' or code == 'X'))) self.validation = .{};
        return false;
    }
    if (code == api.VK_BACK) {
        try self.up();
        return false;
    }
    const n = self.visible.items.len;
    if (n == 0 or self.reader.future != null) return false;
    const cur = self.selected orelse 0;
    const next = switch (code) {
        api.VK_HOME => 0,
        api.VK_END => n - 1,
        api.VK_UP => cur -| 1,
        api.VK_DOWN => if (self.selected == null) 0 else @min(n - 1, cur + 1),
        api.VK_PRIOR => cur -| self.rows,
        api.VK_NEXT => @min(n - 1, cur + self.rows),
        api.VK_SPACE => cur,
        else => return false,
    };
    try self.select(next, code == api.VK_SPACE, k.modifiers.shift);
    return false;
}

pub fn textInput(self: *Picker, input: anytype) !void {
    if (input.codepoint < 32 or self.focus == .list) return;
    var buf: [4]u8 = undefined;
    const len = try std.unicode.utf8Encode(input.codepoint, &buf);
    const field = if (self.focus == .path) &self.location else self.nameField();
    for (0..@min(64, input.repeat_count)) |_| try field.insert(self.a, buf[0..len]);
    self.validation = .{};
}

pub fn wheel(self: *Picker, delta: i16) void {
    if (delta < 0) self.first = @min(self.visible.items.len -| self.rows, self.first + 3) else self.first -|= 3;
}
pub fn paint(self: *Picker, c: Popup.Canvas, b: ui.Rect) !void {
    try @import("paint.zig").draw(self, c, b);
}
