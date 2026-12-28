//! Wire differences between language servers. Resolve language IDs and
//! server settings independently of file coloring or project configuration.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const wire = @import("protocol.zig");
const Language = @import("../languages/registry.zig").Language;
const Server = @import("../languages/registry.zig").Server;

pub const Providers = struct {
    completion: bool = false,
    formatting: bool = false,
    definition: bool = false,
    declaration: bool = false,
    implementation: bool = false,
    references: bool = false,
    hover: bool = false,
    workspace_symbols: bool = false,
    document_symbols: bool = false,
    links: bool = false,
    pull_diagnostics: bool = false,
    workspace_diagnostics: bool = false,

    pub fn from(caps: Value) Providers {
        const has = wire.supported;
        return .{
            .completion = has(caps, "completionProvider"),
            .formatting = has(caps, "documentFormattingProvider"),
            .definition = has(caps, "definitionProvider"),
            .declaration = has(caps, "declarationProvider"),
            .implementation = has(caps, "implementationProvider"),
            .references = has(caps, "referencesProvider"),
            .hover = has(caps, "hoverProvider"),
            .workspace_symbols = has(caps, "workspaceSymbolProvider"),
            .document_symbols = has(caps, "documentSymbolProvider"),
            .links = has(caps, "documentLinkProvider"),
            .pull_diagnostics = has(caps, "diagnosticProvider"),
            .workspace_diagnostics = has(wire.get(caps, "diagnosticProvider") orelse .null, "workspaceDiagnostics"),
        };
    }
};

pub fn languageId(lang: Language, path: []const u8) []const u8 {
    if (lang == .assembly) return "asm";
    if (lang == .shell) return "shellscript";
    if (lang == .maven) return "xml";
    if (lang == .llvm_ir) return "llvm";
    switch (lang.variant(path)) {
        .tsx => return "typescriptreact",
        .jsx => return "javascriptreact",
        .javascript => return "javascript",
        else => {},
    }
    if (lang == .json and isJsonc(path)) return "jsonc";
    return @tagName(lang);
}

pub fn isJsonc(path: []const u8) bool {
    const name = std.fs.path.basename(path);
    return std.ascii.endsWithIgnoreCase(name, ".jsonc") or
        std.ascii.eqlIgnoreCase(name, "tsconfig.json") or
        std.ascii.eqlIgnoreCase(name, "jsconfig.json");
}

/// Servers use the per-session arena for the whole initialization snapshot.
fn value(a: Allocator, options: anytype) !Value {
    const json = try std.json.Stringify.valueAlloc(a, options, .{});
    return std.json.parseFromSliceLeaky(Value, a, json, .{});
}

pub fn configuration(a: Allocator, server: Server) !Value {
    return switch (server) {
        // Do not download a schema catalog or read a project-specific Taplo
        // configuration on opening a TOML file. Keep parsing and validation.
        .gopls, .rust_analyzer, .csharp, .typescript => @import("extra_servers.zig").configuration(a, server),
        .taplo => value(a, .{ .evenBetterToml = .{
            .taplo = .{ .configFile = .{ .enabled = false } },
            .schema = .{ .enabled = false, .catalogs = &[_][]const u8{} },
        } }),
        .css => value(a, .{ .css = .{ .validate = true } }),
        .html => value(a, .{
            .html = .{ .validate = .{ .styles = true, .scripts = true } },
            .css = .{ .validate = true },
            .javascript = struct {}{},
        }),
        .lemminx => value(a, .{ .xml = .{
            .downloadExternalResources = .{ .enabled = false },
            .validation = .{ .enabled = true, .resolveExternalEntities = false, .noGrammar = "ignore" },
        } }),
        .yaml => value(a, .{ .yaml = .{
            .schemaStore = .{ .enable = false },
            .kubernetesCRDStore = .{ .enable = false },
            .validate = true,
            .format = .{ .enable = true },
            .completion = true,
            .hover = true,
        } }),
        else => .null,
    };
}

pub fn initializationOptions(a: Allocator, server: Server, root_uri: []const u8, settings: Value) !Value {
    return switch (server) {
        .gopls, .rust_analyzer, .csharp, .typescript => @import("extra_servers.zig").initializationOptions(server, settings),
        .jdtls => value(a, .{ .workspaceFolders = .{root_uri}, .settings = settings }),
        .zig_analyzer => wire.get(settings, "zig-analyzer") orelse error.InvalidLanguageSettings,
        .lemminx => value(a, .{ .settings = settings }),
        .html => value(a, .{ .provideFormatter = true, .embeddedLanguages = .{ .css = true, .javascript = true } }),
        .css => value(a, .{ .provideFormatter = true }),
        else => .{ .object = .empty },
    };
}

pub fn pushSettings(server: Server) bool {
    return switch (server) {
        .jdtls, .taplo, .css, .html, .lemminx, .yaml, .gopls, .rust_analyzer, .csharp, .typescript => true,
        else => false,
    };
}

/// Some servers register watchers even without dynamic registration in
/// the advertised client capabilities. The session has one immutable
/// workspace and settings snapshot. Acknowledge only notification methods.
/// Registration never installs an external watcher or runs a command.
pub fn acceptRegistration(method: []const u8, params: Value) bool {
    const items = if (std.mem.eql(u8, method, "client/registerCapability"))
        wire.get(params, "registrations")
    else if (std.mem.eql(u8, method, "client/unregisterCapability"))
        wire.get(params, "unregisterations") orelse wire.get(params, "unregistrations")
    else
        return false;
    const list = items orelse return false;
    if (list != .array or list.array.items.len > 64) return false;
    for (list.array.items) |registration| {
        const name = wire.string(registration, "method") orelse return false;
        if (!std.mem.eql(u8, name, "workspace/didChangeWorkspaceFolders") and
            !std.mem.eql(u8, name, "workspace/didChangeWatchedFiles") and
            !std.mem.eql(u8, name, "workspace/didChangeConfiguration")) return false;
    }
    return true;
}

test "LSP IDs allow JSON comments only for known JSONC documents" {
    const expect = std.testing.expectEqualStrings;
    try expect("jsonc", languageId(.json, "editor.JSONC"));
    try expect("jsonc", languageId(.json, "subdir/tsconfig.json"));
    try expect("json", languageId(.json, "mytsconfig.json"));
    try expect("toml", languageId(.toml, "config.toml"));
    try expect("javascriptreact", languageId(.typescript, "App.JSX"));
    try expect("typescriptreact", languageId(.typescript, "App.tsx"));
    for ([_][]const u8{ "app.js", "lib.cjs", "script.mjs" }) |file| try expect("javascript", languageId(.typescript, file));
    try expect("zon", languageId(.zon, "build.zig.zon"));
    try expect("asm", languageId(.assembly, "main.S"));
}

test "boolean, object and absent providers stay distinct" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const providers = Providers.from(try value(arena.allocator(), .{
        .completionProvider = struct {}{},
        .documentSymbolProvider = true,
        .workspaceSymbolProvider = false,
        .documentLinkProvider = .{ .resolveProvider = false },
    }));
    try t.expect(providers.completion and providers.document_symbols and providers.links);
    try t.expect(!providers.workspace_symbols and !providers.hover and !providers.definition);
}
