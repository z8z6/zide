//! The editor spawns an executable directly. Workspace contents never choose
//! the executable. Tool paths come from the application settings, environment
//! or the installation. Only the child receives cache and temp overrides.
const std = @import("std");
const Paths = @import("../workspace/path.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const path = std.fs.path;
const Env = std.process.Environ.Map;
const compilation = @import("compilation.zig");
const chain = @import("../toolchain.zig");
pub const Server = @import("../languages/registry.zig").Server;
pub const Language = @import("../languages/registry.zig").Language;

pub const Options = struct {
    root: []const u8,
    workspace: ?[]const u8 = null,
    server: Server,
    inherited: *const Env,
    cache: ?[]const u8 = null,
    database: ?[]const u8 = null,
    paths: @import("settings.zig").Values = .{},
    jobs: u8 = 0,
    background: bool = true,
    cancel: ?*const std.Io.Event = null,
};

pub const Launch = struct {
    argv: []const []const u8,
    env: Env,
    cache: []const u8,
    database: ?[]const u8 = null,
    tsserver: ?[]const u8 = null,
};

fn exists(io: std.Io, file: []const u8) bool {
    const stat = Dir.cwd().statFile(io, file, .{}) catch return false;
    return stat.kind == .file;
}

pub fn toolsPath(a: Allocator, io: std.Io, env: *const Env) ![]const u8 {
    if (env.get("ZIDE_LSP_DIR")) |folder| return absolute(a, io, folder);
    const exe = try std.process.executableDirPathAlloc(io, a);
    if (path.dirname(exe)) |parent| {
        if (std.ascii.eqlIgnoreCase(path.basename(exe), "bin") and std.ascii.eqlIgnoreCase(path.basename(parent), "zig-out"))
            return path.resolveAlloc(a, &.{ exe, "..", "..", "tools", "lsp" });
    }
    return path.join(a, &.{ exe, "tools", "lsp" });
}

fn absolute(a: Allocator, io: std.Io, value: []const u8) ![]const u8 {
    if (path.isAbsolute(value)) return path.resolveAlloc(a, &.{value});
    return path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(io, a), value });
}

fn executable(a: Allocator, io: std.Io, env: *const Env, key: []const u8, name: []const u8, preferred: ?[]const u8) ![]const u8 {
    if (env.get(key)) |explicit| {
        if (!path.isAbsolute(explicit) or !exists(io, explicit)) return error.InvalidLanguageToolPath;
        return explicit;
    }
    if (preferred) |file| if (exists(io, file)) return file;
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ';');
    while (dirs.next()) |entry| {
        const dir = std.mem.trim(u8, entry, "\" ");
        if (!path.isAbsolute(dir)) continue;
        const file = try path.join(a, &.{ dir, name });
        if (exists(io, file)) return file;
    }
    return error.LanguageToolNotFound;
}

pub fn jdkVersion(a: Allocator, io: std.Io, home: []const u8) !u32 {
    const data = Dir.cwd().readFileAlloc(io, try path.join(a, &.{ home, "release" }), a, .limited(128 * 1024)) catch return 0;
    const key = "JAVA_VERSION=\"";
    const from = (std.mem.find(u8, data, key) orelse return 0) + key.len;
    var end = from;
    while (end < data.len and std.ascii.isDigit(data[end])) end += 1;
    return std.fmt.parseInt(u32, data[from..end], 10) catch 0;
}

