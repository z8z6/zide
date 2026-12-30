//! Find real compiler commands when available. Otherwise give clangd an
//! analysis-only database so it can index unopened translation units. This
//! module never runs CMake, a compiler, a build script or a shell.
const std = @import("std");
const Atomic = @import("../storage/atomic.zig");
const path = std.fs.path;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Language = @import("../languages/registry.zig").Language;
const Settings = @import("settings.zig");
const filter = @import("../workspace/filter.zig");
pub const Options = struct {
    root: []const u8,
    explicit: ?[]const u8 = null,
    paths: Settings.Values = .{},
    env: ?*const std.process.Environ.Map = null,
    cancel: ?*const std.Io.Event = null,
};

pub const projectMember = @import("../workspace/path.zig").descendant;

/// The build folder of a monorepo can contain unrelated projects. Preserve
/// each original command (including arguments arrays), omitting sibling roots.
fn subset(a: Allocator, root: []const u8, bytes: []const u8) !?[]const u8 {
    var scan = std.json.Scanner.initCompleteInput(a, bytes);
    defer scan.deinit();
    if (try scan.next() != .array_begin) return error.InvalidCompilationDatabase;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len);
    try out.append(a, '[');
    while (try scan.peekNextTokenType() != .array_end) {
        const from = scan.cursor;
        try scan.skipValue();
        const raw = std.mem.trimStart(u8, bytes[from..scan.cursor], " \n\r\t,");
        const spec = try std.json.parseFromSliceLeaky(struct { file: []const u8, directory: []const u8 }, a, raw, .{ .ignore_unknown_fields = true });
        const file = if (path.isAbsolute(spec.file)) spec.file else try path.resolveAlloc(a, &.{ spec.directory, spec.file });
        if (!projectMember(root, file)) continue;
        const lang = Language.detect(file);
        if (lang.server() != .clangd) continue;
        if (out.items.len > 1) try out.append(a, ',');
        try out.appendSlice(a, raw);
    }
    _ = try scan.next();
    if (try scan.next() != .end_of_document) return error.InvalidCompilationDatabase;
    if (out.items.len == 1) return null;
    try out.append(a, ']');
    return out.items;
}

fn writeChanged(io: std.Io, a: Allocator, dst: []const u8, bytes: []const u8) !void {
    const cwd = Dir.cwd();
    if (cwd.readFileAlloc(io, dst, a, .limited(bytes.len))) |old| {
        if (std.mem.eql(u8, old, bytes)) return;
    } else |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => {},
        else => return err,
    }
    try Atomic.replace(io, dst, bytes, .{ .sync = false });
}

fn hasFlags(p: *const Settings.Values) bool {
    return p.c_includes.len + p.c_system.len + p.cpp_includes.len + p.cpp_system.len != 0;
}

pub fn includeFlags(a: Allocator, p: *const Settings.Values, lang: Language, msvc: bool, args: *std.ArrayList([]const u8)) !void {
    const includes = if (lang == .c) p.c_includes else p.cpp_includes;
    const system = if (lang == .c) p.c_system else p.cpp_system;
    for (includes) |dir| try args.append(a, try std.mem.concat(a, u8, &.{ "-I", dir }));
    for (system) |dir| try args.append(a, try std.mem.concat(a, u8, &.{ if (msvc) "-imsvc" else "-isystem", dir }));
}
const msvcDriver = @import("../build/msvc.zig").isDriver;

