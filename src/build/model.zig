//! Workspace build model. All slices in a catalog live in the catalog arena.
//! A source directory, a configuration and a target are separate identities.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const Atomic = @import("../storage/atomic.zig");
const path = std.fs.path;
pub const Allocator = std.mem.Allocator;
pub const Str = []const u8;
pub const Strings = []const Str;
pub const Kind = enum {
    cmake,
    zig,
    gradle,
    custom,

    pub fn label(self: Kind) Str {
        return switch (self) {
            .cmake => "CMake",
            .zig => "Zig Build",
            .gradle => "Gradle",
            .custom => "自定义命令",
        };
    }
};
pub const Mode = enum { build, tests };
pub const Task = enum { build, run, debug };
pub const TestInfo = struct {
    command: Strings = &.{},
    cwd: Str = "",
    environment: Strings = &.{},
    build_target: Str = "",
};
pub const Purpose = enum {
    build,
    tests,
    run,
    configure,
    discover,
    check,
    system,

    pub fn label(self: Purpose) Str {
        return switch (self) {
            .build => "构建",
            .tests => "测试",
            .run => "运行",
            .configure => "配置",
            .discover => "读取目标",
            .check => "检查",
            .system => "消息",
        };
    }
};
pub const Target = struct {
    name: Str,
    detail: Str = "",
    id: Str = "",
    file: Str = "",
    disabled: bool = false,
    runnable: bool = false,
    testing: bool = false,
    auxiliary: bool = false,
    /// Source paths are relative to the project root unless absolute.
    sources: Strings = &.{},
    // CTest may have identically named tests in different subdirectories.
    number: usize = 0,
    test_info: ?*TestInfo = null,
};
pub const Targets = []const Target;
pub const Custom = struct {
    name: Str,
    cwd: Str,
    build: Str = "",
    @"test": Str = "",
    run: Str = "",
};
pub const Pin = struct {
    key: Str = "",
    target: Str = "",
    generator: bool = false,
    mode: Mode = .build,
    number: usize = 0,
    profile: Str = "",
    /// Only set for a test selected in source, on scripts that accept this option.
    test_filter: Str = "",

    pub fn configured(category: LaunchKind, config: Launch) Pin {
        return .{ .key = config.key, .target = config.target, .mode = category.mode(), .number = config.number, .profile = config.name };
    }
    pub fn empty(self: Pin) bool {
        return self.key.len == 0 and self.profile.len == 0;
    }
    pub fn matches(self: Pin, mode: Mode, key: Str, item: ?Target, generator: bool) bool {
        const t = item orelse Target{ .name = "" };
        return self.mode == mode and self.generator == generator and eq(self.key, key) and eq(self.target, t.name) and
            (self.number == 0 or self.number == t.number);
    }
    pub fn kind(self: Pin) LaunchKind {
        return if (self.mode == .tests) .tests else .run;
    }
    pub fn display(self: Pin) Str {
        if (self.profile.len != 0) return self.profile;
        return if (self.test_filter.len != 0) self.test_filter else self.target;
    }
};
pub const Options = struct { key: Str, arguments: Str };
pub const BuildDirectory = struct { root: Str, config: Str, path: Str };
pub const LaunchKind = enum {
    run,
    tests,

    pub fn mode(self: LaunchKind) Mode {
        return if (self == .run) .build else .tests;
    }
};
/// An empty key identifies a standalone program. A linked profile resolves
/// its target against the current build catalog every time it is launched.
pub const Launch = struct {
    name: Str,
    program: Str = "",
    arguments: Str = "",
    cwd: Str = "",
    environment: Str = "",
    key: Str = "",
    target: Str = "",
    number: usize = 0,
    build_target: Str = "",
    before_build: bool = false,
};
pub const Profiles = struct {
    active: Str = "",
    items: []const Launch = &.{},

    pub fn find(self: Profiles, name: Str) ?usize {
        for (self.items, 0..) |profile, i| if (std.ascii.eqlIgnoreCase(name, profile.name)) return i;
        return null;
    }
    pub fn selected(self: Profiles) ?Launch {
        if (self.items.len == 0) return null;
        return self.items[self.find(self.active) orelse 0];
    }

    /// Replace by name rather than an index from an earlier workspace scan.
    pub fn update(self: Profiles, a: Allocator, original: Str, value: ?Launch) !Profiles {
        const index = self.find(original);
        if (original.len > 0 and index == null) return error.ConfigurationChanged;
        if (value) |v| {
            if (v.name.len == 0) return error.MissingConfigurationName;
            if (self.find(v.name)) |other| if (other != index) return error.DuplicateConfigurationName;
            const items = try a.alloc(Launch, self.items.len + @as(usize, @intFromBool(index == null)));
            @memcpy(items[0..self.items.len], self.items);
            items[index orelse self.items.len] = v;
            return .{ .items = items, .active = v.name };
        }
        const i = index orelse return error.ConfigurationChanged;
        const items = try std.mem.concat(a, Launch, &.{ self.items[0..i], self.items[i + 1 ..] });
        return .{
            .items = items,
            .active = if (items.len == 0) "" else if (index == self.find(self.active)) items[@min(i, items.len - 1)].name else self.active,
        };
    }
};
pub const Settings = struct {
    version: u32 = 1,
    paths: Strings = &.{},
    commands: []const Custom = &.{},
    options: []const Options = &.{},
    directories: []const BuildDirectory = &.{},
    active: Pin = .{},
    tests: Pin = .{}, // Read only for v1 migration.
    run_configs: Profiles = .{},
    test_configs: Profiles = .{},

    pub fn profiles(self: Settings, kind: LaunchKind) Profiles {
        return if (kind == .run) self.run_configs else self.test_configs;
    }

    /// Read the former separate selections only when importing a v1 file.
    /// From then on all three actions follow the same identity.
    pub fn upgrade(self: *Settings) void {
        if (self.version != 1) return;
        if (self.active.empty()) {
            if (!self.tests.empty()) {
                self.active = self.tests;
                self.active.mode = .tests;
            } else if (self.run_configs.selected()) |profile| {
                self.active = .configured(.run, profile);
            } else if (self.test_configs.selected()) |profile| {
                self.active = .configured(.tests, profile);
            }
        }
        self.tests = .{};
        self.version = 2;
    }
    pub fn currentProfile(self: Settings) ?Launch {
        if (self.active.profile.len == 0) return null;
        const set = self.profiles(self.active.kind());
        return set.items[set.find(self.active.profile) orelse return null];
    }
    pub fn arguments(self: Settings, key: Str) Str {
        for (self.options) |opt| if (eq(key, opt.key)) return opt.arguments;
        return "";
    }

    /// Update all references as a unit when the directory part of a key changes.
    /// Settings may borrow slices from a live catalog, so use copy-on-write.
    pub fn rekey(self: *Settings, a: Allocator, old: Str, new: Str) !void {
        if (eq(old, new)) return;
        if (eq(self.active.key, old)) self.active.key = new;
        for ([_]*Profiles{ &self.run_configs, &self.test_configs }) |group| {
            for (group.items) |item| {
                if (!eq(item.key, old)) continue;
                const items = try a.dupe(Launch, group.items);
                for (items) |*p| if (eq(p.key, old)) {
                    p.key = new;
                };
                group.items = items;
                break;
            }
        }
        for (self.options) |opt| {
            if (!eq(opt.key, old)) continue;
            const options = try a.dupe(Options, self.options);
            for (options) |*p| if (eq(p.key, old)) {
                p.key = new;
            };
            self.options = options;
            break;
        }
    }
};

