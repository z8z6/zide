//! Read an existing CMake build tree without running CMake, touching the
//! cache or walking a source tree. Only the newest reply index is current.
const std = @import("std");
const m = @import("model.zig");
const A = m.Allocator;
const Str = m.Str;
const path = std.fs.path;
const Dir = std.Io.Dir;
const Io = std.Io;

pub const Cache = struct {
    source: Str = "",
    title: Str = "",
    config: Str = "",
    configs: Str = "",
    generator: Str = "",
    make_program: Str = "",
    msvc_compiler: Str = "",
    c_compiler: Str = "",
    cpp_compiler: Str = "",
    projects: Str = "",
    llvm: Str = "",

    pub fn parse(bytes: Str) Cache {
        var result: Cache = .{};
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            if (line[0] == '#' or line[0] == '/') continue;
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            const value = line[(std.mem.findScalar(u8, line, '=') orelse continue) + 1 ..];
            const key = line[0..colon];
            if (m.eq(key, "CMAKE_HOME_DIRECTORY")) result.source = value;
            if (m.eq(key, "CMAKE_PROJECT_NAME")) result.title = value;
            if (m.eq(key, "CMAKE_BUILD_TYPE")) result.config = value;
            if (m.eq(key, "CMAKE_CONFIGURATION_TYPES")) result.configs = value;
            if (m.eq(key, "CMAKE_GENERATOR")) result.generator = value;
            if (m.eq(key, "CMAKE_MAKE_PROGRAM")) result.make_program = value;
            if (m.eq(key, "CMAKE_C_COMPILER")) result.c_compiler = value;
            if (m.eq(key, "CMAKE_CXX_COMPILER")) result.cpp_compiler = value;
            if ((m.eq(key, "CMAKE_C_COMPILER") or m.eq(key, "CMAKE_CXX_COMPILER")) and @import("msvc.zig").isDriver(value)) result.msvc_compiler = value;
            if (m.eq(key, "LLVM_ENABLE_PROJECTS")) result.projects = value;
            if (m.eq(key, "LLVM_SOURCE_DIR")) result.llvm = value;
        }
        return result;
    }
};