/// Add paths to the *mirror* only. Both formats from the compilation database
/// specification are common, even within one workspace. Parse one row at a
/// time and release its temporary allocations before advancing to the next.
fn withPaths(a: Allocator, opts: Options, bytes: []const u8) ![]const u8 {
    if (!hasFlags(&opts.paths)) return bytes;
    var input = std.json.Scanner.initCompleteInput(a, bytes);
    defer input.deinit();
    if (try input.next() != .array_begin) return error.InvalidCompilationDatabase;
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('[');
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    var comma = false;
    while (try input.peekNextTokenType() != .array_end) {
        if (opts.cancel) |stop| if (stop.isSet()) return error.Canceled;
        _ = scratch.reset(.retain_capacity);
        const tmp = scratch.allocator();
        const from = input.cursor;
        try input.skipValue();
        const raw = std.mem.trimStart(u8, bytes[from..input.cursor], " ,\t\r\n");
        var record = try std.json.parseFromSliceLeaky(std.json.Value, tmp, raw, .{});
        if (record != .object) return error.InvalidCompilationDatabase;
        const f = record.object.get("file") orelse return error.InvalidCompilationDatabase;
        if (f != .string) return error.InvalidCompilationDatabase;
        if (comma) try w.writeByte(',');
        comma = true;
        const lang = Language.detect(f.string);
        if (lang.server() == .clangd) {
            var flags: std.ArrayList([]const u8) = .empty;
            if (record.object.getPtr("arguments")) |list| {
                if (list.* != .array or list.array.items.len == 0 or list.array.items[0] != .string) return error.InvalidCompilationDatabase;
                try includeFlags(tmp, &opts.paths, lang, msvcDriver(list.array.items[0].string), &flags);
                var at = list.array.items.len;
                for (list.array.items, 0..) |item, i| {
                    if (item == .string and (std.mem.eql(u8, item.string, "--") or std.ascii.eqlIgnoreCase(item.string, "/link"))) {
                        at = i;
                        break;
                    }
                }
                for (flags.items, 0..) |flag, i| try list.array.insert(at + i, .{ .string = flag });
            } else if (record.object.getPtr("command")) |cmd| {
                if (cmd.* != .string) return error.InvalidCompilationDatabase;
                const s = std.mem.trimStart(u8, cmd.string, " \t");
                if (s.len == 0) return error.InvalidCompilationDatabase;
                const quoted = s[0] == '"';
                const first: usize = if (quoted) 1 else 0;
                const end = (if (quoted) std.mem.findScalar(u8, s[1..], '"') else std.mem.findAny(u8, s, " \t")) orelse s.len - first;
                try includeFlags(tmp, &opts.paths, lang, msvcDriver(s[first..][0..end]), &flags);
                // Flags are data for clangd. No shell ever runs this string.
                var command: std.Io.Writer.Allocating = .init(tmp);
                const cut = std.mem.find(u8, s, " -- ") orelse std.mem.find(u8, s, " /link ") orelse s.len;
                try command.writer.writeAll(s[0..cut]);
                for (flags.items) |flag| {
                    const normalized = try tmp.dupe(u8, flag);
                    std.mem.replaceScalar(u8, normalized, '\\', '/');
                    try command.writer.print(" \"{s}\"", .{normalized});
                }
                try command.writer.writeAll(s[cut..]);
                cmd.* = .{ .string = command.written() };
            } else return error.InvalidCompilationDatabase;
        }
        try std.json.Stringify.value(record, .{}, w);
    }
    _ = try input.next();
    if (try input.next() != .end_of_document) return error.InvalidCompilationDatabase;
    try w.writeByte(']');
    return out.written();
}

/// Common lookup order for the language server and record layout reader.
pub fn searchDirs(a: Allocator, io: std.Io, root: []const u8) ![6][]const u8 {
    const variants = try @import("../build/directories.zig").searchOrder(a, io, root);
    // Keep the shared parent database last. It needs filtering by root.
    return .{ root, variants[0], variants[1], try path.join(a, &.{ root, "build" }), try path.join(a, &.{ root, ".zide" }), try path.resolveAlloc(a, &.{ root, "..", "build" }) };
}