pub const ZigProgram = @import("zig_programs.zig").App;

pub const Context = struct {
    kind: Kind,
    root: Str,
    title: Str,
    profile: Str = "",
    key: Str = "",
    binary: Str = "",
    generator: Str = "",
    make_program: Str = "",
    msvc_compiler: Str = "",
    config: Str = "",
    preset: Str = "",
    build_preset: Str = "",
    test_preset: Str = "",
    reply_dir: Str = "",
    projects: Str = "",
    custom: ?usize = null,
    attached: ?usize = null,
    configured: bool = false,
    /// Zide's Debug and Release directories are variants of one source entry.
    managed_variant: bool = false,
    stale: bool = false,
    external: bool = false,
    targets: Targets = &.{},
    tests: Targets = &.{},
    targets_complete: bool = false,
    tests_complete: bool = false,
    arguments: Str = "",
    problem: Str = "",
    zig_programs: []const ZigProgram = &.{},
    zig_test_filter: bool = false,

    pub fn label(self: Context, name: Str) Str {
        return programLabel(self.zig_programs, name);
    }

    pub fn programLabel(programs: []const ZigProgram, name: Str) Str {
        for (programs) |app| if (eq(app.step, name) and app.name.len > 0) return app.name;
        return name;
    }

    pub fn installedProgram(self: Context, step: Str) ?Str {
        if (self.kind != .zig or !eq(step, "install")) return null;
        for (self.zig_programs) |app| if (eq(app.step, step)) return app.name;
        return null;
    }

    pub fn list(self: Context, mode: Mode) Targets {
        return if (mode == .build) self.targets else self.tests;
    }
    pub fn complete(self: Context, mode: Mode) bool {
        return if (mode == .build) self.targets_complete else self.tests_complete;
    }
    pub fn identity(self: Context, a: Allocator) !Str {
        const source = try normalized(a, self.root);
        const out = if (self.binary.len == 0) "" else try normalized(a, self.binary);
        return std.mem.join(a, "|", &.{ @tagName(self.kind), source, out, self.profile, if (self.custom != null) self.title else "" });
    }
    pub fn contains(self: Context, mode: Mode, name: Str) bool {
        for (self.list(mode)) |t| if (eq(t.name, name)) return true;
        return false;
    }
};