/// LemMinX and JDT LS have different minimum JVM versions. Prefer a compatible
/// sibling of JAVA_HOME without changing Java for the user's build tools.
fn javaRuntime(a: Allocator, io: std.Io, env: *const Env, server: Server) ![]const u8 {
    const minimum: u32 = switch (server) {
        .lemminx => 11,
        .jdtls => 25,
        else => unreachable,
    };
    const home = env.get("JAVA_HOME");
    const preferred = if (home) |dir| if (path.isAbsolute(dir)) try path.join(a, &.{ dir, "bin", "java.exe" }) else null else null;
    const fallback = try executable(a, io, env, "ZIDE_JAVA", "java.exe", preferred);
    if (env.get("ZIDE_JAVA") != null or env.get(if (server == .lemminx) "ZIDE_LEMMINX" else "ZIDE_JDTLS") != null) return fallback;
    const current = path.dirname(path.dirname(fallback) orelse return fallback) orelse return fallback;
    if (try jdkVersion(a, io, current) >= minimum) return fallback;
    const parent = path.dirname(current) orelse return fallback;
    if (!std.ascii.startsWithIgnoreCase(path.basename(current), "jdk")) return fallback;
    const dir = Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return fallback;
    defer dir.close(io);
    var it = dir.iterate();
    var best: u32 = minimum - 1;
    var selected: ?[]const u8 = null;
    while (try it.next(io)) |item| {
        if (item.kind != .directory or !std.ascii.startsWithIgnoreCase(item.name, "jdk")) continue;
        const candidate = try path.join(a, &.{ parent, item.name });
        const version = try jdkVersion(a, io, candidate);
        if (version <= best) continue;
        const file = try path.join(a, &.{ candidate, "bin", "java.exe" });
        if (exists(io, file)) {
            selected = file;
            best = version;
        }
    }
    if (selected) |binary| return binary;
    return if (server == .lemminx) error.Jdk11Required else error.Jdk25Required;
}
fn jarPath(a: Allocator, io: std.Io, home: []const u8) ![]const u8 {
    const plugins = try path.join(a, &.{ home, "plugins" });
    const dir = Dir.cwd().openDir(io, plugins, .{ .iterate = true }) catch return error.JdtlsNotFound;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |item| {
        if (item.kind == .file and std.mem.startsWith(u8, item.name, "org.eclipse.equinox.launcher_") and std.mem.endsWith(u8, item.name, ".jar"))
            return path.join(a, &.{ plugins, item.name });
    }
    return error.JdtlsNotFound;
}

/// Keep bundled services tied to this editor installation. In particular,
/// never search the workspace or PATH for Zide's own service executable.
fn builtinServer(a: Allocator, io: std.Io, env: *const Env) ![]const u8 {
    const exe = env.get("ZIDE_LANG_EXE") orelse try path.join(a, &.{ try std.process.executableDirPathAlloc(io, a), "zide-lang.exe" });
    if (!path.isAbsolute(exe) or !exists(io, exe)) return error.InvalidLanguageToolPath;
    return exe;
}

fn nodeScript(a: Allocator, io: std.Io, env: *const Env, tools: []const u8, server: Server) ![]const u8 {
    const entry: struct { key: []const u8, package: []const u8, script: []const u8 } = switch (server) {
        .html => .{ .key = "ZIDE_HTML_LSP", .package = "vscode-langservers-extracted", .script = "vscode-html-language-server" },
        .css => .{ .key = "ZIDE_CSS_LSP", .package = "vscode-langservers-extracted", .script = "vscode-css-language-server" },
        .yaml => .{ .key = "ZIDE_YAML_LSP", .package = "yaml-language-server", .script = "yaml-language-server" },
        else => unreachable,
    };
    const file = env.get(entry.key) orelse try path.join(a, &.{ tools, "node-1.0.0", "node_modules", entry.package, "bin", entry.script });
    if (!path.isAbsolute(file) or !exists(io, file)) return error.InvalidLanguageToolPath;
    return file;
}

fn installedFile(a: Allocator, io: std.Io, env: *const Env, key: []const u8, parts: []const []const u8) ![]const u8 {
    const file = env.get(key) orelse try path.join(a, parts);
    if (!path.isAbsolute(file) or !exists(io, file)) return error.InvalidLanguageToolPath;
    return file;
}