/// Mirror the database, never write a .cache folder in somebody else's build.
/// A cache key avoids parsing a potentially very large database at warm start.
pub fn prepare(a: Allocator, io: std.Io, opts: Options, cache: []const u8) !?[]const u8 {
    const cwd = Dir.cwd();
    const explicit = opts.explicit;
    const dirs = try searchDirs(a, io, opts.root);
    const target = try path.join(a, &.{ cache, "compile_commands.json" });
    const stamp = try path.join(a, &.{ cache, "source.key" });
    for (dirs, 0..) |directory, i| {
        if (explicit != null and i != 0) break;
        const dir = if (explicit) |chosen| chosen else directory;
        const source = try path.join(a, &.{ dir, "compile_commands.json" });
        const info = cwd.statFile(io, source, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (std.ascii.eqlIgnoreCase(source, target)) return source;
        const base_key = try std.fmt.allocPrint(a, "v2\n{s}\n{s}\n{d}\n{d}", .{ opts.root, source, info.size, info.mtime.nanoseconds });
        const key = if (hasFlags(&opts.paths)) try std.fmt.allocPrint(a, "{s}\n{x}", .{ base_key, std.hash.Wyhash.hash(0, try std.json.Stringify.valueAlloc(a, opts.paths, .{})) }) else base_key;
        if (cwd.readFileAlloc(io, stamp, a, .limited(65536))) |last| {
            if (std.mem.eql(u8, last, key) and (if (cwd.statFile(io, target, .{})) |existing| existing.kind == .file else |_| false)) return source;
        } else |_| {}
        const raw = try cwd.readFileAlloc(io, source, a, .limited(512 * 1024 * 1024));
        const data = if (i == dirs.len - 1) (try subset(a, opts.root, raw) orelse continue) else raw;
        try writeChanged(io, a, target, try withPaths(a, opts, data));
        try writeChanged(io, a, stamp, key);
        return source;
    }
    if (explicit != null) return error.CompilationDatabaseNotFound;
    // Visual Studio and existing Ninja trees may expose the CMake File API
    // without exporting compile_commands.json. Never configure on open.
    for (dirs[1..4]) |dir| {
        const data = @import("cmake_database.zig").generate(a, io, opts, dir) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => continue,
        };
        if (data) |bytes| {
            try writeChanged(io, a, stamp, "cmake-file-api");
            try writeChanged(io, a, target, bytes);
            return target;
        }
    }
    try writeChanged(io, a, stamp, "inferred");
    try infer(a, io, opts, target);
    return target;
}

