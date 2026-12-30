//! Passive discovery. No executable or user build script is run here.
//! Workspace folders are search scopes, never assumed to be build roots.
const std = @import("std");
const dirs = @import("directories.zig");
const m = @import("model.zig");
const cmake = @import("cmake.zig");
const presets = @import("presets.zig");
const steps = @import("steps.zig");
const A = m.Allocator;
const Str = m.Str;
const path = std.fs.path;
const Io = std.Io;
const Dir = Io.Dir;

pub const Scope = struct {
    roots: m.Strings,
    workspace: ?Str = null,

    pub fn clone(self: Scope, a: A) !Scope {
        return .{ .roots = try m.copyStrings(a, self.roots), .workspace = if (self.workspace) |s| try a.dupe(u8, s) else null };
    }
    pub fn equals(self: Scope, other: Scope) bool {
        if (!m.samePath(self.workspace orelse "", other.workspace orelse "") or self.roots.len != other.roots.len) return false;
        for (self.roots, other.roots) |x, y| if (!m.samePath(x, y)) return false;
        return true;
    }
};
fn projectName(bytes: Str) ?Str {
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |line| {
        const row = std.mem.trimStart(u8, line, " \t");
        if (!std.ascii.startsWithIgnoreCase(row, "project")) continue;
        const args = std.mem.trimStart(u8, row[7..], " \t");
        if (args.len == 0 or args[0] != '(') continue;
        const name = std.mem.trimStart(u8, args[1..], " \t\"");
        return name[0 .. std.mem.findAny(u8, name, " \t\")$") orelse name.len];
    }
    return null;
}
fn skip(name: Str) bool {
    if (name.len == 0 or name[0] == '.') return true;
    for ([_]Str{ "node_modules", "zig-out", "CMakeFiles", "vendor", "third_party", "third-party", "_deps", "target", "dist", "__pycache__" }) |word| if (m.eq(name, word)) return true;
    return false;
}
fn isBuild(name: Str) bool {
    return m.eq(name, "build") or std.mem.startsWith(u8, name, "build-") or std.mem.startsWith(u8, name, "cmake-build-");
}
fn entryLess(_: void, x: m.Context, y: m.Context) bool {
    const existing_x = x.configured and !x.managed_variant;
    const existing_y = y.configured and !y.managed_variant;
    if (existing_x != existing_y) return existing_x;
    if (x.custom != null and y.custom == null) return true;
    if (x.custom == null and y.custom != null) return false;
    if (x.root.len != y.root.len) return x.root.len < y.root.len;
    if (!m.samePath(x.root, y.root)) return std.ascii.orderIgnoreCase(x.root, y.root) == .lt;
    if (x.kind != y.kind) return @backingInt(x.kind) < @backingInt(y.kind);
    if (x.managed_variant != y.managed_variant) return x.managed_variant;
    if (!m.samePath(x.binary, y.binary)) return std.ascii.orderIgnoreCase(x.binary, y.binary) == .lt;
    return std.ascii.orderIgnoreCase(x.profile, y.profile) == .lt;
}

