//! Reuse clangd's search order and configured headers. A compilation
//! database supplies parse options only. Never run a project build command.
const std = @import("std");
const Api = @import("clang.zig");
const Settings = @import("../../lsp/settings.zig");
const compilation = @import("../../lsp/compilation.zig");
const Language = @import("../../languages/registry.zig").Language;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = std.ArrayList(Str);

pub const Options = struct {
    root: Str,
    file: [:0]const u8,
    language: Language,
    paths: Settings.Values = .{},
};

pub fn collect(a: Allocator, io: std.Io, api: *const Api, options: Options) ![]const [*:0]const u8 {
    var result: Args = .empty;
    try result.appendSlice(a, &.{ "-x", if (options.language == .c) "c" else "c++", if (options.language == .c) "-std=c17" else "-std=c++20", "-fsyntax-only", "-w", "-fno-modules", "-ferror-limit=10" });
    const dirs = try compilation.searchDirs(a, io, options.root);
    for (dirs) |dir| {
        const path = try std.fs.path.join(a, &.{ dir, "compile_commands.json" });
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        if (stat.kind != .file or stat.size > 512 * 1024 * 1024) continue;
        if (try databaseFlags(a, api, options.file, dir, &result)) break;
    } else {
        var raw: Args = .empty;
        try compilation.addFlags(a, io, options.root, &raw);
        try filter(a, options.root, raw.items, &result);
    }
    try compilation.includeFlags(a, &options.paths, options.language, false, &result);
    const argv = try a.alloc([*:0]const u8, result.items.len);
    for (result.items, argv) |arg, *ptr| ptr.* = try a.dupeSentinel(u8, arg, 0);
    return argv;
}

fn databaseFlags(a: Allocator, api: *const Api, file: [:0]const u8, folder: Str, result: *Args) !bool {
    var code: c_uint = 0;
    const db = api.CompilationDatabase_fromDirectory(try a.dupeSentinel(u8, folder, 0), &code) orelse return false;
    defer api.CompilationDatabase_dispose(db);
    const commands = api.CompilationDatabase_getCompileCommands(db, file) orelse return false;
    defer api.CompileCommands_dispose(commands);
    if (api.CompileCommands_getSize(commands) == 0) return false;
    const cmd = api.CompileCommands_getCommand(commands, 0) orelse return false;
    const n = api.CompileCommand_getNumArgs(cmd);
    if (n < 2 or n > 8192) return false;
    const dir = try api.copy(a, api.CompileCommand_getDirectory(cmd));
    const flags = try a.alloc(Str, n - 1);
    for (flags, 1..) |*flag, index| flag.* = try api.copy(a, api.CompileCommand_getArg(cmd, @intCast(index)));
    try filter(a, dir, flags, result);
    return true;
}

fn filter(a: Allocator, dir: Str, flags: []const Str, out: *Args) !void {
    const prefixes = [_]struct { key: Str, option: Str }{
        .{ .key = "-isystem", .option = "-isystem" },    .{ .key = "-imsvc", .option = "-isystem" },
        .{ .key = "/external:I", .option = "-isystem" }, .{ .key = "-iquote", .option = "-iquote" },
        .{ .key = "-I", .option = "-I" },                .{ .key = "/I", .option = "-I" },
        .{ .key = "/FI", .option = "-include" },         .{ .key = "-include", .option = "-include" },
    };
    var i: usize = 0;
    next: while (i < flags.len) : (i += 1) {
        const arg = flags[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "-Xclang") or std.mem.eql(u8, arg, "-o")) {
            i += 1;
            continue;
        }
        if (arg.len < 2 or std.mem.findAny(u8, arg, "\x00\r\n") != null) continue;
        for (prefixes) |p| {
            if (!std.mem.startsWith(u8, arg, p.key)) continue;
            if (std.mem.eql(u8, p.key, "-include") and p.key.len != arg.len) continue;
            var value = arg[p.key.len..];
            if (value.len == 0) {
                i += 1;
                if (i >= flags.len) break :next;
                value = flags[i];
            }
            if (value.len == 0 or std.mem.startsWith(u8, value, "\\\\") or std.mem.startsWith(u8, value, "//")) continue :next;
            const path = try std.fs.path.resolveAlloc(a, &.{ dir, value });
            try out.appendSlice(a, &.{ p.option, path });
            continue :next;
        }
        if ((arg[0] == '-' or arg[0] == '/') and (arg[1] == 'D' or arg[1] == 'U')) {
            var value = arg[2..];
            if (value.len == 0) {
                i += 1;
                if (i >= flags.len) break;
                value = flags[i];
            }
            try out.append(a, try std.fmt.allocPrint(a, "-{c}{s}", .{ arg[1], value }));
        } else if (std.mem.eql(u8, arg, "-target") or std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= flags.len) break;
            try out.append(a, try std.mem.concat(a, u8, &.{ "--target=", flags[i] }));
        } else if (std.mem.startsWith(u8, arg, "/std:") or std.mem.startsWith(u8, arg, "-std:")) {
            const std_arg = if (std.mem.eql(u8, arg[5..], "c++latest")) "c++2c" else arg[5..];
            try out.append(a, try std.mem.concat(a, u8, &.{ "-std=", std_arg }));
        } else if (std.mem.startsWith(u8, arg, "/Zp") and arg.len > 3) {
            try out.append(a, try std.mem.concat(a, u8, &.{ "-fpack-struct=", arg[3..] }));
        } else {
            for ([_]Str{ "-std=", "--target=", "-fpack-struct=", "-mabi=", "-march=", "-mcpu=", "-stdlib=", "-fms-compatibility-version=", "--sysroot=" }) |opt| {
                if (std.mem.startsWith(u8, arg, opt)) {
                    try out.append(a, arg);
                    continue :next;
                }
            }
            for ([_]Str{ "-m32", "-m64", "-mms-bitfields", "-mno-ms-bitfields", "-fshort-wchar", "-fshort-enums", "-fpack-struct", "-fno-rtti", "-fms-extensions", "-fms-compatibility", "-mavx", "-mavx2", "-mavx512f", "-fno-exceptions" }) |opt| {
                if (std.mem.eql(u8, arg, opt)) try out.append(a, opt);
            }
        }
    }
}

test "only compiler type and include options survive a database command" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: Args = .empty;
    try filter(arena.allocator(), "E:/project/pkg", &.{ "/std:c++20", "/Iinc", "-D", "K=3", "-Xclang", "-load", "fake.dll", "@args", "-m32", "-o", "test.obj", "/Zp2" }, &out);
    try t.expectEqual(6, out.items.len);
    try t.expectEqualStrings("-std=c++20", out.items[0]);
    try t.expect(@import("../../workspace/path.zig").equal(out.items[2], "E:/project/pkg/inc"));
    try t.expectEqualStrings("-DK=3", out.items[3]);
    try t.expectEqualStrings("-m32", out.items[4]);
    try t.expectEqualStrings("-fpack-struct=2", out.items[5]);
}