pub fn addFlags(a: Allocator, io: std.Io, root: []const u8, args: *std.ArrayList([]const u8)) !void {
    const file = try path.join(a, &.{ root, "compile_flags.txt" });
    const flags = Dir.cwd().readFileAlloc(io, file, a, .limited(512 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    // compile_flags.txt is one argument per line, not a shell command.
    var lines = std.mem.tokenizeAny(u8, std.mem.trimStart(u8, flags, "\xef\xbb\xbf"), "\r\n");
    while (lines.next()) |line| {
        const value = std.mem.trim(u8, line, " \t");
        if (value.len != 0) try args.append(a, value);
    }
    for ([_][]const u8{ ".", "include", "src", "inc" }) |dir| {
        const inc = try path.resolveAlloc(a, &.{ root, dir });
        const info = Dir.cwd().statFile(io, inc, .{}) catch continue;
        if (info.kind == .directory) try args.append(a, try std.mem.concat(a, u8, &.{ "-I", inc }));
    }
}

fn infer(a: Allocator, io: std.Io, opts: Options, target: []const u8) !void {
    const dir = try Dir.cwd().openDir(io, opts.root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walkSelectively(a);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    var headers: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (opts.cancel) |stop| if (stop.isSet()) return error.Canceled;
        const name = entry.basename;
        if (name.len == 0 or name[0] == '.' or !std.unicode.utf8ValidateSlice(name)) continue;
        if (entry.kind == .directory) {
            if (filter.ignoredFolder(name) or std.ascii.eqlIgnoreCase(name, "CMakeFiles") or std.ascii.eqlIgnoreCase(name, "build") or walker.stack.items.len > 96) continue;
            if (std.ascii.eqlIgnoreCase(name, "lsp") and (if (entry.dir.statFile(io, "lsp/.zide-tools", .{})) |_| true else |_| false)) continue;
            walker.enter(io, entry) catch |err| if (err == error.OutOfMemory) return err;
            continue;
        }
        if (entry.kind != .file) continue;
        const lang = Language.detect(name);
        if (lang.server() != .clangd) continue;
        const dst = if (Language.isHeader(name)) &headers else &files;
        try dst.append(a, try path.join(a, &.{ opts.root, entry.path }));
    }
    var args: std.ArrayList([]const u8) = .empty;
    try args.append(a, Settings.first(opts.paths.cpp_compiler) orelse "clang++");
    try addFlags(a, io, opts.root, &args);
    var c_args = try args.clone(a);
    c_args.items[0] = Settings.first(opts.paths.c_compiler) orelse "clang";
    try includeFlags(a, &opts.paths, .c, msvcDriver(c_args.items[0]), &c_args);
    try includeFlags(a, &opts.paths, .cpp, msvcDriver(args.items[0]), &args);
    // A new CMake project can be opened before its first configure. Keep
    // conventional public headers reachable without executing a build.
    const flags = if (dir.statFile(io, "compile_flags.txt", .{})) |_| true else |_| false;
    const Hints = @import("cmake_flags.zig");
    const hints: Hints = if (flags) .{} else try Hints.read(a, io, dir, opts.root);
    // Without build commands, translated Zig headers should see the same SDK
    // as @cImport. Never override a project's explicit flags or compiler.
    if (opts.env) |env| {
        const zig_project = if (dir.statFile(io, "build.zig", .{})) |info| info.kind == .file else |_| false;
        if (zig_project and !flags) {
            for (try @import("header_search.zig").sdkDirectories(a, &opts.paths, env)) |include| {
                const info = Dir.cwd().statFile(io, include, .{}) catch continue;
                if (info.kind != .directory) continue;
                const flag = try std.mem.concat(a, u8, &.{ "-isystem", include });
                if (opts.paths.c_compiler.len == 0 and opts.paths.c_system.len == 0) try c_args.append(a, flag);
                if (opts.paths.cpp_compiler.len == 0 and opts.paths.cpp_system.len == 0) try args.append(a, flag);
            }
        }
    }
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('[');
    const units = if (files.items.len != 0) files.items else headers.items;
    for (units, 0..) |file, i| {
        if (opts.cancel) |stop| if (stop.isSet()) return error.Canceled;
        if (i != 0) try w.writeByte(',');
        const is_c = Language.detect(file) == .c;
        const cmd = if (is_c) &c_args else &args;
        const base = cmd.items.len;
        defer cmd.shrinkRetainingCapacity(base);
        try hints.append(a, file, cmd, is_c, msvcDriver(cmd.items[0]));
        try cmd.append(a, file);
        try std.json.Stringify.value(.{ .directory = opts.root, .file = file, .arguments = cmd.items }, .{}, w);
    }
    try w.writeByte(']');
    try writeChanged(io, a, target, out.written());
}

test "unconfigured CMake targets use their own literal headers and macros" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "one.cpp", "two.cpp" }) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "CMakeLists.txt", .data =
        \\project(one)
        \\set(CMAKE_CXX_STANDARD 17)
        \\add_executable(${PROJECT_NAME} one.cpp)
        \\add_executable(two two.cpp)
        \\if(UNKNOWN)
        \\add_compile_definitions(UNKNOWN_DEFINE)
        \\endif()
        \\target_include_directories(one PRIVATE ${PROJECT_SOURCE_DIR}/vendor)
        \\target_compile_definitions(one PRIVATE ONE=1)
        \\target_compile_features(one PRIVATE cxx_std_20)
    });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const target = try path.join(a, &.{ root, "result.json" });
    try infer(a, t.io, .{ .root = root }, target);
    const raw = try tmp.dir.readFileAlloc(t.io, "result.json", a, .limited(8192));
    const data = try std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{});
    try t.expectEqual(2, data.array.items.len);
    for (data.array.items) |row| {
        const first = std.mem.endsWith(u8, row.object.get("file").?.string, "one.cpp");
        const bytes = try std.json.Stringify.valueAlloc(a, row.object.get("arguments").?, .{});
        for ([_][]const u8{ "vendor", "-DONE=1", "-std=c++20" }) |flag| try t.expectEqual(first, std.mem.find(u8, bytes, flag) != null);
        try t.expect(std.mem.find(u8, bytes, "UNKNOWN_DEFINE") == null);
        try t.expectEqual(!first, std.mem.find(u8, bytes, "-std=c++17") != null);
    }
}