const Scanner = struct {
    a: A,
    tmp: A,
    io: Io,
    book: *m.Catalog,
    sources: std.StringHashMapUnmanaged(void) = .empty,
    trees: std.StringHashMapUnmanaged(void) = .empty,
    visited: std.StringHashMapUnmanaged(usize) = .empty,
    profiles: std.ArrayList(m.Context) = .empty,

    fn exists(self: *Scanner, dir: Str, name: Str) !bool {
        return m.isFile(self.io, try path.join(self.tmp, &.{ dir, name }));
    }
    fn source(self: *Scanner, dir: Str, title: Str) !void {
        const a = self.a;
        if ((try self.sources.getOrPut(self.tmp, try m.normalized(self.tmp, dir))).found_existing) return;
        const entries = presets.read(a, self.io, dir, title) catch |err| blk: {
            self.book.warning = @errorName(err);
            break :blk &.{};
        };
        for (entries) |preset| try self.profiles.append(a, preset);
        // There is always an explicit, isolated out-of-tree choice, including
        // when the only presets in a project are hidden building blocks.
        for ([_]Str{ "Debug", "Release" }) |cfg| {
            try self.profiles.append(a, .{ .kind = .cmake, .root = dir, .title = title, .profile = cfg, .config = cfg, .generator = "Ninja", .managed_variant = true });
        }
    }
    fn tree(self: *Scanner, dir: Str, check_relation: bool) !void {
        if (!try self.exists(dir, "CMakeCache.txt")) return;
        const key = try m.normalized(self.tmp, dir);
        if (self.trees.contains(key)) return;
        var tmp = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
        defer tmp.deinit();
        const bytes = m.read(tmp.allocator(), self.io, dir, "CMakeCache.txt", 16 << 20) catch return;
        const cache = cmake.Cache.parse(bytes);
        if (!path.isAbsolute(cache.source)) return;
        if (check_relation) {
            var matches = m.insideAny(self.book.roots, cache.source) or m.insideAny(self.book.roots, cache.llvm);
            for (self.book.roots) |r| if (m.inside(cache.source, r)) {
                matches = true;
                break;
            };
            if (!matches) return;
        }
        try self.trees.put(self.tmp, key, {});
        // Retire only our old generated variants. Their files remain usable
        // via an explicit build directory, but must not override new defaults.
        if (m.eq(cache.config, "Debug") or m.eq(cache.config, "Release")) {
            const old = try dirs.legacy(self.tmp, self.book.base, cache.source, cache.config);
            if (m.samePath(dir, old) and !m.samePath(dir, try path.resolveAlloc(self.tmp, &.{ cache.source, dirs.value(self.book.settings, cache.source, cache.config) }))) return;
        }
        const contexts = try cmake.load(self.a, self.io, try self.a.dupe(u8, dir), cache);
        for (contexts) |ctx| {
            try self.book.add(self.a, ctx);
            if (try self.exists(ctx.root, "CMakeLists.txt")) try self.source(ctx.root, ctx.title);
        }
    }
    fn binaries(self: *Scanner, dir: Str, check_relation: bool) !void {
        try self.tree(dir, check_relation);
        var d = Dir.cwd().openDir(self.io, dir, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var it = d.iterate();
        while (try it.next(self.io)) |e| {
            if (e.kind != .directory or skip(e.name)) continue;
            try self.tree(try path.join(self.tmp, &.{ dir, e.name }), check_relation);
        }
    }
    fn hints(self: *Scanner, root: Str) !void {
        // A compile database can point to a sibling output tree, even when
        // the workspace is a nested checkout. Read just the first record.
        for ([_]Str{ ".zide/compile_commands.json", "compile_commands.json" }) |name| {
            const f = Dir.cwd().openFile(self.io, try path.join(self.tmp, &.{ root, name }), .{}) catch continue;
            defer f.close(self.io);
            var buf: [65536]u8 = undefined;
            const got = f.readPositionalAll(self.io, &buf, 0) catch continue;
            const data = buf[0..got];
            const start = (std.mem.find(u8, data, "\"directory\"") orelse continue) + "\"directory\"".len;
            const val = std.mem.trimStart(u8, data[start..], " \t\n\r:");
            if (val.len < 2 or val[0] != '"') continue;
            const end = std.mem.findScalarPos(u8, val, 1, '"') orelse continue;
            const dir = m.decode(Str, self.tmp, val[0 .. end + 1]) catch continue;
            if (!path.isAbsolute(dir) or std.mem.startsWith(u8, dir, "\\\\")) continue;
            try self.tree(try path.resolveAlloc(self.tmp, &.{dir}), false);
        }
        try self.binaries(try path.join(self.tmp, &.{ root, ".zide/build" }), false);
        const parent = path.dirname(root) orelse return;
        if (path.dirname(parent) == null) return;
        var d = Dir.cwd().openDir(self.io, parent, .{ .iterate = true }) catch return;
        defer d.close(self.io);
        var it = d.iterate();
        while (try it.next(self.io)) |e| {
            if (e.kind != .directory or !isBuild(e.name)) continue;
            try self.binaries(try path.join(self.tmp, &.{ parent, e.name }), true);
        }
    }
    fn script(self: *Scanner, dir: Str, kind: m.Kind, rel: Str) !void {
        const data = m.read(self.tmp, self.io, dir, rel, 4 << 20) catch "";
        const lists = try steps.preview(self.a, kind, data);
        const standard = kind == .zig and std.mem.find(u8, data, "standardOptimizeOption(") != null;
        const configs: m.Strings = if (standard) &.{ "Default", "debug", "safe", "fast", "small" } else &.{"Default"};
        for (configs) |config| try self.book.add(self.a, .{
            .kind = kind,
            .title = path.basename(dir),
            .root = dir,
            .profile = config,
            .config = if (m.eq(config, "Default")) "" else config,
            .targets = lists.targets,
            .tests = lists.tests,
            .zig_programs = lists.zig_programs,
            .zig_test_filter = lists.zig_test_filter,
        });
    }
    fn walk(self: *Scanner, dir: Str, depth: usize, gradle_parent: bool) !void {
        if (self.visited.count() >= 4096 and depth != 0) {
            self.book.warning = "ScanLimitReached";
            return;
        }
        // A folder seen during the passive walk may later be attached as an
        // explicit root. It then deserves its own depth budget and root rules.
        const seen = try self.visited.getOrPut(self.tmp, try m.normalized(self.tmp, dir));
        if (seen.found_existing and seen.value_ptr.* <= depth) return;
        seen.value_ptr.* = depth;
        var d = Dir.cwd().openDir(self.io, dir, .{ .iterate = true }) catch |err| {
            if (depth == 0) self.book.warning = @errorName(err);
            return;
        };
        defer d.close(self.io);
        var sub: std.ArrayList(Str) = .empty;
        var it = d.iterate();
        var has_cache = false;
        var has_cmake = false;
        var has_zig = false;
        var settings = false;
        var gradle: Str = "";
        while (try it.next(self.io)) |e| {
            if (e.kind == .file) {
                if (m.eq(e.name, "CMakeCache.txt")) has_cache = true;
                if (m.eq(e.name, "CMakeLists.txt")) has_cmake = true;
                if (m.eq(e.name, "build.zig")) has_zig = true;
                if (m.eq(e.name, "settings.gradle") or m.eq(e.name, "settings.gradle.kts")) settings = true;
                if (m.eq(e.name, "build.gradle")) gradle = "build.gradle";
                if (m.eq(e.name, "build.gradle.kts")) gradle = "build.gradle.kts";
            } else if (e.kind == .directory and !skip(e.name) and depth < 4) {
                try sub.append(self.tmp, try path.join(self.tmp, &.{ dir, e.name }));
            }
        }
        if (has_cache) {
            try self.tree(dir, false);
            if (!has_cmake and !has_zig and !settings and gradle.len == 0) return;
        }
        const root = try self.a.dupe(u8, dir);
        var independent = false;
        if (has_cmake) {
            const bytes = m.read(self.tmp, self.io, dir, "CMakeLists.txt", 4 << 20) catch "";
            const title = projectName(bytes);
            if (title != null or depth == 0 or try self.exists(dir, "CMakePresets.json")) {
                try self.source(root, if (title != null and title.?.len > 0) try self.a.dupe(u8, title.?) else path.basename(root));
                independent = true;
            }
        }
        if (has_zig) try self.script(root, .zig, "build.zig");
        if (settings or (gradle.len > 0 and !gradle_parent)) try self.script(root, .gradle, if (gradle.len != 0) gradle else "settings.gradle");
        for (sub.items) |child| {
            const leaf = path.basename(child);
            if (isBuild(leaf)) {
                try self.binaries(child, false);
                if (try self.exists(child, "CMakeCache.txt")) continue;
            }
            // Stop descending into an independent project in a monorepo.
            // Additional nested roots can always be attached explicitly.
            if (depth > 0 and independent and !settings and !has_zig) continue;
            if (depth > 0 and (m.eq(leaf, "test") or m.eq(leaf, "tests") or m.eq(leaf, "include"))) continue;
            try self.walk(child, depth + 1, gradle_parent or settings);
        }
    }
    fn finish(self: *Scanner) !void {
        const a = self.a;
        var i: usize = 0;
        while (i < self.profiles.items.len) : (i += 1) {
            var ctx = self.profiles.items[i];
            if (ctx.managed_variant) {
                const raw = dirs.value(self.book.settings, ctx.root, ctx.config);
                ctx.binary = dirs.resolve(a, ctx.root, raw) catch |err| blk: {
                    ctx.problem = @errorName(err);
                    break :blk "";
                };
                if (ctx.problem.len == 0) {
                    var prior = ctx;
                    prior.binary = try dirs.legacy(self.tmp, self.book.base, ctx.root, ctx.config);
                    try self.book.settings.rekey(a, try prior.identity(self.tmp), try ctx.identity(a));
                }
            } else if (ctx.binary.len == 0 and ctx.problem.len == 0) {
                const id = std.hash.Wyhash.hash(0, try m.normalized(self.tmp, ctx.root));
                // Build/test presets share their configure preset's directory.
                const profile = if (ctx.preset.len != 0) ctx.preset else ctx.profile;
                const name = try std.fmt.allocPrint(a, "{x}-{s}", .{ id, profile });
                if (std.mem.findAny(u8, profile, "/\\:*?\"<>|") != null) {
                    ctx.problem = "InvalidPresetDirectory";
                } else ctx.binary = try path.join(a, &.{ self.book.base, ".zide/build", name });
            }
            if (ctx.binary.len != 0) try self.tree(ctx.binary, false);
            for (self.book.entries.items) |*existing| {
                if (!existing.configured or !m.samePath(ctx.root, existing.root) or !m.samePath(ctx.binary, existing.binary)) continue;
                if (ctx.config.len != 0 and existing.config.len != 0 and !m.eq(ctx.config, existing.config)) continue;
                if (ctx.managed_variant and m.eq(existing.profile, ctx.profile)) existing.managed_variant = true;
                ctx.configured = true;
                ctx.config = existing.config;
                ctx.generator = existing.generator;
                ctx.make_program = existing.make_program;
                ctx.msvc_compiler = existing.msvc_compiler;
                ctx.reply_dir = existing.reply_dir;
                ctx.targets = existing.targets;
                ctx.targets_complete = existing.targets_complete;
                ctx.stale = existing.stale;
                break;
            }
            try self.book.add(a, ctx);
        }
        // A project can have many profiles. Read its declarations once and
        // keep the same test preview available after a configure/rescan.
        var previews: std.StringHashMapUnmanaged(steps.Lists) = .empty;
        for (self.book.entries.items) |*ctx| {
            if (ctx.kind != .cmake) continue;
            const key = try m.normalized(self.tmp, ctx.root);
            const hit = try previews.getOrPut(self.tmp, key);
            if (!hit.found_existing) {
                const text = m.read(self.tmp, self.io, ctx.root, "CMakeLists.txt", 2 << 20) catch "";
                hit.value_ptr.* = try @import("cmake_source.zig").preview(a, text);
            }
            const preview = hit.value_ptr.*;
            if (!ctx.targets_complete or ctx.stale) {
                if (ctx.targets.len == 0) {
                    ctx.targets = preview.targets;
                } else if (preview.targets.len > 0) {
                    // TargetDirectories.txt knows names but not target kinds.
                    // Keep its extra entries when looking up executable hints.
                    var known: std.StringHashMapUnmanaged(usize) = .empty;
                    var targets = try std.ArrayList(m.Target).initCapacity(a, ctx.targets.len + preview.targets.len);
                    targets.appendSliceAssumeCapacity(ctx.targets);
                    for (ctx.targets, 0..) |item, n| try known.put(self.tmp, item.name, n);
                    for (preview.targets) |item| {
                        if (known.get(item.name)) |n| {
                            if (item.runnable and !ctx.targets_complete) targets.items[n] = item;
                        } else if (ctx.stale) targets.appendAssumeCapacity(item);
                    }
                    ctx.targets = targets.items;
                }
            }
            if (!ctx.tests_complete) ctx.tests = preview.tests;
        }
        for (self.book.settings.commands, 0..) |custom, index| {
            const cwd = try path.resolveAlloc(a, &.{ self.book.base, custom.cwd });
            const build = try a.alloc(m.Target, @intFromBool(custom.build.len != 0));
            const tests = try a.alloc(m.Target, @intFromBool(custom.@"test".len != 0));
            if (build.len > 0) build[0] = .{ .name = custom.name, .detail = custom.build };
            if (tests.len > 0) tests[0] = .{ .name = custom.name, .detail = custom.@"test" };
            try self.book.add(a, .{
                .kind = .custom,
                .root = cwd,
                .title = custom.name,
                .custom = index,
                .targets = build,
                .tests = tests,
                .targets_complete = true,
                .tests_complete = true,
            });
        }
        std.mem.sort(m.Context, self.book.entries.items, {}, entryLess);
    }
};

pub fn scan(a: A, io: Io, scope: Scope) !m.Catalog {
    if (scope.roots.len == 0) return error.NoWorkspace;
    const base = if (scope.workspace) |file| path.dirname(file) orelse scope.roots[0] else scope.roots[0];
    const name = if (scope.workspace) |file| try std.fmt.allocPrint(a, "{s}.build.json", .{path.basename(file)}) else "build.json";
    const file = try path.join(a, &.{ base, ".zide", name });
    var book: m.Catalog = .{ .roots = scope.roots, .base = base, .file = file, .settings = .{ .version = 2 } };
    if (Dir.cwd().readFileAlloc(io, file, a, .limited(4 << 20))) |json| {
        book.settings = std.json.parseFromSliceLeaky(m.Settings, a, json, .{}) catch |err| blk: {
            book.invalid_settings = true;
            book.warning = @errorName(err);
            break :blk .{};
        };
        book.settings.upgrade();
        if (book.settings.version != 2) {
            book.invalid_settings = true;
            book.warning = "UnsupportedBuildSettings";
            book.settings = .{};
        }
    } else |err| if (err != error.FileNotFound) {
        book.invalid_settings = true;
        book.warning = @errorName(err);
    }
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    var s: Scanner = .{ .a = a, .tmp = scratch.allocator(), .book = &book, .io = io };
    for (scope.roots) |root| {
        try s.hints(root);
        try s.walk(root, 0, false);
    }
    for (book.settings.paths) |entry| {
        const root = try path.resolveAlloc(a, &.{ base, entry });
        try s.walk(root, 0, false);
        try s.binaries(try path.join(s.tmp, &.{ root, ".zide/build" }), false);
    }
    try s.finish();
    return book;
}

test "workspace and build roots are independent, settings round-trip, cache does not imply a source root" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "repo/engine");
    try tmp.dir.createDirPath(t.io, "repo/subdir");
    try tmp.dir.createDirPath(t.io, "external");
    try tmp.dir.createDirPath(t.io, "build");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/engine/CMakeLists.txt", .data = "project(Engine)\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/engine/build.zig", .data = "b.step(\"test\", \"Tests\");" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/subdir/CMakeLists.txt", .data = "add_library(test x.cpp)" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "external/build.gradle.kts", .data = "tasks.register(\"test\")" });
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const root = try path.join(a, &.{ base, "repo" });
    const scope: Scope = .{ .roots = &.{root} };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "build/CMakeCache.txt", .data = try std.fmt.allocPrint(a, "CMAKE_HOME_DIRECTORY:INTERNAL={s}\nCMAKE_BUILD_TYPE:STRING=Debug\n", .{base}) });
    const catalog = try scan(a, t.io, scope);
    try t.expectEqual(4, catalog.entries.items.len);
    try t.expect(catalog.entries.items[0].configured and catalog.entries.items[0].external);
    try catalog.save(a, t.io, .{ .paths = &.{ "../external", "../external" }, .commands = &.{.{ .name = "local", .cwd = "../external", .build = "demo", .@"test" = "demo --test" }} });
    const updated = try scan(a, t.io, scope);
    try t.expectEqual(6, updated.entries.items.len);
    try t.expect(updated.entries.items[1].custom != null and updated.entries.items[1].tests.len == 1);
    const custom = updated.entries.items[1];
    var settings = updated.settings;
    settings.paths = &.{ "../external", "subdir" };
    settings.active = .{ .key = custom.key, .target = custom.title };
    settings.tests = .{ .key = custom.key, .target = custom.tests[0].name };
    try updated.save(a, t.io, settings);
    const restored = try scan(a, t.io, scope);
    try t.expectEqual(8, restored.entries.items.len);
    try t.expectEqualStrings("local", restored.settings.active.target);
    try t.expect(restored.settings.tests.empty());
    const json = try Dir.cwd().readFileAlloc(t.io, restored.file, a, .limited(1 << 20));
    try t.expectEqual(1, std.mem.count(u8, json, "\"active\""));
    try t.expect(std.mem.find(u8, json, "\"tests\":") == null);
    try t.expect(restored.find(restored.settings.active.key) != null);
    var found_nested = false;
    for (restored.entries.items) |ctx| if (m.eq(ctx.title, "subdir")) {
        try t.expect(ctx.attached == 1 and !ctx.external);
        found_nested = true;
    };
    try t.expect(found_nested);
}

