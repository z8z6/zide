//! Convert CMake codemodel-v2 compile groups to clangd commands. A target's
//! private options must not leak into unrelated files in the same workspace.
const std = @import("std");
const cmake = @import("../build/cmake.zig");
const m = @import("../build/model.zig");
const msvc = @import("../build/msvc.zig");
const compilation = @import("compilation.zig");
const settings = @import("settings.zig");
const path = std.fs.path;
const Str = m.Str;
const A = m.Allocator;

const Group = struct {
    language: Str,
    compileCommandFragments: []const struct { fragment: Str } = &.{},
    defines: []const struct { define: Str } = &.{},
    includes: []const struct { path: Str, isSystem: bool = false } = &.{},

    fn arguments(self: Group, a: A, opts: compilation.Options, cache: cmake.Cache) ![]Str {
        const c = m.eq(self.language, "C");
        const compiler = if (c) cache.c_compiler else cache.cpp_compiler;
        const fallback = if (c) settings.first(opts.paths.c_compiler) orelse "clang" else settings.first(opts.paths.cpp_compiler) orelse "clang++";
        const driver = if (compiler.len == 0) fallback else compiler;
        const cl = msvc.isDriver(driver);
        var args: std.ArrayList(Str) = .empty;
        try args.append(a, driver);
        for (self.compileCommandFragments) |part| try args.appendSlice(a, try m.split(a, part.fragment));
        for (self.defines) |def| try args.append(a, try std.mem.concat(a, u8, &.{ "-D", def.define }));
        for (self.includes) |include| {
            const flag: Str = if (!include.isSystem) "-I" else if (cl) "-imsvc" else "-isystem";
            try args.append(a, try std.mem.concat(a, u8, &.{ flag, include.path }));
        }
        try compilation.includeFlags(a, &opts.paths, if (c) .c else .cpp, cl, &args);
        try args.append(a, "");
        return args.items;
    }
};

const Target = struct {
    paths: struct { build: Str = "." } = .{},
    compileGroups: []const Group = &.{},
    sources: []const struct { path: Str, compileGroupIndex: ?usize = null } = &.{},
};

pub fn generate(a: A, io: std.Io, opts: compilation.Options, binary: Str) !?Str {
    const cache = cmake.Cache.parse(try m.read(a, io, binary, "CMakeCache.txt", 8 << 20));
    if (!path.isAbsolute(cache.source)) return null;
    const reply = try path.join(a, &.{ binary, ".cmake/api/v1/reply" });
    var stamp: i128 = 0;
    const model = try cmake.readModel(a, io, reply, &stamp);
    if (model.configurations.len == 0 or !m.samePath(model.paths.build, binary) or !m.samePath(model.paths.source, cache.source)) return null;
    const context = @import("../workspace/path.zig");
    if (!context.contains(opts.root, cache.source) and !context.contains(cache.source, opts.root)) return null;
    const config = for (model.configurations) |cfg| {
        if (std.ascii.eqlIgnoreCase(cfg.name, if (cache.config.len != 0) cache.config else "Debug")) break cfg;
    } else model.configurations[0];
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeByte('[');
    var written = false;
    var scratch = std.heap.ArenaAllocator.init(@import("zide_ui").Memory.temporary());
    defer scratch.deinit();
    for (config.targets) |target| {
        if (opts.cancel) |event| if (event.isSet()) return error.Canceled;
        if (!cmake.safeName(target.jsonFile)) continue;
        _ = scratch.reset(.retain_capacity);
        const tmp = scratch.allocator();
        const data = try m.decode(Target, tmp, try m.read(tmp, io, reply, target.jsonFile, 64 << 20));
        if (data.compileGroups.len == 0) continue;
        const directory = try path.resolveAlloc(tmp, &.{ binary, data.paths.build });
        const groups = try tmp.alloc([]Str, data.compileGroups.len);
        for (data.compileGroups, groups) |group, *args| {
            args.* = if (m.eq(group.language, "C") or m.eq(group.language, "CXX")) try group.arguments(tmp, opts, cache) else &.{};
        }
        for (data.sources) |src| {
            const i = src.compileGroupIndex orelse continue;
            if (i >= groups.len or groups[i].len == 0) continue;
            const file = try path.resolveAlloc(tmp, &.{ cache.source, src.path });
            if (!compilation.projectMember(opts.root, file)) continue;
            const args = groups[i];
            args[args.len - 1] = file;
            if (written) try w.writeByte(',');
            try std.json.Stringify.value(.{ .directory = directory, .file = file, .arguments = args }, .{}, w);
            written = true;
        }
    }
    try w.writeByte(']');
    return if (written) out.written() else null;
}