const Index = struct {
    objects: []const struct { kind: Str, jsonFile: Str = "" } = &.{},
};
const Model = struct {
    paths: struct { source: Str, build: Str },
    configurations: []const struct {
        name: Str = "",
        projects: []const struct { name: Str } = &.{},
        targets: []const struct { id: Str, name: Str, jsonFile: Str, projectIndex: usize = 0 } = &.{},
    },
};
pub fn safeName(file: Str) bool {
    return file.len > 5 and std.mem.endsWith(u8, file, ".json") and std.mem.findAny(u8, file, "/\\:\x00") == null;
}
pub fn readModel(a: A, io: Io, reply: Str, generated: *i128) !Model {
    var dir = try Dir.cwd().openDir(io, reply, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var newest: Str = "";
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.startsWith(u8, entry.name, "index-") or !safeName(entry.name)) continue;
        if (std.mem.order(u8, newest, entry.name) == .lt) newest = try a.dupe(u8, entry.name);
    }
    if (newest.len == 0) return error.NoCodeModel;
    if (dir.statFile(io, newest, .{})) |st| {
        generated.* = st.mtime.nanoseconds;
    } else |_| {}
    const index = try m.decode(Index, a, try m.read(a, io, reply, newest, 8 << 20));
    for (index.objects) |item| {
        if (m.eq(item.kind, "codemodel") and safeName(item.jsonFile))
            return m.decode(Model, a, try m.read(a, io, reply, item.jsonFile, 128 << 20));
    }
    return error.NoCodeModel;
}
fn fallback(a: A, io: Io, binary: Str) !m.Targets {
    // These manifests are useful before the first File API query. Mark
    // this list as provisional since generators also have synthetic targets.
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    const data = m.read(scratch.allocator(), io, binary, "CMakeFiles/TargetDirectories.txt", 32 << 20) catch return &.{};
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var list: std.ArrayList(m.Target) = .empty;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |line| {
        const file = path.basename(line);
        if (file.len <= 4 or !std.mem.endsWith(u8, file, ".dir")) continue;
        const name = file[0 .. file.len - 4];
        if ((try names.getOrPut(scratch.allocator(), name)).found_existing) continue;
        try list.append(a, .{ .name = try a.dupe(u8, name) });
    }
    m.sort(list.items);
    return list.items;
}
pub fn load(a: A, io: Io, binary: Str, cache: Cache) ![]m.Context {
    if (!path.isAbsolute(cache.source)) return error.InvalidCMakeCache;
    const source = try path.resolveAlloc(a, &.{cache.source});
    const reply = try path.join(a, &.{ binary, ".cmake/api/v1/reply" });
    var base: m.Context = .{
        .kind = .cmake,
        .root = source,
        .title = if (cache.title.len > 0) try a.dupe(u8, cache.title) else path.basename(source),
        .binary = binary,
        .generator = try a.dupe(u8, cache.generator),
        .make_program = try a.dupe(u8, cache.make_program),
        .msvc_compiler = try a.dupe(u8, cache.msvc_compiler),
        .projects = try a.dupe(u8, cache.projects),
        .configured = true,
    };
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    var list: std.ArrayList(m.Context) = .empty;
    var generated: i128 = 0;
    if (readModel(scratch.allocator(), io, reply, &generated)) |model| {
        if (m.samePath(model.paths.build, binary) and m.samePath(model.paths.source, source)) {
            const manifest = try path.join(scratch.allocator(), &.{ source, "CMakeLists.txt" });
            if (Dir.cwd().statFile(io, manifest, .{})) |st| {
                base.stale = generated > 0 and st.mtime.nanoseconds > generated;
            } else |_| {}
            for (model.configurations) |cfg| {
                var ctx = base;
                ctx.config = try a.dupe(u8, if (cfg.name.len != 0) cfg.name else cache.config);
                ctx.profile = if (ctx.config.len == 0) "Default" else ctx.config;
                ctx.reply_dir = reply;
                const targets = try a.alloc(m.Target, cfg.targets.len);
                for (cfg.targets, targets) |target, *t| {
                    t.* = .{
                        .id = try a.dupe(u8, target.id),
                        .name = try a.dupe(u8, target.name),
                        .file = if (safeName(target.jsonFile)) try a.dupe(u8, target.jsonFile) else "",
                        .detail = if (target.projectIndex < cfg.projects.len) try a.dupe(u8, cfg.projects[target.projectIndex].name) else "",
                    };
                }
                // Keep large trees lazy. Small projects get program icons
                // and direct source ownership without waiting for selection.
                if (targets.len <= 128) try describePrograms(a, io, ctx, targets);
                m.sort(targets);
                ctx.targets = targets;
                ctx.targets_complete = true;
                try list.append(a, ctx);
            }
        } else base.problem = "StaleCodeModel";
    } else |err| switch (err) {
        error.FileNotFound, error.NoCodeModel => {},
        else => base.problem = @errorName(err),
    }
    if (list.items.len == 0) {
        base.targets = try fallback(a, io, binary);
        var configs = std.mem.tokenizeScalar(u8, if (cache.configs.len == 0) cache.config else cache.configs, ';');
        while (configs.next()) |name| {
            base.profile = try a.dupe(u8, name);
            base.config = base.profile;
            try list.append(a, base);
        }
        if (list.items.len == 0) {
            base.profile = "Default";
            try list.append(a, base);
        }
    }
    return list.items;
}

/// Created only by the explicit configure action. Never change another
/// IDE's query and never regenerate a user's tree as a side effect of opening.
pub fn query(a: A, io: Io, ctx: m.Context) !void {
    if (ctx.binary.len == 0 or !path.isAbsolute(ctx.binary)) return error.InvalidBuildDirectory;
    const dir = try path.join(a, &.{ ctx.binary, ".cmake/api/v1/query/client-zide" });
    try Dir.cwd().createDirPath(io, dir);
    try Dir.cwd().writeFile(io, .{ .sub_path = try path.join(a, &.{ dir, "codemodel-v2" }), .data = "" });
}