test "managed CMake directories follow each source and migrate launch targets without moving old files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "repo/engine");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "repo/engine/CMakeLists.txt", .data = "project(Engine)\nadd_executable(app main.cpp)\n" });
    const repo = try tmp.dir.realPathFileAlloc(t.io, "repo", a);
    const root = try tmp.dir.realPathFileAlloc(t.io, "repo/engine", a);
    const scope: Scope = .{ .roots = &.{repo} };
    const first = try scan(a, t.io, scope);
    try t.expectEqual(2, first.entries.items.len);
    const debug = first.entries.items[0];
    try t.expect(m.samePath(debug.binary, try path.join(a, &.{ root, "build-debug" })));
    try t.expect(m.samePath(first.entries.items[1].binary, try path.join(a, &.{ root, "build-release" })));
    var old = debug;
    old.binary = try dirs.legacy(a, repo, root, "Debug");
    const legacy_key = try old.identity(a);
    try Dir.cwd().createDirPath(t.io, old.binary);
    const cache_file = try path.join(a, &.{ old.binary, "CMakeCache.txt" });
    try Dir.cwd().writeFile(t.io, .{ .sub_path = cache_file, .data = try std.fmt.allocPrint(a, "CMAKE_HOME_DIRECTORY:INTERNAL={s}\nCMAKE_BUILD_TYPE:STRING=Debug\n", .{root}) });
    try first.save(a, t.io, .{
        .active = .{ .key = legacy_key, .target = "app" },
        .options = &.{.{ .key = legacy_key, .arguments = "-DLOCAL=1" }},
        .run_configs = .{ .items = &.{.{ .name = "app", .key = legacy_key, .target = "app" }} },
        .test_configs = .{ .items = &.{.{ .name = "startup", .key = legacy_key }} },
    });
    const migrated = try scan(a, t.io, scope);
    try t.expectEqualStrings(debug.key, migrated.settings.active.key);
    try t.expect(migrated.find(legacy_key) == null);
    try t.expect(m.isFile(t.io, cache_file));
    var settings = migrated.settings;
    try t.expectError(error.InvalidBuildDirectory, dirs.change(a, t.io, &settings, debug, "."));
    try t.expectError(error.BuildDirectoryInUse, dirs.change(a, t.io, &settings, debug, "build-release"));
    const key = try dirs.change(a, t.io, &settings, debug, "../自定义 out");
    try migrated.save(a, t.io, settings);
    const updated = try scan(a, t.io, scope);
    const changed = updated.entries.items[updated.find(key).?];
    try t.expect(m.samePath(changed.binary, try path.join(a, &.{ repo, "自定义 out" })));
    try t.expectEqualStrings("-DLOCAL=1", changed.arguments);
    try t.expectEqualStrings(key, updated.settings.active.key);
    try t.expectEqualStrings(key, updated.settings.run_configs.items[0].key);
    try t.expectEqualStrings(key, updated.settings.test_configs.items[0].key);
    try t.expectEqualStrings(debug.key, try dirs.change(a, t.io, &settings, changed, ""));
}

