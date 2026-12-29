//! Workbench shortcuts are defined once, alongside their toolbar commands.
//! Only overrides are persisted. Stable command names survive menu reordering.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Toolbar = @import("toolbar.zig");
const Keymap = @This();
pub const Chord = @import("zide_ui").KeyBinding.Chord;
const Command = ui.Command;
const Entry = struct { item: Toolbar.Item, default: Chord };

pub const entries = blk: {
    @setEvalBranchQuota(500000);
    var list: [Toolbar.commands.len]Entry = undefined;
    var len: usize = 0;
    for (Toolbar.commands) |item| {
        // Double Shift is a gesture. Alt+Up/Down switch focused shells.
        if (item.shortcut.len == 0 or item.cmd == .search_all or item.cmd == .next_terminal or item.cmd == .prev_terminal) continue;
        const chord = Chord.parse(item.shortcut) orelse @compileError("Invalid shortcut for " ++ @tagName(item.cmd));
        for (list[0..len]) |prev| {
            if (chord.eql(prev.default)) @compileError("Duplicate shortcut " ++ item.shortcut);
        }
        list[len] = .{ .item = item, .default = chord };
        len += 1;
    }
    break :blk list[0..len].*;
};
const defaults = blk: {
    var values: [entries.len]Chord = undefined;
    for (entries, &values) |entry, *value| value.* = entry.default;
    break :blk values;
};

values: [entries.len]Chord = defaults,

const by_command = blk: {
    var indices = std.EnumArray(Command, ?usize).initFill(null);
    for (entries, 0..) |entry, i| indices.set(entry.item.cmd, i);
    break :blk indices;
};
pub fn indexOf(cmd: Command) ?usize {
    return by_command.get(cmd);
}
pub fn get(self: *const Keymap, comptime cmd: Command) Chord {
    return self.values[comptime indexOf(cmd).?];
}

pub fn hint(self: *const Keymap, c: ui.Canvas, cmd: Command, title: []const u8) ![]const u8 {
    const chord = self.values[indexOf(cmd) orelse return title];
    if (chord.key == 0) return title;
    var buf: Chord.Buffer = undefined;
    return c.format("{s}   {s}", .{ title, chord.caption(&buf) });
}

/// Resolve only the tooltip that will actually be drawn, including controls
/// inside a reusable component whose actions differ from workbench commands.
pub fn tooltip(self: *const Keymap, c: ui.Canvas, hit: ui.Hit) ![]const u8 {
    const cmd: Command = switch (hit.action) {
        .command => |cmd| cmd,
        .gutter => .toggle_bookmark,
        .breakpoint => .debug_breakpoint,
        .terminal => |target| switch (target) {
            .split => .split_terminal,
            .open => |shell| if (shell == .powershell) .new_terminal else return hit.tip,
            else => return hit.tip,
        },
        .status => |item| blk: {
            if (item.document() != null) return hit.tip;
            const def = item.definition();
            break :blk if (def.toggle) |toggle| toggle.command else def.command;
        },
        else => return hit.tip,
    };
    const label = try self.hint(c, cmd, hit.tip);
    if (cmd != .layer_overview) return label;
    const previous = try self.hint(c, .prev_layer, translate(.previous_layer));
    const next = try self.hint(c, .next_layer, translate(.next_layer));
    return c.format("{s}     {s}     {s}", .{ label, previous, next });
}

fn matches(i: usize, binding: Chord, input: Chord) bool {
    if (binding.key == 0) return false;
    if (binding.eql(input)) return true;
    // Retain the original secondary combinations only while their command
    // is at its default. Moving or clearing a binding releases its aliases.
    if (!binding.eql(defaults[i]) or !input.control or input.alt) return false;
    return switch (entries[i].item.cmd) {
        .redo => input.shift and input.key == 'Z',
        .reset_font => input.key == 0x60,
        else => false,
    };
}

pub fn lookup(self: *const Keymap, chord: Chord) ?Command {
    if (chord.key == 0 or chord.isModifier()) return null;
    for (self.values, 0..) |binding, i| {
        if (matches(i, binding, chord)) return entries[i].item.cmd;
    }
    return null;
}
pub fn conflict(self: *const Keymap, index: usize, chord: Chord) ?usize {
    if (chord.key == 0) return null;
    for (self.values, 0..) |other, i| {
        if (i == index or other.key == 0) continue;
        if (matches(i, other, chord) or matches(index, chord, other)) return i;
    }
    return null;
}

/// Do not consume text, focus traversal, shell navigation or view numbers.
pub fn allowed(chord: Chord) bool {
    const key = chord.key;
    if (key == 0) return chord.eql(.{});
    if (chord.name().len == 0) return false;
    if (chord.control and chord.alt and ((key >= '1' and key <= '9') or key == 0x2e)) return false;
    if (chord.alt and !chord.control) {
        switch (key) {
            0x09, 0x20, 0x26, 0x28, 0x73 => return false, // Tab, Space, Up, Down, F4
            else => {},
        }
    }
    if (chord.control or chord.alt) return true;
    return key >= 0x70 and key <= 0x87 and key != 0x75; // function keys other than F6
}