const Object = struct {
    type: Str,
    sources: []const struct { path: Str } = &.{},
    dependencies: []const struct { id: Str } = &.{},
    artifacts: []const struct { path: Str } = &.{},
    backtraceGraph: struct { files: m.Strings = &.{} } = .{},
};
fn object(a: A, io: Io, ctx: m.Context, item: m.Target) !Object {
    if (ctx.reply_dir.len == 0 or !safeName(item.file)) return error.NoCodeModel;
    return m.decode(Object, a, try m.read(a, io, ctx.reply_dir, item.file, 64 << 20));
}
fn describePrograms(a: A, io: Io, ctx: m.Context, targets: []m.Target) !void {
    var temp = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer temp.deinit();
    var budget: usize = 8 << 20;
    for (targets) |*t| {
        if (budget == 0 or !safeName(t.file)) continue;
        _ = temp.reset(.retain_capacity);
        const mem = temp.allocator();
        const bytes = m.read(mem, io, ctx.reply_dir, t.file, @min(1 << 20, budget)) catch continue;
        budget -= bytes.len;
        const obj = m.decode(Object, mem, bytes) catch continue;
        // Identify CTest's dashboard targets by their actual origin. A
        // user-defined target named "Nightly" remains a normal target.
        if (m.eq(obj.type, "UTILITY") and obj.backtraceGraph.files.len > 0) {
            t.auxiliary = @import("../workspace/path.zig").hasSuffix(obj.backtraceGraph.files[0], "Modules/CTestTargets.cmake");
        }
        if (!m.eq(obj.type, "EXECUTABLE") or obj.artifacts.len == 0) continue;
        t.runnable = true;
        const files = try a.alloc(Str, obj.sources.len);
        for (files, obj.sources) |*file, source| file.* = try a.dupe(u8, source.path);
        t.sources = files;
    }
}
pub fn executable(a: A, io: Io, ctx: m.Context, item: m.Target) !Str {
    const o = try object(a, io, ctx, item);
    if (!m.eq(o.type, "EXECUTABLE") or o.artifacts.len == 0) return error.NotExecutableTarget;
    for (o.artifacts) |file| if (std.ascii.eqlIgnoreCase(path.extension(file.path), ".exe"))
        return path.resolveAlloc(a, &.{ ctx.binary, file.path });
    return path.resolveAlloc(a, &.{ ctx.binary, o.artifacts[0].path });
}

/// Build the reverse dependency index on demand. Only one target JSON is
/// live at a time. The returned rows start with direct owners, then consumers.
pub fn related(a: A, io: Io, ctx: m.Context, file: Str) !m.Targets {
    if (ctx.reply_dir.len == 0) return error.NoCodeModel;
    var tmp = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer tmp.deinit();
    const mem = tmp.allocator();
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    var ids: std.StringHashMapUnmanaged(usize) = .empty;
    const n = ctx.targets.len;
    const consumers = try mem.alloc(std.ArrayList(usize), n);
    @memset(consumers, .empty);
    const seen = try mem.alloc(bool, n);
    @memset(seen, false);
    var queue: std.ArrayList(usize) = .empty;
    const kinds = try mem.alloc(Str, n);
    for (ctx.targets, 0..) |t, i| try ids.put(mem, t.id, i);
    const basename = path.basename(file);
    for (ctx.targets, 0..) |t, i| {
        _ = scratch.reset(.retain_capacity);
        const s = scratch.allocator();
        const obj = try object(s, io, ctx, t);
        kinds[i] = try mem.dupe(u8, obj.type);
        for (obj.sources) |src| {
            if (!m.samePath(path.basename(src.path), basename)) continue;
            if (m.samePath(try path.resolveAlloc(s, &.{ ctx.root, src.path }), file)) {
                try queue.append(mem, i);
                seen[i] = true;
                break;
            }
        }
        for (obj.dependencies) |dep| if (ids.get(dep.id)) |other| try consumers[other].append(mem, i);
    }
    const direct = queue.items.len;
    var at: usize = 0;
    var list: std.ArrayList(m.Target) = .empty;
    while (at < queue.items.len) : (at += 1) {
        const i = queue.items[at];
        const t = ctx.targets[i];
        try list.append(a, .{
            .name = try a.dupe(u8, t.name),
            .detail = try std.fmt.allocPrint(a, "{s}{s}", .{ if (at < direct) "● " else "↳ ", kinds[i] }),
            .file = try a.dupe(u8, t.file),
            .runnable = m.eq(kinds[i], "EXECUTABLE"),
        });
        for (consumers[i].items) |j| {
            if (seen[j]) continue;
            seen[j] = true;
            try queue.append(mem, j);
        }
    }
    return list.items;
}