// A local gopls may have been installed with an SDK outside PATH. Remember
// that SDK in the tools directory, never in a project-provided settings file.
fn goEnvironment(a: Allocator, io: std.Io, env: *Env, home: []const u8, cache: []const u8) !void {
    const marker = try path.join(a, &.{ home, "go-root.txt" });
    const root = env.get("GOROOT") orelse blk: {
        const bytes = Dir.cwd().readFileAlloc(io, marker, a, .limited(32768)) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => break :blk "",
            else => return err,
        };
        break :blk std.mem.trim(u8, bytes, "\r\n ");
    };
    const preferred = if (path.isAbsolute(root)) try path.join(a, &.{ root, "bin", "go.exe" }) else null;
    const go = try executable(a, io, env, "ZIDE_GO", "go.exe", preferred);
    const bin = path.dirname(go) orelse return error.InvalidLanguageToolPath;
    const sdk = path.dirname(bin) orelse return error.InvalidLanguageToolPath;
    try env.put("PATH", try std.fmt.allocPrint(a, "{s};{s}", .{ bin, env.get("PATH") orelse "" }));
    try env.put("GOROOT", sdk);
    try env.put("GOENV", "off");
    try env.put("GOTOOLCHAIN", "local");
    try env.put("GOPROXY", "off");
    try env.put("GOTELEMETRYDIR", try path.join(a, &.{ cache, "telemetry" }));
    try env.put("GOCACHE", try path.join(a, &.{ cache, "build" }));
    try env.put("GOPLSCACHE", try path.join(a, &.{ cache, "index" }));
    if (env.get("GOPATH") == null) try env.put("GOPATH", try path.join(a, &.{ cache, "go" }));
}

fn dotnetEnvironment(a: Allocator, env: *Env, profile: []const u8, cache: []const u8) !void {
    for ([_][]const u8{ "DOTNET_CLI_HOME", "USERPROFILE", "HOME" }) |key| try env.put(key, profile);
    for ([_][]const u8{ "DOTNET_CLI_TELEMETRY_OPTOUT", "DOTNET_NOLOGO", "DOTNET_SKIP_FIRST_TIME_EXPERIENCE", "DOTNET_CLI_WORKLOAD_UPDATE_NOTIFY_DISABLE" }) |key| try env.put(key, "1");
    for ([_][]const u8{ "DOTNET_GENERATE_ASPNET_CERTIFICATE", "DOTNET_ADD_GLOBAL_TOOLS_TO_PATH" }) |key| try env.put(key, "false");
    for ([_][]const u8{ "NUGET_HTTP_CACHE_PATH", "NUGET_SCRATCH", "NUGET_PLUGINS_CACHE_PATH" }) |key|
        try env.put(key, try path.join(a, &.{ profile, key }));
    if (env.get("NUGET_PACKAGES") == null) try env.put("NUGET_PACKAGES", try path.join(a, &.{ profile, "packages" }));
    // SDK-style design-time evaluation generates assembly attributes and an
    // editorconfig. Keep these per-project outputs with the language cache,
    // while retaining access to existing obj/project.assets.json files.
    try env.put("ArtifactsPath", try path.join(a, &.{ cache, "artifacts" }));
    if (env.get("MSBuildProjectExtensionsPath") == null) try env.put("MSBuildProjectExtensionsPath", "obj");
    try env.put("DefaultItemExcludes", try std.fmt.allocPrint(a, "{s};**/.zide/**;**/obj/**;**/bin/**", .{env.get("DefaultItemExcludes") orelse ""}));
}

fn applyTools(a: Allocator, io: std.Io, env: *Env, server: Server, paths: *const chain.Values) !void {
    for (std.meta.tags(chain.Field)) |field| {
        const spec = field.spec();
        if (spec.service != server) continue;
        const value = chain.first(chain.get(paths, field)) orelse continue;
        // The project JDK, Zig and Python paths are already supplied via
        // initialize. The JDT LS JVM is deliberately independent of the JDK.
        if (spec.service_key == null and field != .cmake) continue;
        if (field.file() and (!path.isAbsolute(value) or !exists(io, value))) return error.InvalidLanguageToolPath;
        if (spec.service_key) |key| try env.put(key, value);
        switch (field) {
            .rustc, .cargo, .cmake, .dotnet => {
                const dir = path.dirname(value) orelse return error.InvalidLanguageToolPath;
                try env.put("PATH", try std.fmt.allocPrint(a, "{s};{s}", .{ dir, env.get("PATH") orelse "" }));
            },
            else => {},
        }
    }
}

