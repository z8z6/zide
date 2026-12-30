//! Persistent editor behavior. Selections use the same values as the JSON
//! file so neither the renderer nor the save worker depends on a UI index.
const std = @import("std");
const Options = @This();

pub const SaveMode = enum { off, after_delay, focus_lost };
pub const Wrap = enum { off, viewport, column };
pub const delays = [_]u16{ 500, 1000, 2000, 5000 };
pub const columns = [_]u16{ 80, 100, 120, 160 };
pub const rows = [_]u8{ 1, 2, 3, 4 };

auto_save: SaveMode = .off,
save_preference: SaveMode = .after_delay,
delay_ms: u16 = 1000,
remote_save: bool = false,
parameter_hints: bool = true,
type_hints: bool = true,
zig_notes: bool = true,
ignore_case: bool = true,
line_blame: bool = false,
wrap: Wrap = .viewport,
wrap_preference: Wrap = .viewport,
wrap_column: u16 = 100,
multi_row_tabs: bool = true,
tab_rows: u8 = 2,

pub fn valid(self: Options) bool {
    return self.save_preference != .off and self.wrap_preference != .off and std.mem.findScalar(u16, &delays, self.delay_ms) != null and
        std.mem.findScalar(u16, &columns, self.wrap_column) != null and self.tab_rows >= 2 and self.tab_rows <= rows[rows.len - 1];
}
pub fn rowLimit(self: Options) u8 {
    return if (self.multi_row_tabs) self.tab_rows else 1;
}

pub fn hints(self: Options) @import("../lsp/inlay.zig").Features {
    return .{ .parameters = self.parameter_hints, .types = self.type_hints };
}

pub const Change = union(enum) {
    save: SaveMode,
    delay: u16,
    remote,
    parameter_hints,
    type_hints,
    zig_notes,
    ignore_case,
    line_blame,
    wrap: Wrap,
    column: u16,
    rows: u8,

    fn sibling(comptime T: type, values: []const T, current: T, forward: bool) T {
        const i = std.mem.findScalar(T, values, current) orelse 0;
        return values[if (forward) @min(i + 1, values.len - 1) else i -| 1];
    }
    pub fn adjacent(self: Change, forward: bool) ?Change {
        return switch (self) {
            .save => |v| .{ .save = sibling(SaveMode, std.meta.tags(SaveMode), v, forward) },
            .delay => |v| .{ .delay = sibling(u16, &delays, v, forward) },
            .remote, .parameter_hints, .type_hints, .zig_notes, .ignore_case, .line_blame => null,
            .wrap => |v| .{ .wrap = sibling(Wrap, std.meta.tags(Wrap), v, forward) },
            .column => |v| .{ .column = sibling(u16, &columns, v, forward) },
            .rows => |v| .{ .rows = sibling(u8, &Options.rows, v, forward) },
        };
    }
};
pub fn update(self: *Options, change: Change) void {
    switch (change) {
        .save => |v| {
            if (self.auto_save != .off) self.save_preference = self.auto_save;
            if (v != .off) self.save_preference = v;
            self.auto_save = v;
        },
        .delay => |v| self.delay_ms = v,
        .remote => self.remote_save = !self.remote_save,
        .parameter_hints => self.parameter_hints = !self.parameter_hints,
        .type_hints => self.type_hints = !self.type_hints,
        .zig_notes => self.zig_notes = !self.zig_notes,
        .ignore_case => self.ignore_case = !self.ignore_case,
        .line_blame => self.line_blame = !self.line_blame,
        .wrap => |v| {
            if (self.wrap != .off) self.wrap_preference = self.wrap;
            if (v != .off) self.wrap_preference = v;
            self.wrap = v;
        },
        .column => |v| self.wrap_column = v,
        .rows => |limit| {
            self.multi_row_tabs = limit > 1;
            if (limit > 1) self.tab_rows = limit;
        },
    }
}
test "row limits survive the single-row toggle and navigation uses real values" {
    var o: Options = .{};
    try std.testing.expect(o.valid() and o.auto_save == .off and o.rowLimit() == 2);
    try std.testing.expect(o.parameter_hints and o.type_hints and o.wrap == .viewport);
    o.update(.{ .rows = 4 });
    o.update(.{ .rows = 1 });
    try std.testing.expectEqual(1, o.rowLimit());
    o.multi_row_tabs = true;
    try std.testing.expectEqual(4, o.rowLimit());
    o.update((Change{ .delay = 1000 }).adjacent(true).?);
    try std.testing.expectEqual(2000, o.delay_ms);
    o.wrap_column = 0;
    try std.testing.expect(!o.valid());
}