test "CMake File API restores target-specific definitions and include directories without building" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reply = "build-debug/.cmake/api/v1/reply/";
    try tmp.dir.createDirPath(t.io, reply);
    try tmp.dir.createDirPath(t.io, "mirror");
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const bin = try tmp.dir.realPathFileAlloc(t.io, "build-debug", a);
    const mirror = try tmp.dir.realPathFileAlloc(t.io, "mirror", a);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "build-debug/CMakeCache.txt", .data = try std.fmt.allocPrint(a, "CMAKE_HOME_DIRECTORY:INTERNAL={s}\nCMAKE_CXX_COMPILER:FILEPATH=cl.exe\n", .{root}) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = reply ++ "index-1.json", .data =
        \\{"objects":[{"kind":"codemodel","jsonFile":"model.json"}]}
    });
    try tmp.dir.writeFile(t.io, .{ .sub_path = reply ++ "model.json", .data = try std.json.Stringify.valueAlloc(a, .{
        .paths = .{ .source = root, .build = bin },
        .configurations = .{.{ .name = "Debug", .targets = .{.{ .id = "app", .name = "app", .jsonFile = "target.json" }} }},
    }, .{}) });
    try tmp.dir.writeFile(t.io, .{ .sub_path = reply ++ "target.json", .data =
        \\{"compileGroups":[{"language":"CXX","defines":[{"define":"FEATURE=1"}],"includes":[{"path":"X:/public headers"}],"compileCommandFragments":[{"fragment":"/std:c++20 /EHsc"}]},{"language":"C"}],
        \\"sources":[{"path":"src/main.cpp","compileGroupIndex":0},{"path":"other.c","compileGroupIndex":1},{"path":"hdr.h"}]}
    });
    _ = try prepare(a, t.io, .{ .root = root }, mirror);
    const bytes = try tmp.dir.readFileAlloc(t.io, "mirror/compile_commands.json", a, .limited(8192));
    const records = try std.json.parseFromSliceLeaky([]const struct { arguments: []const []const u8 }, a, bytes, .{ .ignore_unknown_fields = true });
    try t.expectEqual(2, records.len);
    try t.expectEqualStrings("cl.exe", records[0].arguments[0]);
    try t.expectEqualStrings("/std:c++20", records[0].arguments[1]);
    try t.expectEqualStrings("-DFEATURE=1", records[0].arguments[3]);
    try t.expectEqualStrings("-IX:/public headers", records[0].arguments[4]);
    try t.expectEqual(2, records[1].arguments.len);
}

test "a managed CMake build exposes its real compiler flags in default and custom directories" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const mirror = try path.join(a, &.{ root, "mirror" });
    const managed = "build-debug/compile_commands.json";
    const custom = "native debug/compile_commands.json";
    for ([_][]const u8{ "mirror", ".zide", "build-debug", "native debug" }) |dir| try tmp.dir.createDirPath(t.io, dir);
    for ([_][]const u8{ managed, custom }) |name| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data =
            \\[{"file":"main.cpp","command":"cl.exe /std:c++17 main.cpp"}]
        });
    }
    try t.expectEqualStrings(try path.resolveAlloc(a, &.{ root, managed }), (try prepare(a, t.io, .{ .root = root }, mirror)).?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = ".zide/build.json", .data = try std.json.Stringify.valueAlloc(a, .{
        .directories = .{.{ .root = root, .config = "Debug", .path = "native debug" }},
    }, .{}) });
    try t.expectEqualStrings(try path.resolveAlloc(a, &.{ root, custom }), (try prepare(a, t.io, .{ .root = root }, mirror)).?);
}

test "shared CMake database preserves matching commands and excludes similar prefixes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db =
        \\[
        \\  {"directory":"E:/build","file":"E:/src/llvm/lib/A.cpp","arguments":["cl","-DTEST=a,b"]},
        \\  {"file":"E:/src/llvm-other/foo.cpp","directory":"E:/build","command":"cl foo.cpp"},
        \\  {"file":"E:/src/llvm/version.rc","directory":"E:/build","command":"rc version.rc"},
        \\  {"file":"../src/LLVM/B.cpp","directory":"E:/build","command":"cl \"B.cpp\""}
        \\]
    ;
    const data = (try subset(a, "e:\\src\\llvm", db)).?;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    try t.expectEqual(2, parsed.array.items.len);
    try t.expectEqualStrings("-DTEST=a,b", parsed.array.items[0].object.get("arguments").?.array.items[1].string);
    try t.expect(try subset(a, "E:\\outside", db) == null);
}

test "extra headers respect language, compiler mode, command terminators and spaces" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db =
        \\[
        \\{"file":"a.c","arguments":["clang","--","a.c"]},
        \\{"file":"b.C","command":"\"C:/Tool Chain/cl.exe\" b.C /link /debug"},
        \\{"file":"c.cpp","arguments":["clang++","c.cpp"]}]
    ;
    const data = try withPaths(a, .{ .root = "E:/src", .paths = .{ .c_includes = &.{"E:/C"}, .cpp_system = &.{"E:/C++ Headers"} } }, db);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, data, .{});
    const rows = parsed.array.items;
    try t.expectEqualStrings("-IE:/C", rows[0].object.get("arguments").?.array.items[1].string);
    try t.expectEqualStrings("\"C:/Tool Chain/cl.exe\" b.C \"-imsvcE:/C++ Headers\" /link /debug", rows[1].object.get("command").?.string);
    try t.expectEqualStrings("-isystemE:/C++ Headers", rows[2].object.get("arguments").?.array.items[2].string);
}