pub fn prepare(a: Allocator, io: std.Io, opts: Options) !Launch {
    if (opts.server == .jdtls) {
        const data = opts.cache orelse return error.JavaWorkspaceOverlapsProject;
        if (Paths.contains(opts.root, data)) return error.JavaWorkspaceOverlapsProject;
    }
    const tools = try toolsPath(a, io, opts.inherited);
    const cache = try path.join(a, &.{ opts.cache orelse try path.join(a, &.{ opts.root, ".zide", "cache", "lsp" }), @tagName(opts.server) });
    const temp = try path.join(a, &.{ cache, "temp" });
    const profile = try path.join(a, &.{ cache, "profile" });
    try Dir.cwd().createDirPath(io, temp);
    try Dir.cwd().createDirPath(io, profile);
    var env = try opts.inherited.clone(a);
    try applyTools(a, io, &env, opts.server, &opts.paths);
    for ([_][]const u8{ "TEMP", "TMP" }) |key| try env.put(key, temp);
    for ([_][]const u8{ "LOCALAPPDATA", "APPDATA", "XDG_CACHE_HOME" }) |key| try env.put(key, profile);
    var args: std.ArrayList([]const u8) = .empty;
    var database: ?[]const u8 = null;
    var tsserver: ?[]const u8 = null;
    switch (opts.server) {
        .gopls => {
            const home = try path.join(a, &.{ tools, "gopls-0.23.0" });
            const binary = try executable(a, io, &env, "ZIDE_GOPLS", "gopls.exe", try path.join(a, &.{ home, "gopls.exe" }));
            try goEnvironment(a, io, &env, home, cache);
            try args.appendSlice(a, &.{ binary, "serve" });
        },
        .rust_analyzer => {
            const binary = try executable(a, io, &env, "ZIDE_RUST_ANALYZER", "rust-analyzer.exe", try path.join(a, &.{ tools, "rust-analyzer-2026-12-21", "rust-analyzer.exe" }));
            try env.put("CARGO_NET_OFFLINE", "true");
            try env.put("CARGO_TARGET_DIR", try path.join(a, &.{ cache, "target" }));
            try env.put("RUSTUP_AUTO_INSTALL", "0");
            try env.put("RUSTUP_NO_UPDATE_CHECK", "1");
            try args.append(a, binary);
        },
        .csharp => {
            const file = try installedFile(a, io, &env, "ZIDE_CSHARP_LS", &.{ tools, "csharp-ls-0.28.0", "tools", "net10.0", "any", "CSharpLanguageServer.dll" });
            if (std.ascii.endsWithIgnoreCase(file, ".dll")) {
                const dotnet = try executable(a, io, &env, "ZIDE_DOTNET", "dotnet.exe", null);
                try env.put("DOTNET_ROOT", path.dirname(dotnet) orelse return error.InvalidLanguageToolPath);
                try args.append(a, dotnet);
            }
            try dotnetEnvironment(a, &env, profile, cache);
            try args.append(a, file);
        },
        .typescript => {
            const node = try executable(a, io, &env, "ZIDE_NODE", "node.exe", null);
            const script = try installedFile(a, io, &env, "ZIDE_TYPESCRIPT_LSP", &.{ tools, "typescript-language-server-6.1.0", "lib", "cli.mjs" });
            const compiler = try installedFile(a, io, &env, "ZIDE_TSSERVER", &.{ tools, "typescript-6.0.3", "lib", "tsserver.js" });
            const ts_lib = path.dirname(compiler) orelse return error.InvalidLanguageToolPath;
            const ts_root = path.dirname(ts_lib) orelse return error.InvalidLanguageToolPath;
            if (!exists(io, try path.join(a, &.{ ts_root, "package.json" }))) return error.InvalidLanguageToolPath;
            tsserver = compiler;
            try env.put("NODE_COMPILE_CACHE", try path.join(a, &.{ cache, "node" }));
            try args.appendSlice(a, &.{ node, script, "--stdio" });
        },
        .taplo => {
            const binary = try executable(a, io, &env, "ZIDE_TAPLO", "taplo.exe", try path.join(a, &.{ tools, "taplo-0.10.0", "taplo.exe" }));
            try args.appendSlice(a, &.{ binary, "lsp", "--cache-path", cache, "--no-auto-config", "stdio" });
        },
        .neocmakelsp => {
            const binary = try executable(a, io, &env, "ZIDE_NEOCMAKELSP", "neocmakelsp.exe", try path.join(a, &.{ tools, "neocmakelsp-0.12.1", "neocmakelsp.exe" }));
            try args.appendSlice(a, &.{ binary, "stdio" });
        },
        .lemminx => {
            const jar = env.get("ZIDE_LEMMINX") orelse try path.join(a, &.{ tools, "lemminx-0.40.1", "org.eclipse.lemminx-0.40.1-uber.jar" });
            if (!path.isAbsolute(jar) or !exists(io, jar)) return error.InvalidLanguageToolPath;
            const java = try javaRuntime(a, io, &env, opts.server);
            try args.appendSlice(a, &.{
                java,
                "-Dfile.encoding=UTF-8",
                "-Xms32m",
                "-Xmx384m",
                "-XX:ActiveProcessorCount=4",
                "-Djavax.xml.accessExternalDTD=",
                "-Djavax.xml.accessExternalSchema=",
                "-Djavax.xml.accessExternalStylesheet=",
                try std.fmt.allocPrint(a, "-Duser.home={s}", .{profile}),
                try std.fmt.allocPrint(a, "-Djava.io.tmpdir={s}", .{temp}),
                "-jar",
                jar,
            });
        },
        .html, .css, .yaml => {
            const node = try executable(a, io, &env, "ZIDE_NODE", "node.exe", null);
            const script = try nodeScript(a, io, &env, tools, opts.server);
            try env.put("NODE_COMPILE_CACHE", try path.join(a, &.{ cache, "node" }));
            try args.appendSlice(a, &.{ node, script, "--stdio" });
        },
        .zig_analyzer => {
            const binary = try executable(a, io, &env, "ZIDE_ZIG_ANALYZER", "zig-analyzer.exe", try path.join(a, &.{ tools, "zig-analyzer-0.9.1", "zig-analyzer.exe" }));
            for ([_]struct { key: []const u8, folder: []const u8 }{
                .{ .key = "ZIG_GLOBAL_CACHE_DIR", .folder = "global" },
                .{ .key = "ZIG_LOCAL_CACHE_DIR", .folder = "local" },
            }) |entry| {
                const dir = try path.join(a, &.{ cache, entry.folder });
                try Dir.cwd().createDirPath(io, dir);
                try env.put(entry.key, dir);
            }
            try args.appendSlice(a, &.{ binary, "--stdio" });
        },
        .clangd => {
            const binary = try executable(a, io, &env, "ZIDE_CLANGD", "clangd.exe", try path.join(a, &.{ tools, "clangd_23.1.0", "bin", "clangd.exe" }));
            const db = opts.database orelse opts.inherited.get("ZIDE_COMPILE_COMMANDS_DIR");
            database = try compilation.prepare(a, io, .{ .root = opts.root, .explicit = if (db) |value| try absolute(a, io, value) else null, .cancel = opts.cancel, .paths = opts.paths, .env = &env }, cache);
            // In particular, cl.exe commands from Ninja omit the INCLUDE
            // environment supplied by the Visual Studio developer shell.
            const msvc = @import("../build/msvc.zig");
            const driver = @import("settings.zig").first(opts.paths.cpp_compiler) orelse "";
            if (driver.len == 0 or msvc.isDriver(driver)) _ = try msvc.apply(a, io, &env, driver, false);
            const cores = std.Thread.getCpuCount() catch 4;
            const jobs = if (opts.jobs != 0) @as(usize, opts.jobs) else std.math.clamp(cores / 2, 1, 8);
            // The interactive list has its own display cap. Refactoring must
            // receive the entire result, even across more than 50 files.
            try args.appendSlice(a, &.{ binary, "--limit-references=0", "--rename-file-limit=0" });
            try args.appendSlice(a, &.{ "--enable-config=0", "--clang-tidy=0", "--header-insertion=never", "--background-index-priority=low", "--log=error", try std.fmt.allocPrint(a, "-j={d}", .{jobs}), if (opts.background) "--background-index" else "--background-index=0", try std.fmt.allocPrint(a, "--compile-commands-dir={s}", .{cache}) });
        },
        .pyright => {
            const node = try executable(a, io, &env, "ZIDE_NODE", "node.exe", null);
            const script = env.get("ZIDE_PYRIGHT") orelse try path.join(a, &.{ tools, "pyright-1.1.414", "langserver.index.js" });
            if (!path.isAbsolute(script) or !exists(io, script)) return error.PyrightNotFound;
            try env.put("PYTHONPYCACHEPREFIX", temp);
            try env.put("NODE_COMPILE_CACHE", try path.join(a, &.{ cache, "node" }));
            try args.appendSlice(a, &.{ node, script, "--stdio" });
        },
        .jdtls => {
            const home = env.get("ZIDE_JDTLS") orelse try path.join(a, &.{ tools, "jdtls-1.64.0" });
            if (!path.isAbsolute(home)) return error.InvalidLanguageToolPath;
            const java = try javaRuntime(a, io, &env, opts.server);
            const launcher = try jarPath(a, io, home);
            const config = try path.join(a, &.{ cache, "config_win" });
            const cwd = Dir.cwd();
            try cwd.createDirPath(io, config);
            _ = try cwd.updateFile(io, try path.join(a, &.{ home, "config_win", "config.ini" }), cwd, try path.join(a, &.{ config, "config.ini" }), .{});
            try args.appendSlice(a, &.{ java, "-Declipse.application=org.eclipse.jdt.ls.core.id1", "-Dosgi.bundles.defaultStartLevel=4", "-Declipse.product=org.eclipse.jdt.ls.core.product", "-Djava.import.generatesMetadataFilesAtProjectRoot=false", "-Dfile.encoding=UTF-8", "-Xms64m", "-Xmx1536m", "-XX:ActiveProcessorCount=4", try std.fmt.allocPrint(a, "-Duser.home={s}", .{profile}), try std.fmt.allocPrint(a, "-Djava.io.tmpdir={s}", .{temp}), "--add-modules=ALL-SYSTEM", "--add-opens", "java.base/java.util=ALL-UNNAMED", "--add-opens", "java.base/java.lang=ALL-UNNAMED", "-jar", launcher, "-configuration", config, "-data", try path.join(a, &.{ cache, "workspace-v2" }) });
        },
        inline else => |service| {
            const mode = comptime service.builtin();
            const binary = try builtinServer(a, io, &env);
            try args.appendSlice(a, &.{ binary, "--" ++ @tagName(mode) });
        },
    }
    return .{ .argv = args.items, .env = env, .cache = cache, .database = database, .tsserver = tsserver };
}

