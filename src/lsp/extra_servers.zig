//! Session-local defaults for SDK-backed language servers. These values are
//! immutable for one launch. Editor files cannot select an executable or SDK.
const std = @import("std");
const wire = @import("protocol.zig");
const Server = @import("../languages/registry.zig").Server;
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

fn value(a: Allocator, options: anytype) !Value {
    const bytes = try std.json.Stringify.valueAlloc(a, options, .{});
    return std.json.parseFromSliceLeaky(Value, a, bytes, .{});
}

pub fn configuration(a: Allocator, server: Server) !Value {
    return switch (server) {
        .gopls => value(a, .{ .gopls = .{
            .directoryFilters = .{ "-**/node_modules", "-**/.zide", "-**/.zig-cache", "-**/zig-out" },
            .hints = .{ .parameterNames = true, .assignVariableTypes = true, .rangeVariableTypes = true },
            .staticcheck = false,
            .vulncheck = "Off",
        } }),
        .rust_analyzer => value(a, .{
            .@"rust-analyzer" = .{
                // Missing or stale lockfiles fall back to metadata without dependencies.
                // Cargo must never create or rewrite a lockfile simply to open a tab.
                .cargo = .{ .buildScripts = .{ .enable = false }, .allTargets = false, .metadataExtraArgs = .{"--locked"} },
                .cachePriming = .{ .numThreads = 4 },
                .procMacro = .{ .enable = false },
                .checkOnSave = false,
                .inlayHints = .{ .parameterHints = .{ .enable = true }, .typeHints = .{ .enable = true } },
                .files = .{ .excludeDirs = .{ ".zide", ".zig-cache", "zig-out" } },
            },
        }),
        .csharp => value(a, .{ .csharp = .{
            .applyFormattingOptions = true,
            .analyzersEnabled = false,
            .useMetadataUris = false,
            .debug = .{ .solutionLoadDelay = 100 },
        } }),
        .typescript => value(a, .{
            .typescript = .{
                .inlayHints = ts_hints,
                .format = .{ .enable = true },
            },
            .formattingOptions = .{ .tabSize = 4, .insertSpaces = true },
        }),
        else => unreachable,
    };
}

pub fn initializationOptions(server: Server, settings: Value) !Value {
    const section = switch (server) {
        .gopls => "gopls",
        .rust_analyzer => "rust-analyzer",
        .csharp, .typescript => return .{ .object = .empty },
        else => unreachable,
    };
    return wire.get(settings, section) orelse error.InvalidLanguageSettings;
}

const ts_hints = .{
    .includeInlayParameterNameHints = "all",
    .includeInlayVariableTypeHints = true,
    .includeInlayVariableTypeHintsWhenTypeMatchesName = false,
    .includeInlayFunctionLikeReturnTypeHints = true,
    .includeInlayFunctionParameterTypeHints = true,
};

/// Explicitly select Zide's TypeScript compiler before the Node server can
/// look up a workspace-provided tsserver.js. Disable automatic @types fetches.
pub fn bindTypeScript(a: Allocator, options: *Value, tsserver: []const u8) !void {
    if (!std.fs.path.isAbsolute(tsserver)) return error.InvalidLanguageToolPath;
    options.* = try value(a, .{
        .tsserver = .{ .path = tsserver, .useSyntaxServer = "never" },
        .disableAutomaticTypingAcquisition = true,
        .preferences = ts_hints,
    });
}

test "language server startup settings keep indexing separate from builds" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Server{ .gopls, .rust_analyzer, .csharp, .typescript }) |server| {
        const settings = try configuration(a, server);
        var opts = try initializationOptions(server, settings);
        switch (server) {
            .gopls => try t.expect(wire.get(opts, "hints") != null),
            .rust_analyzer => {
                try t.expect(!wire.get(opts, "checkOnSave").?.bool);
                try t.expect(!wire.get(wire.get(opts, "procMacro").?, "enable").?.bool);
                try t.expect(!wire.get(wire.get(wire.get(opts, "cargo").?, "buildScripts").?, "enable").?.bool);
                const args = wire.get(wire.get(opts, "cargo").?, "metadataExtraArgs").?;
                try t.expectEqualStrings("--locked", args.array.items[0].string);
            },
            .csharp => try t.expect(!wire.get(wire.get(settings, "csharp").?, "analyzersEnabled").?.bool),
            .typescript => {
                try t.expectError(error.InvalidLanguageToolPath, bindTypeScript(a, &opts, "node_modules/tsserver.js"));
                const file = "E:\\zide test\\typescript\\lib\\tsserver.js";
                try bindTypeScript(a, &opts, file);
                try t.expectEqualStrings(file, wire.string(wire.get(opts, "tsserver").?, "path").?);
                try t.expect(wire.get(opts, "disableAutomaticTypingAcquisition").?.bool);
            },
            else => unreachable,
        }
    }
}
