//! Git's machine-readable protocols are parsed separately from the process
//! runner and UI. Strings borrow immutable bytes from a snapshot arena.
const std = @import("std");
const columns = @import("../../columns.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
pub const Group = enum { conflicted, staged, modified, untracked };
pub const File = struct {
    path: []const u8,
    absolute: []const u8,
    original: ?[]const u8 = null,
    group: Group,
    code: u8,
    submodule: bool = false,
    directory: bool = false,
    /// Porcelain v2 'u' metadata with stage modes and object IDs.
    unmerged: ?[]const u8 = null,

    pub fn canOpen(file: File) bool {
        return file.code != 'D' and !file.submodule and !file.directory;
    }
};
pub const history_page_size = 20;

pub const Commit = struct {
    oid: []const u8,
    subject: []const u8,
    author: []const u8,
    date: []const u8,

    pub fn short(self: Commit) []const u8 {
        return self.oid[0..@min(8, self.oid.len)];
    }
};
pub const Status = struct {
    root: []const u8,
    branch: []const u8 = "",
    head: []const u8 = "",
    upstream: []const u8 = "",
    ahead: usize = 0,
    behind: usize = 0,
    detached: bool = false,
    files: []const File = &.{},
    history: []const Commit = &.{},
    /// A full page can be followed by one final, empty request. Never read
    /// an extra commit just to decide whether another page exists.
    history_more: bool = false,
    counts: [4]usize = @splat(0),
    /// Immutable porcelain records for detecting a branch or index change
    /// between displaying the selection and receiving a write request.
    records: []const u8 = "",

    pub fn count(self: *const Status, group: Group) usize {
        return self.counts[@backingInt(group)];
    }

    pub fn find(self: *const Status, name: []const u8, group: Group) ?usize {
        for (self.files, 0..) |file, i| {
            if (file.group == group and eql(u8, file.path, name)) return i;
        }
        return null;
    }
};
pub const Row = struct {
    pub const Kind = enum { header, hunk, context, added, removed, meta };
    kind: Kind,
    text: []const u8,
    old: ?usize = null,
    new: ?usize = null,
};
pub const Preview = struct {
    rows: []const Row = &.{},
    added: usize = 0,
    removed: usize = 0,
    binary: bool = false,
    truncated: bool = false,
    max_columns: usize = 0,
};

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or std.fs.path.isAbsolute(name) or !std.unicode.utf8ValidateSlice(name)) return false;
    for (name) |byte| if (byte < 32 or byte == ':' or byte == '\\' or byte == 127) return false;
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..") or std.ascii.eqlIgnoreCase(part, ".git")) return false;
    }
    return true;
}

