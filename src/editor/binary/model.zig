//! A fixed-length editor. The saved byte snapshot serves both the diff view
//! and an exact comparison against disk immediately before replacement.
const std = @import("std");
const Model = @This();
const Allocator = std.mem.Allocator;
const Io = std.Io;
const windows = @import("builtin").os.tag == .windows;
pub const Info = @import("info.zig");
pub const Links = @import("links.zig");
pub const detect = Info.detect;
pub const supportsPath = Info.supportsPath;
pub const max_bytes = 128 * 1024 * 1024;
const max_history = 65536;

const Change = struct {
    offset: usize,
    before: u8,
    after: u8,
    prior: u64,
    revision: u64,
};

/// The first scanned bytes always reflect live editor contents. Edits beyond
/// that prefix are naturally picked up by a later scan.
pub const Distribution = struct {
    counts: [256]u32 = @splat(0),
    scanned: usize = 0,
};

/// Scroll in integral rows so that a single wheel step stays precise even
/// when viewing a large file at one or two bytes per row.
pub const Window = struct {
    first: usize = 0,
    visible: usize = 1,
    reveal: bool = true,
    remainder: f32 = 0,
    grab: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
};

allocator: Allocator,
bytes: []u8,
original: []u8,
read_only: bool = false,
info: Info = .{},
links: Links = .{},
distribution: ?*Distribution = null,
revision: u64 = 0,
saved_revision: u64 = 0,
modified_count: usize = 0,
serial: u64 = 0,
history: std.ArrayList(Change) = .empty,
history_pos: usize = 0,

cursor: usize = 0,
/// A symbol or entry point supplies a reliable instruction boundary.
anchor: ?usize = null,
pending: ?u4 = null,
columns: usize = 16,
grid: Window = .{},
list: Window = .{},
graph: Window = .{},
/// Null selects the section list. Other tables reuse the same scrolling code.
graph_count: ?usize = null,
show_list: ?bool = null,
selected_section: ?usize = null,
go: ?usize = null,
digits: [8]u8 = undefined,
invalid_offset: bool = false,

pub fn init(a: Allocator, raw: []const u8) !Model {
    if (raw.len > max_bytes) return error.FileTooLarge;
    const bytes = try a.dupe(u8, raw);
    errdefer a.free(bytes);
    return initOwned(a, bytes);
}

/// Ownership of bytes transfers only on success.
pub fn initOwned(a: Allocator, bytes: []u8) !Model {
    if (bytes.len > max_bytes) return error.FileTooLarge;
    const original = try a.dupe(u8, bytes);
    errdefer a.free(original);
    var self: Model = .{ .allocator = a, .bytes = bytes, .original = original };
    errdefer self.info.deinit(a);
    try self.info.update(a, bytes);
    return self;
}

pub fn deinit(self: *Model) void {
    if (self.distribution) |state| self.allocator.destroy(state);
    self.links.deinit(self.allocator);
    self.info.deinit(self.allocator);
    self.history.deinit(self.allocator);
    self.allocator.free(self.original);
    self.allocator.free(self.bytes);
}

pub fn linkage(self: *Model) !*const Links {
    try self.links.refresh(self.allocator, &self.info, self.bytes);
    return &self.links;
}

pub fn dirty(self: *const Model) bool {
    return self.modified_count != 0;
}

pub fn distributionPending(self: *const Model) bool {
    return (if (self.distribution) |state| state.scanned else 0) < self.bytes.len;
}

pub fn scanDistribution(self: *Model, budget: usize) !*const Distribution {
    const state = self.distribution orelse blk: {
        const fresh = try self.allocator.create(Distribution);
        fresh.* = .{};
        self.distribution = fresh;
        break :blk fresh;
    };
    const end = @min(self.bytes.len, state.scanned +| budget);
    for (self.bytes[state.scanned..end]) |value| state.counts[value] += 1;
    state.scanned = end;
    return state;
}

pub fn nextSample(self: *Model, value: u8) void {
    const state = self.distribution orelse return;
    if (state.counts[value] == 0) return;
    const prefix = self.bytes[0..state.scanned];
    const start = @min(self.cursor + 1, prefix.len);
    const pos = std.mem.findScalarPos(u8, prefix, start, value) orelse
        std.mem.findScalar(u8, prefix[0..start], value) orelse return;
    self.jump(pos);
}