test "named workspaces keep separate settings and never overwrite invalid JSON" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(t.io, "lib");
    try tmp.dir.createDirPath(t.io, "tools");
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const roots = [_]Str{ try path.join(a, &.{ base, "lib" }), try path.join(a, &.{ base, "tools" }) };
    const scope: Scope = .{ .roots = &roots, .workspace = try path.join(a, &.{ base, "example.workspace" }) };
    const before = try scan(a, t.io, scope);
    try t.expectEqualStrings("example.workspace.build.json", path.basename(before.file));
    try before.save(a, t.io, .{ .commands = &.{.{ .name = "Run", .cwd = "tools", .run = "demo" }} });
    const restored = try scan(a, t.io, scope);
    try t.expectEqual(1, restored.entries.items.len);
    try t.expect(m.samePath(roots[1], restored.entries.items[0].root));
    const other = try scan(a, t.io, .{ .roots = &roots, .workspace = try path.join(a, &.{ base, "other.workspace" }) });
    try t.expectEqual(0, other.entries.items.len);
    try Dir.cwd().writeFile(t.io, .{ .sub_path = before.file, .data = "{incomplete" });
    const malformed = try scan(a, t.io, scope);
    try t.expect(malformed.invalid_settings);
    try t.expectError(error.InvalidBuildSettings, malformed.save(a, t.io, .{}));
    try t.expectEqualStrings("{incomplete", try Dir.cwd().readFileAlloc(t.io, before.file, a, .limited(1024)));
}