pub fn tests(a: A, bytes: Str) !m.Targets {
    const Manifest = struct {
        tests: []const struct {
            name: Str,
            command: m.Strings = &.{},
            properties: []const struct { name: Str, value: std.json.Value = .null } = &.{},
        },
    };
    var arena = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer arena.deinit();
    const data = try m.decode(Manifest, arena.allocator(), bytes);
    const rows = try a.alloc(m.Target, data.tests.len);
    for (data.tests, rows, 1..) |t, *row, number| {
        const info = try a.create(m.TestInfo);
        info.* = .{ .command = try m.copyStrings(a, t.command) };
        row.* = .{ .name = try a.dupe(u8, t.name), .number = number, .detail = "CTest", .test_info = info };
        for (t.properties) |prop| {
            if (m.eq(prop.name, "WORKING_DIRECTORY") and prop.value == .string) info.cwd = try a.dupe(u8, prop.value.string);
            if (m.eq(prop.name, "ENVIRONMENT") and prop.value == .array) {
                var vars: std.ArrayList(Str) = .empty;
                for (prop.value.array.items) |v| if (v == .string) try vars.append(a, try a.dupe(u8, v.string));
                info.environment = vars.items;
            }
            if (m.eq(prop.name, "DISABLED") and prop.value == .bool) row.disabled = prop.value.bool;
            if (m.eq(prop.name, "LABELS") and prop.value == .array) {
                var labels: std.ArrayList(Str) = .empty;
                for (prop.value.array.items) |v| if (v == .string) try labels.append(a, v.string);
                if (labels.items.len > 0) row.detail = try std.mem.join(a, ", ", labels.items);
            }
        }
    }
    return rows;
}

/// CTest omits command before the executable exists. Recover only a literal
/// absolute .exe path from generated add_test records, never evaluate CMake.
/// After the first build we re-query CTest for the authoritative argv.
const ProgramIndex = std.StringHashMapUnmanaged(Str);

/// Build the index once per generated directory, even when thousands of
/// tests share a binary that has not been built yet.
fn unbuiltPrograms(a: A, data: Str) !ProgramIndex {
    var reader = @import("cmake_source.zig"){ .text = data };
    var index: ProgramIndex = .empty;
    while (reader.next()) |decl| {
        if (decl.kind != .testcase or decl.inputs.len == 0) continue;
        const i: usize = @intFromBool(std.ascii.eqlIgnoreCase(decl.inputs[0], "COMMAND"));
        if (i >= decl.inputs.len) continue;
        const file = decl.inputs[i];
        if (!path.isAbsolute(file) or !std.ascii.endsWithIgnoreCase(file, ".exe") or std.mem.findScalar(u8, file, '$') != null) continue;
        const slot = try index.getOrPut(a, decl.name);
        if (!slot.found_existing) slot.value_ptr.* = file else if (!m.samePath(slot.value_ptr.*, file)) slot.value_ptr.* = "";
    }
    return index;
}

test "generated CTest commands recover names with spaces and reject ambiguous binaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const names = try unbuiltPrograms(arena.allocator(),
        \\add_test([=[simple test]=] "E:/project with spaces/a.exe" "(")
        \\add_test("args()" "E:/b.exe" "more")
        \\add_test(NAME sample COMMAND "E:/c.exe")
        \\add_test(twin "E:/a.exe")
        \\add_test(twin "E:/b.exe")
        \\add_test(unknown "E:/${variable}.exe")
    );
    const t = std.testing;
    try t.expectEqualStrings("E:/project with spaces/a.exe", names.get("simple test").?);
    try t.expectEqualStrings("E:/b.exe", names.get("args()").?);
    try t.expectEqualStrings("E:/c.exe", names.get("sample").?);
    try t.expectEqualStrings("", names.get("twin").?);
    try t.expect(names.get("unknown") == null);
}