test "language server launch uses trusted SDK paths and isolates child caches" {
    const t = std.testing;
    var folder = t.tmpDir(.{});
    defer folder.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try folder.dir.realPathFileAlloc(t.io, ".", a);
    try folder.dir.createDirPath(t.io, "sdk/bin");
    for ([_][]const u8{ "sdk/bin/go.exe", "sdk/package.json", "sdk/bin/tsserver.js" }) |file|
        try folder.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    const sdk = try path.join(a, &.{ root, "sdk" });
    const bin = try path.join(a, &.{ sdk, "bin", "go.exe" });
    const tsserver = try path.join(a, &.{ sdk, "bin", "tsserver.js" });
    // No tool is executed. The stubs stand in for the absolute entry points.
    var env = Env.init(a);
    try env.put("ZIDE_LSP_DIR", root);
    try env.put("TEMP", "original");
    try env.put("NUGET_PACKAGES", "existing");
    for ([_][]const u8{ "ZIDE_GO", "ZIDE_GOPLS", "ZIDE_RUST_ANALYZER", "ZIDE_CSHARP_LS", "ZIDE_NODE", "ZIDE_TYPESCRIPT_LSP" }) |key|
        try env.put(key, bin);
    try env.put("ZIDE_TSSERVER", "node_modules/typescript/lib/tsserver.js");
    try t.expectError(error.InvalidLanguageToolPath, prepare(a, t.io, .{ .root = root, .server = .typescript, .inherited = &env }));
    try env.put("ZIDE_TSSERVER", tsserver);
    for ([_]Server{ .gopls, .rust_analyzer, .csharp, .typescript }) |server| {
        const launch = try prepare(a, t.io, .{ .root = root, .server = server, .inherited = &env });
        try t.expectEqualStrings(bin, launch.argv[0]);
        try t.expectEqualStrings(try path.join(a, &.{ root, ".zide", "cache", "lsp", @tagName(server) }), launch.cache);
        try t.expectEqualStrings(try path.join(a, &.{ launch.cache, "temp" }), launch.env.get("TEMP").?);
        switch (server) {
            .gopls => {
                try t.expectEqualStrings(sdk, launch.env.get("GOROOT").?);
                try t.expectEqualStrings("off", launch.env.get("GOPROXY").?);
            },
            .rust_analyzer => try t.expectEqualStrings("true", launch.env.get("CARGO_NET_OFFLINE").?),
            .csharp => {
                try t.expectEqualStrings("existing", launch.env.get("NUGET_PACKAGES").?);
                try t.expectEqualStrings(try path.join(a, &.{ launch.cache, "artifacts" }), launch.env.get("ArtifactsPath").?);
            },
            .typescript => try t.expectEqualStrings(tsserver, launch.tsserver.?),
            else => unreachable,
        }
    }
    try t.expectEqualStrings("original", env.get("TEMP").?);
    try t.expect(env.get("GOROOT") == null and env.get("ArtifactsPath") == null and env.get("CARGO_NET_OFFLINE") == null);
}