pub fn cancelInput(self: *Model) void {
    self.go = null;
    self.pending = null;
    self.invalid_offset = false;
}

pub fn jump(self: *Model, offset: usize) void {
    self.cancelInput();
    self.cursor = @min(offset, self.bytes.len -| 1);
    self.selected_section = self.info.sectionAt(self.cursor);
    if (self.anchor) |start| {
        const code = self.info.codeAt(self.cursor);
        if (code == null or !code.?.contains(start) or start > self.cursor) self.anchor = null;
    }
    self.grid.reveal = true;
    self.list.reveal = true;
    self.graph.reveal = true;
}

pub fn jumpCode(self: *Model, pos: usize) void {
    self.jump(pos);
    if (self.info.codeAt(pos) != null) self.anchor = pos;
}

pub fn selectSection(self: *Model, index: usize) void {
    if (index >= self.info.sections.items.len) return;
    const s = &self.info.sections.items[index];
    if (s.executable and s.size != 0) {
        self.jumpCode(if (self.info.segments) self.info.programCode(s) orelse s.target() else s.target());
    } else self.jump(s.target());
    // A memory-only section has a header, but no bytes to hit on the file map.
    self.selected_section = index;
}

fn apply(self: *Model, offset: usize, value: u8, revision: u64) void {
    const saved = self.original[offset];
    if (self.distribution) |state| {
        if (offset < state.scanned) {
            state.counts[self.bytes[offset]] -= 1;
            state.counts[value] += 1;
        }
    }
    if (self.bytes[offset] != saved) self.modified_count -= 1;
    if (value != saved) self.modified_count += 1;
    self.links.valid = false;
    self.bytes[offset] = value;
    self.revision = revision;
    if (!self.dirty()) self.saved_revision = revision;
    // Unusual headers can expose more sections after an edit. Allocation
    // failure limits the preview, never the ability to undo an applied byte.
    self.info.update(self.allocator, self.bytes) catch {
        self.info.limited = true;
    };
    self.jump(offset);
}

pub fn setByte(self: *Model, offset: usize, value: u8) !void {
    if (self.read_only) return error.AccessDenied;
    if (offset >= self.bytes.len) return error.InvalidOffset;
    const previous = self.bytes[offset];
    if (previous == value) return;
    if (self.history_pos == max_history) {
        const keep = max_history / 2;
        @memmove(self.history.items[0..keep], self.history.items[keep..]);
        self.history_pos = keep;
    }
    try self.history.ensureTotalCapacity(self.allocator, self.history_pos + 1);
    self.history.shrinkRetainingCapacity(self.history_pos);
    self.serial +%= 1;
    self.history.appendAssumeCapacity(.{
        .offset = offset,
        .before = previous,
        .after = value,
        .prior = self.revision,
        .revision = self.serial,
    });
    self.history_pos += 1;
    self.apply(offset, value, self.serial);
}

pub fn undo(self: *Model, redo: bool) void {
    self.cancelInput();
    if (self.read_only) return;
    if (redo) {
        if (self.history_pos == self.history.items.len) return;
        const change = self.history.items[self.history_pos];
        self.history_pos += 1;
        self.apply(change.offset, change.after, change.revision);
    } else {
        if (self.history_pos == 0) return;
        self.history_pos -= 1;
        const change = self.history.items[self.history_pos];
        self.apply(change.offset, change.before, change.prior);
    }
}

/// Keep a half-entered byte out of the buffer, history and saved output.
pub fn enterHex(self: *Model, digit: u4) !void {
    if (self.read_only) return error.AccessDenied;
    if (self.bytes.len == 0) return;
    const high = self.pending orelse {
        self.pending = digit;
        self.grid.reveal = true;
        return;
    };
    const offset = self.cursor;
    try self.setByte(offset, (@as(u8, high) << 4) | digit);
    self.jump(offset + 1);
}

