//! stdin to stdout filters, launched by absolute executable path. Split
//! Windows arguments before substituting paths so quoting in a file name or
//! config value cannot add an extra flag. There is no implicit shell.
const std = @import("std");
const Settings = @import("settings.zig");
const api = @import("win").api;
const Io = std.Io;
const Allocator = std.mem.Allocator;

fn expand(a: Allocator, arg: []const u8, config: Settings.Config, file: []const u8, root: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < arg.len) {
        if (arg[i] == '{') {
            const end = std.mem.findScalarPos(u8, arg, i + 1, '}') orelse {
                try result.appendSlice(a, arg[i..]);
                break;
            };
            const field = arg[i + 1 .. end];
            const value = if (std.mem.eql(u8, field, "file"))
                file
            else if (std.mem.eql(u8, field, "filename"))
                std.fs.path.basename(file)
            else if (std.mem.eql(u8, field, "root"))
                root
            else if (std.mem.eql(u8, field, "config"))
                if (config.config_file.len != 0) config.config_file else return error.MissingFormatterConfig
            else if (std.mem.eql(u8, field, "indent"))
                try std.fmt.allocPrint(a, "{d}", .{config.indent})
            else if (std.mem.eql(u8, field, "language"))
                @tagName(Settings.Language.detect(file))
            else
                arg[i .. end + 1];
            if (value.len + result.items.len > 32767) return error.FormatterCommandTooLong;
            try result.appendSlice(a, value);
            i = end + 1;
        } else {
            try result.append(a, arg[i]);
            i += 1;
        }
    }
    return result.items;
}

pub fn argv(a: Allocator, config: Settings.Config, file: []const u8, root: []const u8) ![]const []const u8 {
    if (config.executable.len == 0) return error.MissingFormatter;
    if (!std.fs.path.isAbsolute(config.executable) or !std.ascii.eqlIgnoreCase(std.fs.path.extension(config.executable), ".exe")) return error.InvalidFormatterPath;
    const cmd = try std.mem.concat(a, u8, &.{ "formatter ", config.arguments });
    const w = try std.unicode.utf8ToUtf16LeAlloc(a, cmd);
    var args = try std.process.Args.Iterator.Windows.init(a, w);
    defer args.deinit();
    _ = args.skip();
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, config.executable);
    var len = config.executable.len;
    while (args.next()) |arg| {
        const expanded = try expand(a, arg, config, file, root);
        len += 1 + expanded.len;
        if (len > 32767 or list.items.len >= 256) return error.FormatterCommandTooLong;
        try list.append(a, expanded);
    }
    return list.items;
}

fn send(io: Io, pipe: Io.File, source: []const u8) !void {
    defer pipe.close(io);
    try pipe.writeStreamingAll(io, source);
}

pub fn run(a: Allocator, io: Io, env: *const std.process.Environ.Map, config: Settings.Config, file: []const u8, root: []const u8, source: []const u8, message: *[]const u8) ![]const u8 {
    const args = try argv(a, config, file, root);
    if (config.config_file.len > 0 and std.mem.find(u8, config.arguments, "{config}") != null) {
        const stat = try Io.Dir.cwd().statFile(io, config.config_file, .{});
        if (stat.kind != .file) return error.MissingFormatterConfig;
    }
    var child = try std.process.spawn(io, .{
        .argv = args,
        .cwd = .{ .path = root },
        .environ_map = env,
        .create_no_window = true,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    var writer = io.concurrent(send, .{ io, child.stdin.?, source }) catch |err| {
        child.kill(io);
        return err;
    };
    child.stdin = null;
    defer _ = writer.cancel(io) catch {};
    defer child.kill(io);
    var storage: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(a, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();
    const out = streams.reader(0);
    const err = streams.reader(1);
    const timeout = Io.Timeout{ .duration = .{ .raw = .fromSeconds(20), .clock = .awake } };
    const deadline = timeout.toDeadline(io);
    while (streams.fill(4096, deadline)) |_| {
        if (out.buffered().len > @import("../editor/document.zig").max_bytes or err.buffered().len > 128 * 1024) return error.StreamTooLong;
    } else |e| if (e != error.EndOfStream) return e;
    try streams.checkAnyError();
    if (api.WaitForSingleObject(child.id.?, 1500) == api.WAIT_TIMEOUT) return error.Timeout;
    const status = try child.wait(io);
    if (status != .exited or status.exited != 0) {
        const line = std.mem.sliceTo(std.mem.trim(u8, err.buffered(), " \r\n\t"), '\n');
        if (line.len > 0 and std.unicode.utf8ValidateSlice(line)) message.* = try a.dupe(u8, line);
        return error.FormatterFailed;
    }
    try writer.await(io);
    return try streams.toOwnedSlice(0);
}

test "formatter arguments preserve spaces, quotes, empty strings and literal metacharacters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const file = "E:\\My Project\\{root} & 名称.cpp";
    const args = try argv(arena.allocator(), .{
        .executable = "E:\\Program Files\\clang-format.exe",
        .arguments = "--style=file:{config} \"--assume-filename={file}\" \"\" --width={indent} {language} {filename} {root}",
        .config_file = "E:\\My Tools\\.clang-format",
    }, file, "E:\\My Project");
    try t.expectEqual(8, args.len);
    try t.expectEqualStrings("--style=file:E:\\My Tools\\.clang-format", args[1]);
    try t.expectEqualStrings("--assume-filename=" ++ file, args[2]);
    try t.expectEqualStrings("", args[3]);
    try t.expectEqualStrings("--width=2", args[4]);
    try t.expectEqualStrings("cpp", args[5]);
    try t.expectEqualStrings("{root} & 名称.cpp", args[6]);
    try t.expectEqualStrings("E:\\My Project", args[7]);
    try t.expectError(error.MissingFormatterConfig, argv(arena.allocator(), .{ .executable = "E:\\Tool.exe", .arguments = "{config}" }, file, "."));
}