test "toolchain paths override only the requested service and leave the host environment alone" {
    const t = std.testing;
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try temp.dir.realPathFileAlloc(t.io, ".", a);
    const names = [_][]const u8{ "html node.exe", "css node.exe", "html.js", "css-server", "rustc.exe", "cargo.exe", "ra.exe" };
    var values: [names.len][]const u8 = undefined;
    for (names, &values) |name, *entry| {
        try temp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });
        entry.* = try path.join(a, &.{ root, name });
    }
    var env = Env.init(a);
    try env.put("ZIDE_LSP_DIR", root);
    try env.put("ZIDE_NODE", "unavailable");
    const paths: chain.Values = .{
        .html_node = values[0..1],
        .css_node = values[1..2],
        .html_lsp = values[2..3],
        .css_lsp = values[3..4],
        .rustc = values[4..5],
        .cargo = values[5..6],
        .rust_analyzer = values[6..7],
    };
    for ([_]Server{ .html, .css }, 0..) |server, i| {
        const launched = try prepare(a, t.io, .{ .root = root, .server = server, .inherited = &env, .paths = paths });
        try t.expectEqualStrings(values[i], launched.argv[0]);
        try t.expectEqualStrings(values[i + 2], launched.argv[1]);
        try t.expect(launched.env.get("RUSTC") == null);
    }
    const rust = try prepare(a, t.io, .{ .root = root, .server = .rust_analyzer, .inherited = &env, .paths = paths });
    try t.expectEqualStrings(values[6], rust.argv[0]);
    try t.expectEqualStrings(values[4], rust.env.get("RUSTC").?);
    try t.expectEqualStrings(values[5], rust.env.get("CARGO").?);
    try t.expectEqualStrings("unavailable", env.get("ZIDE_NODE").?);
    try t.expect(env.get("CARGO") == null and env.get("PATH") == null);
}

test "Java data cannot use the source folder or a child with alternate slashes" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    for ([_]?[]const u8{ null, "e:/project/java", "E:/PROJECT\\java/data" }) |data| {
        try t.expectError(error.JavaWorkspaceOverlapsProject, prepare(t.allocator, t.io, .{
            .root = "E:\\Project\\Java",
            .server = .jdtls,
            .cache = data,
            .inherited = &env,
        }));
    }
}