pub const Catalog = struct {
    // Bound on the UI thread after discovery. This machine-only pointer is
    // never serialized, and no worker retains a borrowed program path.
    tools: *const @import("../toolchain.zig").Values = &.{},
    roots: Strings,
    base: Str,
    file: Str,
    settings: Settings = .{},
    entries: std.ArrayList(Context) = .empty,
    warning: Str = "",
    invalid_settings: bool = false,

    pub fn add(self: *Catalog, a: Allocator, entry: Context) !void {
        var ctx = entry;
        ctx.key = try ctx.identity(a);
        ctx.arguments = self.settings.arguments(ctx.key);
        ctx.external = !insideAny(self.roots, ctx.root) or (ctx.binary.len > 0 and !insideAny(self.roots, ctx.binary));
        for (self.settings.paths, 0..) |s, i| {
            const p = try path.resolveAlloc(a, &.{ self.base, s });
            if (samePath(p, ctx.root) or samePath(p, ctx.binary)) ctx.attached = i;
        }
        if (self.find(ctx.key) != null) return;
        try self.entries.append(a, ctx);
    }
    pub fn find(self: *const Catalog, key: Str) ?usize {
        if (key.len != 0) for (self.entries.items, 0..) |entry, i| {
            if (eq(entry.key, key)) return i;
        };
        return null;
    }
    pub fn save(self: *const Catalog, a: Allocator, io: std.Io, settings: Settings) !void {
        if (self.invalid_settings) return error.InvalidBuildSettings;
        if (self.file.len == 0) return error.NoWorkspace;
        var saved = settings;
        saved.upgrade();
        if (saved.version != 2) return error.InvalidBuildSettings;
        // Only the shared selection belongs on disk. Profiles.active is
        // the editor's temporary selection while adding/removing a row.
        const bytes = try std.json.Stringify.valueAlloc(a, .{
            .version = saved.version,
            .paths = saved.paths,
            .commands = saved.commands,
            .options = saved.options,
            .directories = saved.directories,
            .active = saved.active,
            .run_configs = .{ .items = saved.run_configs.items },
            .test_configs = .{ .items = saved.test_configs.items },
        }, .{ .whitespace = .indent_2 });
        defer a.free(bytes);
        try Atomic.replace(io, self.file, bytes, .{ .create_parent = true });
    }
};

pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub const samePath = Paths.equal;
pub const inside = Paths.contains;
pub const normalized = Paths.keyAlloc;

pub fn insideAny(roots: Strings, file: Str) bool {
    for (roots) |root| if (inside(root, file)) return true;
    return false;
}
pub fn isFile(io: std.Io, file: Str) bool {
    const s = std.Io.Dir.cwd().statFile(io, file, .{}) catch return false;
    return s.kind == .file;
}
pub fn read(a: Allocator, io: std.Io, dir: Str, rel: Str, max: usize) !Str {
    return std.Io.Dir.cwd().readFileAlloc(io, try path.join(a, &.{ dir, rel }), a, .limited(max));
}
pub fn decode(comptime T: type, a: Allocator, data: Str) !T {
    const bytes = if (std.mem.startsWith(u8, data, "\xef\xbb\xbf")) data[3..] else data;
    return std.json.parseFromSliceLeaky(T, a, bytes, .{ .ignore_unknown_fields = true });
}
pub fn sort(targets: []Target) void {
    std.mem.sort(Target, targets, {}, struct {
        fn less(_: void, x: Target, y: Target) bool {
            return std.ascii.orderIgnoreCase(x.name, y.name) == .lt;
        }
    }.less);
}
pub fn copyStrings(a: Allocator, list: Strings) !Strings {
    const result = try a.alloc(Str, list.len);
    for (list, 0..) |s, i| result[i] = try a.dupe(u8, s);
    return result;
}

/// Each command is an argv, including custom commands. Shell syntax is
/// available only when the user explicitly chooses a shell as executable.
pub const Command = struct {
    cwd: Str,
    argv: Strings,
    purpose: Purpose,
    title: Str = "",
    environment: Str = "",
    msvc_compiler: Str = "",

    pub fn clone(self: Command, a: Allocator) !Command {
        return .{ .cwd = try a.dupe(u8, self.cwd), .argv = try copyStrings(a, self.argv), .purpose = self.purpose, .title = try a.dupe(u8, self.title), .environment = try a.dupe(u8, self.environment), .msvc_compiler = try a.dupe(u8, self.msvc_compiler) };
    }
    pub fn text(self: Command, a: Allocator) !Str {
        var out: std.ArrayList(u8) = .empty;
        for (self.argv, 0..) |arg, n| {
            if (n != 0) try out.append(a, ' ');
            if (arg.len > 0 and std.mem.findAny(u8, arg, " \t\"") == null) {
                try out.appendSlice(a, arg);
                continue;
            }
            try out.append(a, '"');
            var slashes: usize = 0;
            for (arg) |ch| {
                if (ch == '\\') {
                    slashes += 1;
                    continue;
                }
                try out.appendNTimes(a, '\\', if (ch == '"') 2 * slashes + 1 else slashes);
                slashes = 0;
                try out.append(a, ch);
            }
            try out.appendNTimes(a, '\\', 2 * slashes);
            try out.append(a, '"');
        }
        return out.items;
    }
};
pub fn split(a: Allocator, command: Str) !Strings {
    if (std.mem.findAny(u8, command, "\x00\r\n") != null) return error.InvalidCommand;
    const w = try std.unicode.utf8ToUtf16LeAlloc(a, try std.mem.concat(a, u8, &.{ "cmd ", command }));
    var args = try std.process.Args.Iterator.Windows.init(a, w);
    defer args.deinit();
    _ = args.skip();
    var list: std.ArrayList(Str) = .empty;
    while (args.next()) |arg| try list.append(a, try a.dupe(u8, arg));
    return list.items;
}

test "custom arguments round trip quotes, spaces and trailing slashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd: Command = .{ .purpose = .run, .cwd = ".", .argv = &.{ "my tool.exe", "a\"b", "", "test & build", "C:\\Program Files\\" } };
    const args = try split(a, try cmd.text(a));
    try std.testing.expectEqual(cmd.argv.len, args.len);
    for (args, cmd.argv) |s, expected| try std.testing.expectEqualStrings(expected, s);
}
