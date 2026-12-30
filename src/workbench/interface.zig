const std = @import("std");
const controls = @import("zide_ui").controls;
pub const Dock = @import("layout/panels.zig").Dock;
pub const Host = @import("zide_ui").DockView(Dock);
pub const Kit = controls.Toolkit(Action);
pub const Canvas = Kit.Canvas;
pub const ListHighlight = controls.ListHighlight;
pub const Keycap = controls.Keycap;
pub const Controls = Kit.Controls;
pub const Hit = Kit.Hit;
pub const Rect = controls.Rect;
pub const Point = controls.Point;
pub const Color = controls.Color;
pub const i18n = @import("zide_ui").i18n;
pub const Theme = @import("zide_ui").Theme;
pub const RenderStyle = @import("zide_ui").RenderStyle;
pub const LightMode = @import("zide_ui").Light.Mode;
pub const default_light_mode: LightMode = .focus;
pub const Icon = controls.Icon;
pub const rgb = controls.rgb;
pub const alpha = controls.alpha;
pub const mix = controls.mix;
pub const ink = controls.ink;
pub const sub = controls.sub;
pub const muted = controls.muted;
pub const line = controls.line;
pub const gold = controls.gold;
pub const aqua = controls.aqua;
pub const primary = controls.primary;
pub const accent = controls.accent;
pub const success = controls.success;
pub const sky = controls.sky;
pub const lilac = controls.lilac;
pub const red = controls.red;
pub const surface = controls.surface;
pub const field = controls.field;
pub const edge = controls.edge;
pub const dim = controls.dim;
pub const none = controls.none;
pub const rect = controls.rect;
pub const right = controls.right;
pub const bottom = controls.bottom;
pub const cx = controls.cx;
pub const cy = controls.cy;
pub const f = controls.f;
pub const index = controls.index;
pub const mid = controls.mid;
pub const ease = controls.ease;
pub const damp = controls.damp;

pub const Status = @import("layout/status_layout.zig");
pub const Typography = @import("preferences/typography.zig");
pub const MenuSearch = enum { auto, on, off };
pub const Command = @import("commands/ids.zig").Command;
pub const Scope = enum { all, files, symbols, actions };
pub const Location = struct { open: bool, file: usize, symbol: usize };
pub const ToolbarMenu = @import("zide_ui").ToolbarMenu(Command);
pub const PopupAction = @import("zide_ui").components.popup.Action;

pub const Action = union(enum) {
    view: usize,
    layer: usize,
    layer_preview: usize,
    layer_surface,
    command: Command,
    font_size,
    typography: Typography.Change,
    setting_select: @import("preferences/selector.zig").Field,
    select_row: usize,
    dismiss_select,
    editor_option: @import("../editor/options.zig").Change,
    light_mode: LightMode,
    shortcut: struct { index: usize, op: @import("zide_ui").KeyBinding.Action },
    status: Dock.Item,
    metrics_page: @import("zide_ui").Performance.Page,
    bar_visible: Status.Edge,
    placement: Status.Placement,
    setting: @import("zide_ui").components.SettingsTarget,
    data_path: union(enum) {
        root,
        category: @import("../storage/paths.zig").Category,
        project: usize,
    },
    tab: usize,
    close: usize,
    dock: Host.Action,
    browser: @import("zide_ui").FileBrowser.Action,
    terminal: @import("zide_ui").Terminal.Action,
    remote_open: usize,
    remote_select: usize,
    remote_shell: usize,
    remote_hit: usize,
    remote_tunnel: usize,
    remote_proxy: usize,
    complete: usize,
    language_hit: usize,
    zig_detail: struct { uid: u64, row: usize },
    graph_node: usize,
    graph_step: bool,
    graph_mode: @import("visualization/modes.zig").Kind,
    graph_expand: bool,
    panel_info: @import("panel_info.zig").Kind,
    graph_pan,
    hscroll,
    vscroll,
    entry: usize,
    symbol: usize,
    mark: usize,
    remove_mark: usize,
    issue: usize,
    refresh_problems,
    problems_scroll,
    refactor_scroll,
    refactor_row: usize,
    diagnostic: usize,
    copy_issue: usize,
    copy_output,
    jump_output: usize,
    output_scroll: enum { vertical, horizontal },
    output_tab: @import("../editor/build_job.zig").Tab,
    target_row: usize,
    build_item: @import("targets/build.zig").Action,
    launch_item: @import("targets/launch.zig").Action,
    copy_notification: usize,
    result: usize,
    toolbar: ToolbarMenu.Target,
    search_scope: Scope,
    search_item: @import("search/panel.zig").Action,
    jump: Location,
    gutter: usize,
    related: usize,
    run_entry: usize,
    breakpoint: usize,
    debug_item: @import("debug/panel.zig").Action,
    git: @import("zide_ui").GitPanel.Action,
    fold: usize,
    language_group: @import("preferences/language_nav.zig").Target,
    language_path: @import("../lsp/settings.zig").Change,
    format_setting: @import("preferences/format_panel.zig").Action,
    pref_scroll: @import("preferences/language_nav.zig").Area,
    color_role: @import("../editor/colors.zig").Role,
    color_part: @import("zide_ui").ColorPicker.Part,
    color_opacity,
    color_preset: u24,
    color_bold,
    color_italic,
    color_reset,
    choose_role,
    image_canvas,
    image_action: @import("zide_ui").ImageView.Action,
    binary: @import("binary/panel.zig").Action,
    start_page,
    code,
    map,
    block,

    pub fn focusable(self: Action) bool {
        return switch (self) {
            .block, .image_canvas, .binary, .gutter, .related, .run_entry, .breakpoint, .fold, .pref_scroll, .map, .graph_pan, .hscroll, .vscroll, .output_scroll, .layer_surface, .dismiss_select => false,
            .toolbar => false,
            .refactor_scroll => false,
            .setting => |a| a.focusable(),
            .browser => |a| a.focusable(),
            .terminal => |a| a.focusable(),
            .git => |a| a.focusable(),
            .search_item => |a| a != .scroll,
            .build_item => |item| !item.scroll(),
            .launch_item => |item| !item.scroll(),
            .command => |item| item != .dismiss,
            .dock => |a| a.focusable(),
            else => true,
        };
    }
    pub fn renderStyle(style: RenderStyle) Action {
        return .cmd(switch (style) {
            .mica => .style_mica,
            .matte => .style_matte,
            .minimal => .style_minimal,
        });
    }

    pub fn cmd(c: Command) Action {
        return .{ .command = c };
    }
    pub fn same(a: Action, b: ?Action) bool {
        return b != null and std.meta.eql(a, b.?);
    }
};
