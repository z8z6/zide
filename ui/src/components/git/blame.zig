//! A small window of attribution for a supplied in-memory snapshot. Call
//! read() on a worker. Only the names and short IDs outlive the subprocess.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Local = @import("local.zig");
const validOid = @import("model.zig").validOid;
const Batch = @This();

pub const radius = 8;
pub const Line = struct {
    author: []const u8,
    hash: []const u8,

    pub fn uncommitted(self: Line) bool {
        return self.hash.len == 0;
    }
};

first: usize,
lines: [2 * radius + 1]?Line = @splat(null),

pub fn get(self: *const Batch, row: usize) ?Line {
    if (row < self.first or row - self.first >= self.lines.len) return null;
    return self.lines[row - self.first];
}

fn parse(arena: Allocator, first: usize, out: []const u8) !Batch {
    var result = Batch{ .first = first };
    var rows = std.mem.splitScalar(u8, out, '\n');
    var count: usize = 0;
    while (rows.next()) |header| {
        if (header.len == 0) break;
        var columns = std.mem.tokenizeScalar(u8, header, ' ');
        const oid = columns.next() orelse return error.InvalidGitBlame;
        if (!validOid(oid)) return error.InvalidGitBlame;
        _ = columns.next() orelse return error.InvalidGitBlame; // original line
        const number = columns.next() orelse return error.InvalidGitBlame;
        const row = std.fmt.parseInt(usize, number, 10) catch return error.InvalidGitBlame;
        if (row != first + count + 1 or count >= result.lines.len) return error.InvalidGitBlame;
        const author_field = rows.next() orelse return error.InvalidGitBlame;
        if (!std.mem.startsWith(u8, author_field, "author ")) return error.InvalidGitBlame;
        // A source line is always tab-prefixed, even when it starts with
        // "author", looks like an object ID or is itself an empty line.
        while (rows.next()) |field| {
            if (field.len != 0 and field[0] == '\t') break;
        } else return error.InvalidGitBlame;
        const name = std.mem.trim(u8, author_field["author ".len..], " \t\r");
        if (std.mem.allEqual(u8, oid, '0')) {
            result.lines[count] = .{ .author = "", .hash = "" };
        } else {
            if (name.len > 4096 or !std.unicode.utf8ValidateSlice(name)) return error.InvalidGitBlame;
            result.lines[count] = .{ .author = try arena.dupe(u8, name), .hash = try arena.dupe(u8, oid[0..8]) };
        }
        count += 1;
    }
    if (count == 0) return error.InvalidGitBlame;
    return result;
}

fn send(io: Io, input: Io.File, contents: []const u8) !void {
    defer input.close(io);
    try input.writeStreamingAll(io, contents);
}

/// Result strings use arena. git blame reads stdin, so an unsaved insert
/// cannot accidentally receive the author of the old line at its position.
/// File names are literal and no editor contents are written to a temp file.
pub fn read(arena: Allocator, scratch: Allocator, io: Io, environment: *const Env, path: []const u8, contents: []const u8, row: usize) !Batch {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidGitPath;
    const parent = std.fs.path.dirname(path) orelse return error.InvalidGitPath;
    var env = try environment.clone(scratch);
    defer env.deinit();
    try Local.configure(&env);
    var storage = std.heap.ArenaAllocator.init(scratch);
    defer storage.deinit();
    const exe = try Local.executable(storage.allocator(), io, &env);
    const first = row -| radius;
    var buffer: [48]u8 = undefined;
    const range = try std.fmt.bufPrint(&buffer, "{d},{d}", .{ first + 1, first + 2 * radius + 1 });
    var child = try std.process.spawn(io, .{
        .cwd = .{ .path = parent },
        .environ_map = &env,
        .argv = &.{
            exe,     "--no-pager",       "--literal-pathspecs",      "-c",            "core.fsmonitor=false", "-c",  "color.ui=false",
            "blame", "--line-porcelain", "--encoding=UTF-8",         "--no-textconv", "-L",                   range, "--contents",
            "-",     "--",               std.fs.path.basename(path),
        },
        .create_no_window = true,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    // Drain stdout while feeding a potentially multi-megabyte file. Kill a
    // stalled child before waiting for the writer to release its pipe.
    var writer = io.concurrent(send, .{ io, child.stdin.?, contents }) catch |err| {
        child.kill(io);
        return err;
    };
    child.stdin = null;
    defer _ = writer.cancel(io) catch {};
    defer child.kill(io);

    var streams: Io.File.MultiReader.Buffer(1) = undefined;
    var reader: Io.File.MultiReader = undefined;
    reader.init(scratch, io, streams.toStreams(), &.{child.stdout.?});
    defer reader.deinit();
    const output = reader.reader(0);
    while (reader.fill(2048, .{ .duration = .{ .raw = .fromSeconds(6), .clock = .awake } })) |_| {
        if (output.buffered().len > 6 * 1024 * 1024) return error.StreamTooLong;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try reader.checkAnyError();
    const term = try child.wait(io);
    if (term != .exited or term.exited != 0) return error.GitCommandFailed;
    try writer.await(io);
    return parse(arena, first, output.buffered());
}

test "porcelain uses final rows, handles SHA-256, Unicode and the synthetic zero commit" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const input = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++ " 1 10 1\nauthor 齐 明\r\nsummary author Even\nfilename x\n\tauthor Not the author\n" ++
        "0000000000000000000000000000000000000000" ++ " 2 11 1\nauthor External file (--contents)\nfilename x\n\t\n";
    const result = try parse(arena.allocator(), 9, input);
    try t.expect(result.get(8) == null and result.get(11) == null);
    try t.expectEqualStrings("齐 明", result.get(9).?.author);
    try t.expectEqualStrings("aaaaaaaa", result.get(9).?.hash);
    try t.expect(result.get(10).?.uncommitted());
    try t.expectError(error.InvalidGitBlame, parse(arena.allocator(), 8, input));
    try t.expectError(error.InvalidGitBlame, parse(arena.allocator(), 9, input[0 .. input.len - 2]));
}