/// This runs on the discovery worker. Index CMake artifacts only when a
/// test actually invokes a binary in this tree. Many tests share one binary.
pub fn projectTests(a: A, io: Io, ctx: m.Context, bytes: Str) !m.Targets {
    const rows = try tests(a, bytes);
    if (ctx.reply_dir.len == 0 or rows.len == 0) return rows;
    var temp = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer temp.deinit();
    const mem = temp.allocator();
    var files: std.StringHashMapUnmanaged(ProgramIndex) = .empty;
    var programs: std.StringHashMapUnmanaged(Str) = .empty;
    const keys = try mem.alloc(Str, rows.len);
    for (rows, keys) |row, *key| {
        key.* = "";
        const info = row.test_info.?;
        var program: Str = if (info.command.len != 0) info.command[0] else "";
        if (program.len == 0) {
            for ([_]Str{ info.cwd, ctx.binary }) |dir| {
                if (!m.inside(ctx.binary, dir)) continue;
                const result = try files.getOrPut(mem, dir);
                if (!result.found_existing) {
                    const data = m.read(mem, io, dir, "CTestTestfile.cmake", 16 << 20) catch "";
                    result.value_ptr.* = try unbuiltPrograms(mem, data);
                }
                program = result.value_ptr.get(row.name) orelse continue;
                break;
            }
        }
        if (!std.ascii.endsWithIgnoreCase(program, ".exe") or !m.inside(ctx.binary, program)) continue;
        key.* = try m.normalized(mem, program);
        try programs.put(mem, key.*, "");
    }
    var missing = programs.count();
    if (missing == 0) return rows;
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    // Try conventional target names first. The second pass handles OUTPUT_NAME.
    var stems: std.StringHashMapUnmanaged(void) = .empty;
    var it = programs.keyIterator();
    while (it.next()) |file| try stems.put(mem, path.stem(file.*), {});
    for ([_]bool{ true, false }) |fast| {
        for (ctx.targets) |target| {
            if (missing == 0) break;
            _ = scratch.reset(.retain_capacity);
            const s = scratch.allocator();
            if (stems.contains(try std.ascii.allocLowerString(s, target.name)) != fast) continue;
            const file = executable(s, io, ctx, target) catch continue;
            const owner = programs.getPtr(try m.normalized(s, file)) orelse continue;
            if (owner.*.len > 0) continue;
            owner.* = target.name;
            missing -= 1;
        }
    }
    for (rows, keys) |row, key| if (programs.get(key)) |owner| {
        row.test_info.?.build_target = try a.dupe(u8, owner);
    };
    return rows;
}

test "CTest enumeration keeps duplicate names, labels, disabled flags and test numbers" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const items = try tests(tmp.allocator(),
        \\{"tests":[{"name":"a[0]","properties":[{"name":"LABELS","value":["unit","api"]}]},
        \\{"name":"a[0]","properties":[{"name":"DISABLED","value":true}]}]}
    );
    try std.testing.expectEqual(2, items.len);
    try std.testing.expectEqualStrings("unit, api", items[0].detail);
    try std.testing.expect(items[1].disabled and items[1].number == 2);
}

/// Ninja exposes file targets, aliases and maintenance targets not in the
/// File API's project graph. Retain them independently, including paths.
/// Split from the right because drive letters and target names contain ':'.
pub fn ninja(a: A, bytes: Str) !m.Targets {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidNinjaOutput;
    const data = try a.dupe(u8, bytes);
    const rows = try a.alloc(m.Target, std.mem.countScalar(u8, bytes, '\n') + 1);
    var count: usize = 0;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |line| {
        const sep = std.mem.findLast(u8, line, ": ") orelse continue;
        if (sep == 0) continue;
        rows[count] = .{ .name = line[0..sep], .detail = line[sep + 2 ..] };
        count += 1;
    }
    if (count == 0) return error.NoGeneratorTargets;
    return rows[0..count];
}

test "Ninja includes generator tasks, drive letters and multi-config aliases" {
    var tmp = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer tmp.deinit();
    const list = try ninja(tmp.allocator(), "all: phony\r\nX:/Source tree/test.obj: CXX_COMPILER\nlib:Debug: phony\nclean: CLEAN");
    try std.testing.expectEqual(4, list.len);
    try std.testing.expectEqualStrings("X:/Source tree/test.obj", list[1].name);
    try std.testing.expectEqualStrings("lib:Debug", list[2].name);
    try std.testing.expectEqualStrings("CLEAN", list[3].detail);
}