fn checkDisk(self: *const Model, io: Io, path: []const u8, before: Io.File.Stat) !void {
    const disk = Io.Dir.cwd().openFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.FileChanged,
        else => return err,
    };
    defer disk.close(io);
    const st = try disk.stat(io);
    if (st.size != self.original.len or st.inode != before.inode or st.permissions != before.permissions)
        return error.FileChanged;
    var buf: [64 * 1024]u8 = undefined;
    var offset: usize = 0;
    while (offset < self.original.len) {
        const n = @min(buf.len, self.original.len - offset);
        const count = try disk.readPositionalAll(io, buf[0..n], offset);
        if (count != n or !std.mem.eql(u8, buf[0..n], self.original[offset..][0..n])) return error.FileChanged;
        offset += n;
    }
    const after = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.FileChanged,
        else => return err,
    };
    if (after.inode != st.inode or after.size != st.size or after.mtime.nanoseconds != st.mtime.nanoseconds or
        after.permissions != st.permissions) return error.FileChanged;
}

/// Stage beside the destination as in storage/atomic.zig, but keep the
/// temporary handle until permissions and the post-sync conflict check pass.
pub fn save(self: *Model, io: Io, path: []const u8, check_original: bool) !void {
    if (self.read_only) return error.AccessDenied;
    const cwd = Io.Dir.cwd();
    const current: ?Io.File.Stat = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => if (check_original) return error.FileChanged else null,
        else => return err,
    };
    if (current) |stat| {
        if (stat.kind != .file) return error.FileChanged;
        if (!windows and stat.permissions.readOnly()) return error.AccessDenied;
        if (check_original and stat.size != self.original.len) return error.FileChanged;
    }
    const permissions = if (current) |st| st.permissions else Io.File.Permissions.default_file;
    var out = try cwd.createFileAtomic(io, path, .{ .replace = current != null, .permissions = permissions });
    defer out.deinit(io);
    try out.file.writeStreamingAll(io, self.bytes);
    if (current != null and !windows) try out.file.setPermissions(io, permissions);
    try out.file.sync(io);
    if (current == null) {
        // A new Save As target must not clobber a file created during staging.
        try out.link(io);
    } else if (windows) {
        try replaceWindows(self, io, path, &out, if (check_original) current else null);
    } else {
        if (check_original) try self.checkDisk(io, path, current.?);
        try out.replace(io);
    }
    @memcpy(self.original, self.bytes);
    self.modified_count = 0;
    self.saved_revision = self.revision;
    self.cancelInput();
}

extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;
extern "kernel32" fn ReplaceFileW(dest: [*:0]const u16, source: [*:0]const u16, backup: ?[*:0]const u16, flags: u32, exclude: ?*anyopaque, reserved: ?*anyopaque) callconv(.winapi) i32;

fn replacementError() anyerror {
    return switch (std.os.windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileChanged,
        .SHARING_VIOLATION, .LOCK_VIOLATION => error.FileBusy,
        .DISK_FULL, .HANDLE_DISK_FULL => error.NoSpaceLeft,
        .FILENAME_EXCED_RANGE => error.NameTooLong,
        else => error.AccessDenied,
    };
}

/// The Windows implementation of Io.File.Stat in Zig 0.17 reports default
/// permissions. Ask Windows to preserve the original DACL and named streams
/// on replacement, and never ignore a failed permissions merge.
fn replaceWindows(self: *Model, io: Io, path: []const u8, out: *Io.File.Atomic, check: ?Io.File.Stat) !void {
    const a = self.allocator;
    const dest = try std.unicode.wtf8ToWtf16LeAllocZ(a, path);
    defer a.free(dest);
    const attr = GetFileAttributesW(dest);
    if (attr == 0xffffffff) return replacementError();
    if (attr & 1 != 0) return error.AccessDenied;
    const base = std.fmt.hex(out.file_basename_hex);
    const temporary = try std.fs.path.join(a, &.{ std.fs.path.dirname(path) orelse ".", &base });
    defer a.free(temporary);
    const source = try std.unicode.wtf8ToWtf16LeAllocZ(a, temporary);
    defer a.free(source);
    // Retain hidden, system, archive, temporary and not-indexed attributes.
    const attrs = attr & 0x2126;
    if (attrs != 0) try out.file.setPermissions(io, @fromBackingInt(attrs));
    out.file.close(io);
    out.file_open = false;
    if (check) |before| try self.checkDisk(io, path, before);
    if (ReplaceFileW(dest, source, null, 0, null, null) == 0) return replacementError();
    out.file_exists = false;
}

test {
    _ = @import("test.zig");
}
