test {
    _ = @import("editor/analysis.zig");
    _ = @import("workbench/style_reload.zig");
    _ = @import("workbench/git_panel.zig");
    _ = @import("lsp/transport.zig");
    _ = @import("workspace/remote.zig");
    _ = @import("editor/git_lines.zig");
    _ = @import("editor/record_layout/root.zig");
    _ = @import("editor/binary/model.zig");
    _ = @import("workbench/binary/panel.zig");
    _ = @import("build/discovery.zig");
    _ = @import("build/commands.zig");
    _ = @import("build/tools.zig");
    _ = @import("toolchain.zig");
    _ = @import("workbench/preferences/toolchain_panel.zig");
    _ = @import("build/test_report.zig");
    _ = @import("build/launch.zig");
    _ = @import("build/target.zig");
    _ = @import("build/entry.zig");
    _ = @import("project_templates/root.zig");
    _ = @import("workbench/files/new_project.zig");
    _ = @import("workbench/targets/strip.zig");
    _ = @import("workbench/targets/picker.zig");
    _ = @import("workbench/targets/build.zig");
    _ = @import("languages/model.zig");
    _ = @import("debugger/model.zig");
    _ = @import("debugger/session.zig");
    _ = @import("languages/json.zig");
    _ = @import("languages/markdown.zig");
    _ = @import("languages/assembly.zig");
    _ = @import("format/builtin.zig");
    _ = @import("format/edits.zig");
    _ = @import("format/settings.zig");
    _ = @import("format/external.zig");
    _ = @import("format/text.zig");
    _ = @import("workbench/editor/formatting.zig");
    _ = @import("workbench/visualization/test.zig");
    _ = @import("workbench/visualization/markdown_test.zig");
    _ = @import("editor/inheritance.zig");
    _ = @import("editor/definition_marks.zig");
    _ = @import("editor/type_graph.zig");
    _ = @import("editor/options.zig");
    _ = @import("editor/autosave.zig");
    _ = @import("editor/wrapping.zig");
    _ = @import("editor/minimap.zig");
    _ = @import("lsp/protocol.zig");
    _ = @import("lsp/zig_native.zig");
    _ = @import("lsp/zig_modules.zig");
    _ = @import("lsp/zig_c.zig");
    _ = @import("lsp/header_search.zig");
    _ = @import("lsp/related.zig");
    _ = @import("editor/native_symbol.zig");
    _ = @import("lsp/inlay.zig");
    _ = @import("lsp/semantic_tokens.zig");
    _ = @import("lsp/semantic_view.zig");
    _ = @import("lsp/python_calls.zig");
    _ = @import("lsp/hint_view.zig");
    _ = @import("workbench/icons.zig");
    _ = @import("workbench/error_notice.zig");
    _ = @import("lsp/navigation.zig");
    _ = @import("storage/atomic.zig");
    _ = @import("storage/config_file.zig");
    _ = @import("workbench/editor/language.zig");
    _ = @import("workbench/editor/view.zig");
    _ = @import("workbench/editor/preedit.zig");
    _ = @import("workbench/editor/start_page.zig");
    _ = @import("workbench/editor/code_hover.zig");
    _ = @import("editor/inspection.zig");
    _ = @import("editor/hover_format.zig");
    _ = @import("editor/syntax_runs.zig");
    _ = @import("editor/inlay_hints.zig");
    _ = @import("workbench/preferences/language_nav.zig");
    _ = @import("workbench/editor/jump_history.zig");
    _ = @import("workbench/debug/values.zig");
    _ = @import("workbench/debug/panel.zig");
    _ = @import("workbench/preferences/language_panel.zig");
    _ = @import("languages/workspace.zig");
    _ = @import("languages/registry.zig");
    _ = @import("lsp/settings.zig");
    _ = @import("lsp/servers.zig");
    _ = @import("lsp/compilation.zig");
    _ = @import("lsp/manager.zig");
    _ = @import("index/cache.zig");
    _ = @import("index/worker.zig");
    _ = @import("remote/lsp.zig");
    _ = @import("agent/protocol.zig");
    _ = @import("agent_main.zig");
    _ = @import("agent/storage.zig");
    _ = @import("remote/sftp_packet.zig");
    _ = @import("remote/ssh.zig");
    _ = @import("remote/profile.zig");
    _ = @import("remote/path.zig");
    _ = @import("remote/ssh_config.zig");
    _ = @import("net/proxy.zig");
    _ = @import("net/system.zig");
    _ = @import("net/http_connect.zig");
    _ = @import("net/socks5.zig");
    _ = @import("workbench/layout/layer_camera.zig");
    _ = @import("workbench/search/query.zig");
    _ = @import("editor/catalog.zig");
    _ = @import("workbench/commands/shift_tap.zig");
    _ = @import("workbench/session.zig");
    _ = @import("testing/scenario.zig");
    _ = @import("workbench/preferences/cache_panel.zig");
    _ = @import("workbench/picker/directory.zig");
    _ = @import("storage/paths.zig");
    _ = @import("storage/usage.zig");
    _ = @import("workbench/layout/frame.zig");
    _ = @import("workbench/editor/caret.zig");
    _ = @import("workbench/layout/panels.zig");
    _ = @import("workbench/layout/views.zig");
    _ = @import("editor/workspace.zig");
    _ = @import("editor/last_workspace.zig");
    _ = @import("editor/file_problems.zig");
    _ = @import("editor/compiler_diagnostics.zig");
    _ = @import("editor/syntax.zig");
    _ = @import("editor/colors.zig");
    _ = @import("editor/document.zig");
}

