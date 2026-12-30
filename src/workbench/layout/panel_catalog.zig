//! Persistent item IDs and presentation shared by tabs, status bars and settings.
const messages = @import("../../strings.zig").catalog;
const TextId = messages.TextId;
const std = @import("std");
const Command = @import("../commands/ids.zig").Command;
const Icon = @import("zide_ui").controls.Icon;
pub const max_documents = @import("../../editor/workspace.zig").max_documents;

pub const Edge = enum { bottom, left, right };
pub const Place = enum {
    none,
    bottom,
    left,
    right,

    pub fn from(edge: Edge) Place {
        return switch (edge) {
            .bottom => .bottom,
            .left => .left,
            .right => .right,
        };
    }
};

// These IDs are part of the layout format. Append new tools and migrate
// document slots in codec.zig when the number of tools changes.
pub const Item = enum(u16) {
    browser = 0,
    output = 1,
    problems = 2,
    graph = 3,
    details = 4,
    outline = 5,
    bookmarks = 6,
    performance = 7,
    terminal = 8,
    remote = 9,
    cache = 10,
    settings = 11,
    code_colors = 12,
    language_paths = 13,
    debugger = 14,
    disassembly = 15,
    git = 16,
    search_panel = 17,
    targets = 18,
    refactor = 19,
    _,

    pub fn doc(i: usize) Item {
        std.debug.assert(i < max_documents);
        return @fromBackingInt(@intCast(tools.len + i));
    }
    pub fn document(it: Item) ?usize {
        const v: usize = @backingInt(it);
        return if (v < tools.len) null else v - tools.len;
    }

    pub fn fromCommand(cmd: Command) ?Item {
        return by_command.get(cmd);
    }

    pub fn definition(it: Item) *const Definition {
        std.debug.assert(it.document() == null);
        return by_id[@backingInt(it)];
    }

    pub fn icon(it: Item) Icon {
        return if (it.document() == null) it.definition().icon else .file;
    }

    pub fn labelId(it: Item) TextId {
        return if (it.document() == null) it.definition().label else .document;
    }

    pub fn label(it: Item) []const u8 {
        return messages.tr(it.labelId());
    }
};

pub const tools = std.meta.tags(Item).*;
pub const Definition = struct {
    item: Item,
    command: Command,
    shortcut: []const u8 = "",
    toggle: ?struct { command: Command, shortcut: []const u8 } = null,
    label: TextId,
    icon: Icon,
    description: TextId,
    short_label: ?TextId = null,
    tab_width: ?f32 = 90,
    default_place: Place = .none,
};

