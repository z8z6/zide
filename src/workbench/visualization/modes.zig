//! View selection follows an open document, never the language or filename.
//! Only views with a camera need a snapshot when they leave the screen.
const translate = @import("../../strings.zig").tr;
const std = @import("std");
const ui = @import("../interface.zig");
const Scene = @import("scene.zig");
const Workspace = @import("../../editor/workspace.zig");
const Language = @import("../../languages/registry.zig").Language;
const Allocator = std.mem.Allocator;
const Modes = @This();

pub const Kind = enum {
    dependencies,
    hierarchy,
    class_layout,
    blocks,
    markdown,
    sections,
    segments,
    directories,
    libraries,
    symbols,
    distribution,

    pub fn icon(self: Kind) ui.Icon {
        return switch (self) {
            .dependencies => .node_graph,
            .hierarchy => .inheritance,
            .class_layout => .record_layout,
            .blocks => .flow_graph,
            .markdown => .markdown,
            .sections => .section_layout,
            .segments => .program_segments,
            .directories => .data_directories,
            .libraries => .library,
            .symbols => .symbol_table,
            .distribution => .histogram,
        };
    }

    pub fn title(self: Kind) []const u8 {
        return switch (self) {
            .dependencies => translate(.dependency_graph),
            .hierarchy => translate(.class_hierarchy),
            .class_layout => translate(.class_layout),
            .blocks => translate(.basic_blocks),
            .markdown => translate(.markdown_preview),
            .sections => translate(.sections),
            .segments => translate(.segments),
            .directories => translate(.data_folder),
            .libraries => translate(.libraries),
            .symbols => translate(.symbol_table),
            .distribution => translate(.byte_distribution),
        };
    }

    pub fn camera(self: Kind) bool {
        return switch (self) {
            .class_layout, .sections, .segments, .directories, .libraries, .symbols, .distribution => false,
            else => true,
        };
    }
};

pub fn available(lang: Language, binary: ?@import("../../editor/binary/info.zig").Format, selected_type: bool, local: bool) []const Kind {
    if (binary) |kind| return switch (kind) {
        .elf32, .elf64 => &.{ .sections, .segments, .libraries, .symbols, .distribution },
        .pe32, .pe64 => &.{ .sections, .directories, .libraries, .symbols, .distribution },
        .archive, .coff => &.{ .sections, .symbols, .distribution },
        .raw => &.{ .sections, .distribution },
    };
    if (selected_type and local) switch (lang) {
        .cpp => return &.{ .hierarchy, .dependencies, .class_layout },
        .c => return &.{ .dependencies, .class_layout },
        else => {},
    };
    if (@import("../../editor/inheritance.zig").supports(lang))
        return if (selected_type) &.{ .hierarchy, .dependencies } else &.{.dependencies};
    return switch (lang) {
        .markdown => &.{.markdown},
        .llvm_ir, .mir, .mlir => &.{.blocks},
        .zig, .zon, .c, .go, .rust => &.{.dependencies},
        else => &.{},
    };
}

const count = std.meta.tags(Kind).len;
const Tab = struct {
    uid: u64,
    choice: ?Kind = null,
    views: [count]?*Scene.View = @splat(null),

    fn deinit(self: *Tab, a: Allocator) void {
        for (self.views) |value| if (value) |view| a.destroy(view);
    }

    fn resolve(self: *const Tab, items: []const Kind) ?Kind {
        if (self.choice) |choice| if (std.mem.findScalar(Kind, items, choice) != null) return choice;
        return if (items.len != 0) items[0] else null;
    }
};

tabs: std.ArrayList(Tab) = .empty,
uid: ?u64 = null,
active: ?Kind = null,
options: []const Kind = &.{},

pub fn deinit(self: *Modes, a: Allocator) void {
    for (self.tabs.items) |*tab| tab.deinit(a);
    self.tabs.deinit(a);
    self.* = .{};
}

pub fn choose(self: *Modes, uid: u64, mode: Kind) bool {
    if (uid != self.uid or std.mem.findScalar(Kind, self.options, mode) == null) return false;
    for (self.tabs.items) |*tab| if (tab.uid == uid) {
        tab.choice = mode;
        return self.active != mode;
    };
    return false;
}

pub fn enter(self: *Modes, a: Allocator, ws: *const Workspace, uid: u64, options: []const Kind, camera: *Scene.View) !?Kind {
    var active: ?usize = null;
    if (self.uid != uid) {
        var i = self.tabs.items.len;
        while (i != 0) {
            i -= 1;
            if (ws.findUid(self.tabs.items[i].uid) == null) {
                var dropped = self.tabs.swapRemove(i);
                dropped.deinit(a);
            }
        }
    }
    for (self.tabs.items, 0..) |tab, i| if (tab.uid == uid) {
        active = i;
        break;
    };
    const tab = if (active) |id| &self.tabs.items[id] else blk: {
        const entry = try self.tabs.addOne(a);
        entry.* = .{ .uid = uid };
        break :blk entry;
    };
    const kind = tab.resolve(options);
    self.options = options;
    if (uid == self.uid and self.active == kind) return kind;
    if (self.active) |old| if (old.camera()) {
        for (self.tabs.items) |*prev| if (prev.uid == self.uid) {
            const saved = &prev.views[@backingInt(old)];
            if (saved.* == null) saved.* = try a.create(Scene.View);
            saved.*.?.* = camera.*;
            break;
        };
    };
    camera.* = .{};
    if (kind) |next| if (tab.views[@backingInt(next)]) |saved| {
        camera.* = saved.*;
    };
    self.uid = uid;
    self.active = kind;
    return kind;
}

test "class-only options disappear without forgetting the file's preference" {
    const t = std.testing;
    const tab = Tab{ .uid = 1, .choice = .class_layout };
    try t.expect(tab.resolve(available(.cpp, null, true, true)) == .class_layout);
    try t.expect(tab.resolve(available(.cpp, null, false, true)) == .dependencies);
    try t.expect(tab.resolve(available(.cpp, null, true, false)) == .hierarchy);
    try t.expect(tab.resolve(available(.java, null, false, true)) == .dependencies);
    try t.expect(tab.resolve(available(.c, null, true, true)) == .class_layout);
    try t.expect(tab.resolve(available(.plain, .pe64, false, true)) == .sections);
    try t.expect(tab.resolve(available(.plain, null, false, true)) == null);
}

test "each visualization remains recognizable when only icons fit" {
    const tags = std.meta.tags(Kind);
    for (tags, 0..) |kind, i| {
        for (tags[0..i]) |other| try std.testing.expect(kind.icon() != other.icon());
    }
}