test "Win32 custom frame delivers both Alt transitions without native menu handling" {
    const std = @import("std");
    const Win = @import("win");
    const api = Win.api;
    const Probe = struct {
        sequence: u32 = 0,
        fn handle(ctx: *anyopaque, _: *Win.Window, event: Win.Event) !Win.Action {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (event) {
                .key => |k| if (k.virtual_key == api.VK_MENU) {
                    self.sequence = self.sequence * 10 + @as(u32, if (k.action == .press) 1 else if (k.action == .release) 2 else 3);
                },
                .focus_lost => self.sequence = 9,
                else => {},
            }
            return .keep_open;
        }
    };
    var probe = Probe{};
    var window = try Win.Window.init(std.unicode.utf8ToUtf16LeStringLiteral("Alt test"), 480, 320);
    defer window.deinit();
    window.custom_frame = true;
    window.listener = .{ .context = &probe, .handler = Probe.handle };
    _ = api.SetWindowLongPtrW(window.hwnd, api.GWLP_USERDATA, @bitCast(@intFromPtr(&window)));
    _ = api.SendMessageW(window.hwnd, api.WM_SYSKEYDOWN, api.VK_MENU, 0x20380001);
    _ = api.SendMessageW(window.hwnd, api.WM_SYSKEYUP, api.VK_MENU, 0xc0380001);
    try std.testing.expectEqual(12, probe.sequence);
}

test "Win32 virtual keys use the UI library's component key adapters" {
    const t = @import("std").testing;
    const ui = @import("zide_ui");
    const api = @import("win").api;
    try t.expectEqual(.left, ui.keyCode(ui.ColorPicker.Key, api.VK_LEFT).?);
    try t.expectEqual(.page_up, ui.keyCode(ui.Slider.Key, api.VK_PRIOR).?);
    try t.expectEqual(.page_down, ui.FileBrowser.keyCode(api.VK_NEXT).?);
    try t.expectEqual(.delete, ui.keyCode(ui.components.TextField.Edit, api.VK_DELETE).?);
    try t.expect(ui.keyCode(ui.ColorPicker.Key, api.VK_PRIOR) == null);
    try t.expect(ui.keyCode(ui.Slider.Key, api.VK_ESCAPE) == null);
    try t.expect(ui.keyCode(ui.components.TextField.Edit, 'A') == null);
    try t.expect(ui.FileBrowser.keyCode(api.VK_TAB) == null);
}