test "inferred C and C++ commands honor independent compiler modes without overriding a real database" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const mirror = try path.join(a, &.{ root, ".mirror" });
    try tmp.dir.createDirPath(t.io, ".mirror");
    for ([_][]const u8{ "main.c", "lib.cpp" }) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    const opts: Options = .{ .root = root, .paths = .{
        .c_compiler = &.{"E:/compiler/clang.exe"},
        .cpp_compiler = &.{"E:/MSVC/bin/cl.exe"},
        .c_system = &.{"E:/C headers"},
        .cpp_system = &.{"E:/C++ headers"},
    } };
    const target = try path.join(a, &.{ mirror, "compile_commands.json" });
    try infer(a, t.io, opts, target);
    const bytes = try Dir.cwd().readFileAlloc(t.io, target, a, .limited(32 * 1024));
    const generated = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    try t.expectEqual(2, generated.array.items.len);
    for (generated.array.items) |row| {
        const is_c = Language.detect(row.object.get("file").?.string) == .c;
        const args = row.object.get("arguments").?.array.items;
        try t.expectEqualStrings(if (is_c) opts.paths.c_compiler[0] else opts.paths.cpp_compiler[0], args[0].string);
        try t.expectEqualStrings(if (is_c) "-isystemE:/C headers" else "-imsvcE:/C++ headers", args[args.len - 2].string);
    }
    const db =
        \\[{"file":"lib.cpp","arguments":["project-compiler","lib.cpp"]}]
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "compile_commands.json", .data = db });
    _ = try prepare(a, t.io, opts, mirror);
    const updated = try Dir.cwd().readFileAlloc(t.io, target, a, .limited(32 * 1024));
    try t.expect(std.mem.find(u8, updated, "project-compiler") != null);
    try t.expect(std.mem.find(u8, updated, "-isystemE:/C++ headers") != null);
    try t.expectEqualStrings(db, try tmp.dir.readFileAlloc(t.io, "compile_commands.json", a, .limited(4096)));
}

test "inferred Zig header commands use matching SDKs while explicit flags and databases win" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "project", "mirror", "lib/libc/include/any-windows-any", "sdk/Include" }) |dir|
        try tmp.dir.createDirPath(t.io, dir);
    for ([_][]const u8{ "project/build.zig", "project/win.h" }) |file|
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    const root = try tmp.dir.realPathFileAlloc(t.io, "project", a);
    const mirror = try tmp.dir.realPathFileAlloc(t.io, "mirror", a);
    const lib = try tmp.dir.realPathFileAlloc(t.io, "lib", a);
    var env: std.process.Environ.Map = .init(a);
    defer env.deinit();
    try env.put("VULKAN_SDK", try tmp.dir.realPathFileAlloc(t.io, "sdk", a));
    const opts: Options = .{ .root = root, .paths = .{ .zig_lib = &.{lib} }, .env = &env };
    const target = "mirror/compile_commands.json";
    _ = try prepare(a, t.io, opts, mirror);
    const inferred = try tmp.dir.readFileAlloc(t.io, target, a, .limited(8192));
    try t.expect(std.mem.find(u8, inferred, "lib/libc/include/any-windows-any") != null);
    try t.expect(std.mem.find(u8, inferred, "sdk/Include") != null);

    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/compile_flags.txt", .data = "-DLOCAL\n" });
    _ = try prepare(a, t.io, opts, mirror);
    const flags = try tmp.dir.readFileAlloc(t.io, target, a, .limited(8192));
    try t.expect(std.mem.find(u8, flags, "-DLOCAL") != null);
    try t.expect(std.mem.find(u8, flags, "-isystem") == null);

    const db =
        \\[{"file":"win.h","arguments":["project-compiler","win.h"]}]
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "project/compile_commands.json", .data = db });
    try t.expect(try prepare(a, t.io, opts, mirror) != null);
    try t.expectEqualStrings(db, try tmp.dir.readFileAlloc(t.io, target, a, .limited(8192)));
}