pub fn validOid(value: []const u8) bool {
    if (value.len != 40 and value.len != 64) return false;
    for (value) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn header(out: *Status, raw: []const u8) !void {
    const split = std.mem.findScalar(u8, raw, ' ') orelse return;
    const key = raw[0..split];
    const value = raw[split + 1 ..];
    if (eql(u8, key, "branch.oid")) {
        if (validOid(value)) out.head = value else if (!eql(u8, value, "(initial)")) return error.InvalidGitStatus;
    } else if (eql(u8, key, "branch.head")) {
        out.detached = eql(u8, value, "(detached)");
        out.branch = value;
    } else if (eql(u8, key, "branch.upstream")) {
        out.upstream = value;
    } else if (eql(u8, key, "branch.ab")) {
        const sep = std.mem.findScalar(u8, value, ' ') orelse return;
        if (sep == 0 or value[0] != '+' or sep + 1 >= value.len or value[sep + 1] != '-') return;
        out.ahead = std.fmt.parseInt(usize, value[1..sep], 10) catch 0;
        out.behind = std.fmt.parseInt(usize, value[sep + 2 ..], 10) catch 0;
    }
}

fn afterFields(raw: []const u8, n: usize) ![]const u8 {
    var pos: usize = 0;
    for (0..n) |_| pos = (std.mem.findScalarPos(u8, raw, pos, ' ') orelse return error.InvalidGitStatus) + 1;
    return raw[pos..];
}
fn compare(_: void, a: File, b: File) bool {
    if (a.group != b.group) return @backingInt(a.group) < @backingInt(b.group);
    return std.mem.lessThan(u8, a.path, b.path);
}

/// Porcelain v2 -z has an extra NUL field for rename/copy records. Never
/// tokenize the path by spaces or confuse the two sides of a partially staged edit.
pub fn parseStatus(a: Allocator, root: []const u8, bytes: []const u8) !Status {
    if (bytes.len == 0 or bytes[bytes.len - 1] != 0 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidGitStatus;
    var out = Status{ .root = root, .records = bytes };
    var files: std.ArrayList(File) = .empty;
    var items = std.mem.splitScalar(u8, bytes, 0);
    while (items.next()) |record| {
        if (record.len == 0) continue;
        if (record.len < 3 or record[1] != ' ') return error.InvalidGitStatus;
        const n: usize = switch (record[0]) {
            '?' => 1,
            'u' => 10,
            '1' => 8,
            '2' => 9,
            '!' => continue,
            '#' => {
                try header(&out, record[2..]);
                continue;
            },
            else => return error.InvalidGitStatus,
        };
        const raw_name = try afterFields(record, n);
        const directory = record[0] == '?' and std.mem.endsWith(u8, raw_name, "/");
        const name = if (directory) raw_name[0 .. raw_name.len - 1] else raw_name;
        if (!validName(name) or (n > 1 and record.len < 6)) return error.InvalidGitPath;
        const original = if (record[0] == '2') items.next() orelse return error.InvalidGitStatus else null;
        if (original) |path| if (!validName(path)) return error.InvalidGitPath;
        const abs = try std.fs.path.resolveAlloc(a, &.{ root, name });
        const submodule = n > 1 and record[5] == 'S';
        if (record[0] == '?' or record[0] == 'u') {
            const untracked = record[0] == '?';
            try files.append(a, .{ .path = name, .absolute = abs, .group = if (untracked) .untracked else .conflicted, .code = if (untracked) '?' else 'U', .submodule = submodule, .directory = directory, .unmerged = if (untracked) null else record });
            continue;
        }
        for ([_]Group{ .staged, .modified }, record[2..4]) |group, code| {
            if (code == '.') continue;
            if (std.mem.findScalar(u8, "MADRTCU", code) == null) return error.InvalidGitStatus;
            try files.append(a, .{
                .path = name,
                .absolute = abs,
                .group = group,
                .code = code,
                .original = if (code == 'R' or code == 'C') original else null,
                .submodule = submodule,
            });
        }
    }
    if (out.detached and out.head.len > 0) out.branch = out.head[0..8];
    std.mem.sort(File, files.items, {}, compare);
    for (files.items) |file| out.counts[@backingInt(file.group)] += 1;
    out.files = files.items;
    return out;
}

pub fn parseHistory(a: Allocator, bytes: []const u8) ![]const Commit {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidGitLog;
    var result: std.ArrayList(Commit) = .empty;
    var fields = std.mem.splitScalar(u8, bytes, 0);
    while (fields.next()) |oid| {
        if (oid.len == 0) continue;
        if (!validOid(oid)) return error.InvalidGitLog;
        try result.append(a, .{
            .oid = oid,
            .author = fields.next() orelse return error.InvalidGitLog,
            .date = fields.next() orelse return error.InvalidGitLog,
            .subject = fields.next() orelse return error.InvalidGitLog,
        });
    }
    return result.items;
}

fn hunkStart(field: []const u8) ?usize {
    if (field.len < 2) return null;
    const end = std.mem.findScalar(u8, field, ',') orelse field.len;
    return std.fmt.parseInt(usize, field[1..end], 10) catch null;
}
fn clipped(bytes: []const u8) []const u8 {
    var end = @min(bytes.len, 2048);
    while (end > 0 and end < bytes.len and bytes[end] & 0xc0 == 0x80) end -= 1;
    return bytes[0..end];
}

/// Header-looking text inside hunks is still source content (e.g. "+++i").
/// Keep both line numbers so a skipped line never shifts the next hunk.
pub fn parseDiff(a: Allocator, bytes: []const u8) !Preview {
    var out: Preview = .{};
    var result: std.ArrayList(Row) = .empty;
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .binary = true };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var old: usize = 0;
    var new: usize = 0;
    var active = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (result.items.len >= 24000) {
            out.truncated = true;
            break;
        }
        var row = Row{ .kind = .meta, .text = clipped(line) };
        if (line.len > row.text.len) out.truncated = true;
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            active = false;
            row.kind = .header;
            row.text = row.text[11..];
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            var fields = std.mem.tokenizeScalar(u8, line[3..], ' ');
            old = hunkStart(fields.next() orelse "") orelse 0;
            new = hunkStart(fields.next() orelse "") orelse 0;
            active = true;
            row.kind = .hunk;
        } else if (active) {
            if (line[0] == '-' or line[0] == ' ') {
                row.old = old;
                old +|= 1;
            }
            if (line[0] == '+' or line[0] == ' ') {
                row.new = new;
                new +|= 1;
            }
            switch (line[0]) {
                '+' => {
                    out.added += 1;
                    row.kind = .added;
                },
                '-' => {
                    out.removed += 1;
                    row.kind = .removed;
                },
                ' ' => row.kind = .context,
                else => {},
            }
        } else if (std.mem.startsWith(u8, line, "Binary files ")) {
            out.binary = true;
        } else if (std.mem.startsWith(u8, line, "index ") or std.mem.startsWith(u8, line, "--- ") or std.mem.startsWith(u8, line, "+++ ")) continue;
        out.max_columns = @max(out.max_columns, columns.width(row.text, 0));
        try result.append(a, row);
    }
    out.rows = result.items;
    return out;
}