pub fn terminalGlobal(cmd: Command) bool {
    return switch (cmd) {
        .build, .run_target, .debug_start, .debug_stop, .debug_restart, .debug_pause, .debug_into, .debug_over, .debug_out => true,
        .settings, .terminal, .new_terminal, .split_terminal, .commands, .performance, .layer_overview, .focus, .prev_layer, .next_layer, .prev_view, .next_view, .remote_hub, .new_layer, .new_project, .project_layer, .add_folders, .open_workspace, .save_workspace, .new_view, .close_view, .close_layer => true,
        else => false,
    };
}

pub fn jsonStringify(self: Keymap, writer: anytype) !void {
    try writer.beginObject();
    for (self.values, entries) |chord, entry| {
        if (chord.eql(entry.default)) continue;
        var buf: Chord.Buffer = undefined;
        try writer.objectField(@tagName(entry.item.cmd));
        try writer.write(chord.caption(&buf));
    }
    try writer.endObject();
}
pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Keymap {
    const object = try std.json.Value.jsonParse(a, source, options);
    if (object != .object) return .{};
    var map: Keymap = .{};
    for (entries, 0..) |entry, i| {
        const value = object.object.get(@tagName(entry.item.cmd)) orelse continue;
        if (value != .string) continue;
        const chord = Chord.parse(value.string) orelse continue;
        if (allowed(chord)) map.values[i] = chord;
    }
    // A new default must not wipe an existing user's unrelated shortcuts.
    // Let an explicitly assigned key win over a newly introduced binding.
    for ([_]Command{ .duplicate_line, .word_wrap, .prev_layer, .next_layer, .prev_view, .next_view, .jump_back, .jump_forward, .run_target, .debug_over, .debug_into, .debug_out, .check, .performance }) |cmd| {
        if (object.object.get(@tagName(cmd)) != null) continue;
        const i = indexOf(cmd).?;
        if (map.conflict(i, defaults[i]) != null) map.values[i] = .{};
    }
    // Check the final set so two commands can exchange keys across a reload.
    // A damaged map must never discard unrelated preferences.
    for (map.values, 0..) |binding, i| {
        if (!binding.eql(defaults[i]) and map.conflict(i, binding) != null) return .{};
    }
    return map;
}

test "global shortcuts, aliases, collisions and text protection" {
    const t = std.testing;
    var map: Keymap = .{};
    for (entries) |entry| {
        try t.expect(allowed(entry.default));
        try t.expectEqual(entry.item.cmd, map.lookup(entry.default).?);
    }
    const save = indexOf(.save).?;
    const redo = indexOf(.redo).?;
    const alt_redo = Chord.parse("Ctrl+Shift+Z").?;
    try t.expectEqual(redo, map.conflict(save, alt_redo).?);
    map.values[redo] = .{};
    try t.expect(map.lookup(alt_redo) == null and map.lookup(Chord.parse("Ctrl+Y").?) == null);
    map.values[save] = alt_redo;
    try t.expectEqual(save, map.conflict(redo, entries[redo].default).?);
    try t.expect(map.lookup(Chord.parse("Ctrl+S").?) == null);
    try t.expectEqual(.save, map.lookup(alt_redo).?);
    try t.expectEqual(.duplicate_line, map.lookup(Chord.parse("Ctrl+D").?).?);
    try t.expectEqual(.larger, map.lookup(Chord.parse("Ctrl+Wheel Up").?).?);
    try t.expectEqual(.smaller, map.lookup(Chord.parse("Ctrl+Wheel Down").?).?);
    for ([_][]const u8{ "Ctrl+Num +", "Ctrl+Num -", "Ctrl++", "Ctrl+-", "Wheel Up", "Wheel Down" }) |s| try t.expect(map.lookup(Chord.parse(s).?) == null);
    for ([_][]const u8{ "C", "Shift+T", "F6", "Ctrl+Alt+1", "Alt+Up", "Alt+F4" }) |s| try t.expect(!allowed(Chord.parse(s).?));
}