// Display order is independent of the saved IDs.
pub const definitions = [tools.len]Definition{
    .{
        .item = .browser,
        .label = .file_browser,
        .icon = .folder,
        .short_label = .file,
        .tab_width = 132,
        .default_place = .bottom,
        .command = .explorer,
        .shortcut = "Ctrl + Shift + E",
        .toggle = .{ .command = .sidebar, .shortcut = "Ctrl + B" },
        .description = .browse_workspace_files_and_folders,
    },
    .{
        .item = .terminal,
        .label = .terminal,
        .icon = .terminal,
        .default_place = .bottom,
        .command = .terminal,
        .shortcut = "Ctrl + `",
        .description = .switch_between_local_and_remote_sessions,
    },
    .{
        .item = .output,
        .label = .output,
        .icon = .log,
        .tab_width = 116,
        .default_place = .bottom,
        .command = .output,
        .toggle = .{ .command = .panel, .shortcut = "Ctrl + J" },
        .description = .view_build_test_and_run_output,
    },
    .{
        .item = .refactor,
        .label = .rename_preview,
        .icon = .rename,
        .command = .refactor,
        .description = .refactor_description,
        .tab_width = 128,
    },
    .{
        .item = .search_panel,
        .label = .search,
        .icon = .search,
        .default_place = .right,
        .command = .search_panel,
        .description = .keep_search_results_available_while_exploring_files_symbols,
    },
    .{
        .item = .git,
        .label = .git,
        .icon = .branch,
        .default_place = .right,
        .command = .git,
        .shortcut = "Ctrl + Shift + G",
        .description = .workspace_changes_staging_commits_history_and_branch_graph,
    },
    .{
        .item = .targets,
        .label = .targets,
        .icon = .crosshair,
        .default_place = .right,
        .command = .targets,
        .description = .manage_build_targets_and_program_and_test_configurations,
    },
    .{
        .item = .debugger,
        .label = .debug,
        .icon = .debug,
        .command = .debugger,
        .description = .breakpoints_frames_variables_and_console,
    },
    .{
        .item = .disassembly,
        .label = .disassembly,
        .icon = .instructions,
        .command = .disassembly,
        .description = .addresses_bytes_and_current_instruction,
    },
    .{
        .item = .problems,
        .label = .problems,
        .icon = .error_circle,
        .default_place = .bottom,
        .command = .problems,
        .shortcut = "Ctrl + Shift + D",
        .description = .find_problems_in_the_current_file,
    },
    .{
        .item = .graph,
        .label = .visualization,
        .icon = .visualization,
        .short_label = .visualization,
        .tab_width = 106,
        .default_place = .right,
        .command = .graph,
        .description = .show_dependencies_class_hierarchies_basic_block_flow_or,
    },
    .{
        .item = .details,
        .label = .details,
        .icon = .file_details,
        .default_place = .right,
        .command = .details,
        .description = .show_document_properties,
    },
    .{
        .item = .outline,
        .label = .outline,
        .icon = .outline,
        .default_place = .right,
        .command = .outline,
        .shortcut = "Ctrl + Shift + O",
        .description = .go_to_a_symbol_definition,
    },
    .{
        .item = .bookmarks,
        .label = .bookmarks,
        .icon = .bookmark,
        .default_place = .right,
        .command = .bookmarks,
        .shortcut = "Ctrl + Shift + M",
        .description = .jump_to_bookmarked_lines,
    },
    .{
        .item = .remote,
        .label = .remote,
        .icon = .server,
        .tab_width = 106,
        .default_place = .right,
        .command = .remote_hub,
        .shortcut = "Ctrl + Alt + R",
        .description = .manage_ssh_connections_and_proxies,
    },
    .{
        .item = .cache,
        .label = .cache,
        .icon = .database,
        .default_place = .right,
        .command = .cache,
        .description = .view_storage_usage_and_data_location,
    },
    .{
        .item = .settings,
        .label = .settings,
        .icon = .settings,
        .default_place = .right,
        .command = .settings,
        .shortcut = "Ctrl + ,",
        .description = .open_workbench_settings,
    },
    .{
        .item = .code_colors,
        .label = .code_colors,
        .icon = .palette,
        .tab_width = null,
        .command = .code_colors,
        .description = .customize_syntax_colors,
    },
    .{
        .item = .language_paths,
        .label = .language_settings,
        .icon = .code,
        .tab_width = null,
        .command = .language_paths,
        .description = .configure_toolchains_language_servers_and_library_paths,
    },
    .{
        .item = .performance,
        .label = .performance,
        .icon = .pulse,
        .short_label = .perf,
        .tab_width = 116,
        .default_place = .bottom,
        .command = .performance,
        .shortcut = "F10",
        .description = .fps_and_ram_below_icon_on_the_sides,
    },
};

const by_id = blk: {
    var lookup: [tools.len]*const Definition = undefined;
    var seen: [tools.len]bool = @splat(false);
    for (&definitions) |*def| {
        const id = @backingInt(def.item);
        if (id >= tools.len or tools[id] != def.item) @compileError("panel IDs must be dense and ordered");
        if (seen[id]) @compileError("duplicate panel definition for " ++ @tagName(def.item));
        seen[id] = true;
        lookup[id] = def;
    }
    break :blk lookup;
};

const by_command = blk: {
    var lookup = std.EnumArray(Command, ?Item).initFill(null);
    for (definitions) |def| {
        if (lookup.get(def.command) != null) @compileError("duplicate panel command");
        lookup.set(def.command, def.item);
        if (def.toggle) |toggle| {
            if (lookup.get(toggle.command) != null) @compileError("duplicate panel toggle");
            lookup.set(toggle.command, def.item);
        }
    }
    break :blk lookup;
};

test "display order does not change serialized tool or document IDs" {
    for (tools, 0..) |it, id| {
        try std.testing.expectEqual(id, @backingInt(it));
        const def = it.definition();
        try std.testing.expectEqual(it, def.item);
        try std.testing.expectEqual(it, Item.fromCommand(def.command).?);
        if (def.toggle) |toggle| try std.testing.expectEqual(it, Item.fromCommand(toggle.command).?);
        try std.testing.expect(it.label().len > 0 and messages.tr(def.description).len > 0);
    }
    for (0..max_documents) |i| {
        const it = Item.doc(i);
        try std.testing.expectEqual(i, it.document().?);
        try std.testing.expectEqual(.file, it.icon());
    }
}