test "source steps and breakpoint keys are distinct and preserve customized bindings" {
    const t = std.testing;
    const map = Keymap{};
    try t.expectEqual(.debug_over, map.lookup(Chord.parse("F8").?).?);
    try t.expectEqual(.debug_into, map.lookup(Chord.parse("F7").?).?);
    try t.expectEqual(.debug_out, map.lookup(Chord.parse("Shift+F8").?).?);
    try t.expectEqual(.debug_breakpoint, map.lookup(Chord.parse("Ctrl+F8").?).?);
    try t.expectEqual(.check, map.lookup(Chord.parse("Ctrl+F7").?).?);
    try t.expectEqual(.performance, map.lookup(Chord.parse("F10").?).?);
    const custom = try std.json.parseFromSlice(Keymap, t.allocator,
        \\{"debug_into":"Alt+F7","open":"Shift+F8","save":"Ctrl+F7"}
    , .{});
    defer custom.deinit();
    try t.expectEqual(.debug_into, custom.value.lookup(Chord.parse("Alt+F7").?).?);
    try t.expectEqual(.open, custom.value.lookup(Chord.parse("Shift+F8").?).?);
    try t.expectEqual(.save, custom.value.lookup(Chord.parse("Ctrl+F7").?).?);
}

test "keymap preferences persist only changes by name, accept swaps and tolerate unknown actions" {
    const t = std.testing;
    const json = "{\"save\":\"Ctrl+N\",\"new_file\":\"Ctrl+S\",\"open\":\"\",\"future\":\"F7\"}";
    const parsed = try std.json.parseFromSlice(Keymap, t.allocator, json, .{});
    defer parsed.deinit();
    try t.expectEqual(.new_file, parsed.value.lookup(Chord.parse("Ctrl+S").?).?);
    try t.expectEqual(.save, parsed.value.lookup(Chord.parse("Ctrl+N").?).?);
    try t.expectEqual(0, parsed.value.get(.open).key);
    const encoded = try std.json.Stringify.valueAlloc(t.allocator, parsed.value, .{});
    defer t.allocator.free(encoded);
    try t.expect(std.mem.find(u8, encoded, "future") == null and std.mem.find(u8, encoded, "undo") == null);
    const reloaded = try std.json.parseFromSlice(Keymap, t.allocator, encoded, .{});
    defer reloaded.deinit();
    try t.expectEqualDeep(parsed.value, reloaded.value);
    const bad = try std.json.parseFromSlice(Keymap, t.allocator, "{\"save\":\"Ctrl+N\"}", .{});
    defer bad.deinit();
    try t.expectEqualDeep(Keymap{}, bad.value);
    const old = try std.json.parseFromSlice(Keymap, t.allocator, "{\"save\":\"Ctrl+D\",\"quick_open\":\"Ctrl+Shift+K\"}", .{});
    defer old.deinit();
    try t.expectEqual(.save, old.value.lookup(Chord.parse("Ctrl+D").?).?);
    try t.expectEqual(.quick_open, old.value.lookup(Chord.parse("Ctrl+Shift+K").?).?);
    try t.expectEqual(0, old.value.get(.duplicate_line).key);
}

test "code history, layer and view shortcuts are distinct and respect existing bindings" {
    const t = std.testing;
    const map: Keymap = .{};
    try t.expectEqual(.jump_back, map.lookup(Chord.parse("Alt+Left").?).?);
    try t.expectEqual(.jump_forward, map.lookup(Chord.parse("Alt+Right").?).?);
    try t.expectEqual(.prev_layer, map.lookup(Chord.parse("Ctrl+Left").?).?);
    try t.expectEqual(.next_layer, map.lookup(Chord.parse("Ctrl+Right").?).?);
    try t.expectEqual(.prev_view, map.lookup(Chord.parse("Ctrl+Up").?).?);
    try t.expectEqual(.next_view, map.lookup(Chord.parse("Ctrl+Down").?).?);
    for ([_][]const u8{ "Ctrl+PgUp", "Ctrl+PgDn", "Ctrl+Shift+PgUp", "Ctrl+Shift+PgDn", "Ctrl+Shift+Left", "Ctrl+Shift+Right", "Left", "Right", "Up", "Down" }) |key|
        try t.expect(map.lookup(Chord.parse(key).?) == null);
    try t.expect(!terminalGlobal(.jump_back) and !terminalGlobal(.jump_forward));
    const preferences =
        \\{"save":"Alt+Left","open":"Ctrl+Right","jump_forward":"Alt+F8","prev_layer":"Ctrl+PgUp","find":"Ctrl+Down"}
    ;
    const custom = try std.json.parseFromSlice(Keymap, t.allocator, preferences, .{});
    defer custom.deinit();
    try t.expectEqual(.save, custom.value.lookup(Chord.parse("Alt+Left").?).?);
    try t.expectEqual(.open, custom.value.lookup(Chord.parse("Ctrl+Right").?).?);
    try t.expectEqual(.jump_forward, custom.value.lookup(Chord.parse("Alt+F8").?).?);
    try t.expectEqual(.prev_layer, custom.value.lookup(Chord.parse("Ctrl+PgUp").?).?);
    try t.expectEqual(.find, custom.value.lookup(Chord.parse("Ctrl+Down").?).?);
    try t.expectEqual(0, custom.value.get(.next_view).key);
    try t.expectEqual(0, custom.value.get(.jump_back).key);
    try t.expectEqual(0, custom.value.get(.next_layer).key);
}
