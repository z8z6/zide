//! Machine-local tools. The same fields back settings, launch commands and
//! language server snapshots. Project manifests never select an IDE service.
const std = @import("std");
const Server = @import("languages/registry.zig").Server;
const Str = []const u8;
pub const Paths = []const Str;
pub const Values = std.enums.EnumFieldStruct(Field, Paths, &.{});

pub fn get(values: *const Values, field: Field) Paths {
    inline for (comptime std.meta.tags(Field)) |key| if (key == field) return @field(values, @tagName(key));
    unreachable;
}

pub fn first(paths: Paths) ?Str {
    return if (paths.len > 0) paths[0] else null;
}

pub const Kind = enum { folder, executable, script, jar, dotnet };

pub const Spec = struct {
    kind: Kind = .executable,
    service: ?Server = null,
    // Existing launchers resolve these keys before bundled tools and PATH.
    service_key: ?Str = null,
    // A bare executable name in a user command, never a shell expression.
    command: ?Str = null,
};

pub const Field = enum {
    zig_lib,
    zig_executable,
    c_includes,
    c_system,
    cpp_includes,
    cpp_system,
    java_runtime,
    java_libraries,
    python_executable,
    python_imports,
    python_stubs,

    c_compiler,
    cpp_compiler,
    cmake,
    ctest,
    ninja,
    gradle_home,
    maven_home,
    go,
    rustc,
    cargo,
    dotnet,
    node,
    shell,
    powershell,
    assembler,
    llvm_as,
    llc,
    mlir_opt,
    markdown_tool,
    json_tool,
    csv_tool,
    zss_tool,
    text_tool,

    zig_analyzer,
    clangd,
    cmake_lsp,
    jdtls_home,
    jdtls_java,
    python_node,
    pyright,
    gopls,
    rust_analyzer,
    csharp_ls,
    tsserver,
    typescript_lsp,
    html_node,
    html_lsp,
    css_node,
    css_lsp,
    yaml_node,
    yaml_lsp,
    xml_java,
    lemminx,
    taplo,

    pub fn spec(field: Field) Spec {
        return switch (field) {
            .zig_lib => .{ .kind = .folder, .service = .zig_analyzer },
            .zig_executable => .{ .command = "zig", .service = .zig_analyzer },
            .c_includes, .c_system, .cpp_includes, .cpp_system => .{ .kind = .folder, .service = .clangd },
            .java_runtime => .{ .kind = .folder, .service = .jdtls },
            .java_libraries => .{ .kind = .jar, .service = .jdtls },
            .python_executable => .{ .command = "python", .service = .pyright },
            .python_imports, .python_stubs => .{ .kind = .folder, .service = .pyright },

            .c_compiler => .{ .command = "cc", .service = .clangd },
            .cpp_compiler => .{ .command = "c++", .service = .clangd },
            .cmake => .{ .command = "cmake", .service = .neocmakelsp },
            .ctest => .{ .command = "ctest" },
            .ninja => .{ .command = "ninja" },
            .gradle_home, .maven_home => .{ .kind = .folder },
            .go => .{ .command = "go", .service = .gopls, .service_key = "ZIDE_GO" },
            .rustc => .{ .command = "rustc", .service = .rust_analyzer, .service_key = "RUSTC" },
            .cargo => .{ .command = "cargo", .service = .rust_analyzer, .service_key = "CARGO" },
            .dotnet => .{ .command = "dotnet", .service = .csharp, .service_key = "ZIDE_DOTNET" },
            .node => .{ .command = "node", .service = .typescript, .service_key = "ZIDE_NODE" },
            .shell => .{ .command = "sh" },
            .powershell => .{ .command = "pwsh" },
            .assembler => .{ .command = "nasm" },
            .llvm_as => .{ .command = "llvm-as" },
            .llc => .{ .command = "llc" },
            .mlir_opt => .{ .command = "mlir-opt" },
            .markdown_tool => .{ .command = "pandoc" },
            .json_tool => .{ .command = "jq" },
            .csv_tool => .{ .command = "qsv" },
            .zss_tool => .{ .command = "zss" },
            .text_tool => .{ .command = "text-tool" },

            .zig_analyzer => .{ .service = .zig_analyzer, .service_key = "ZIDE_ZIG_ANALYZER" },
            .clangd => .{ .service = .clangd, .service_key = "ZIDE_CLANGD" },
            .cmake_lsp => .{ .service = .neocmakelsp, .service_key = "ZIDE_NEOCMAKELSP" },
            .jdtls_home => .{ .kind = .folder, .service = .jdtls, .service_key = "ZIDE_JDTLS" },
            .jdtls_java => .{ .service = .jdtls, .service_key = "ZIDE_JAVA" },
            .python_node => .{ .service = .pyright, .service_key = "ZIDE_NODE" },
            .pyright => .{ .kind = .script, .service = .pyright, .service_key = "ZIDE_PYRIGHT" },
            .gopls => .{ .service = .gopls, .service_key = "ZIDE_GOPLS" },
            .rust_analyzer => .{ .service = .rust_analyzer, .service_key = "ZIDE_RUST_ANALYZER" },
            .csharp_ls => .{ .kind = .dotnet, .service = .csharp, .service_key = "ZIDE_CSHARP_LS" },
            .tsserver => .{ .kind = .script, .service = .typescript, .service_key = "ZIDE_TSSERVER" },
            .typescript_lsp => .{ .kind = .script, .service = .typescript, .service_key = "ZIDE_TYPESCRIPT_LSP" },
            .html_node => .{ .service = .html, .service_key = "ZIDE_NODE" },
            .html_lsp => .{ .kind = .script, .service = .html, .service_key = "ZIDE_HTML_LSP" },
            .css_node => .{ .service = .css, .service_key = "ZIDE_NODE" },
            .css_lsp => .{ .kind = .script, .service = .css, .service_key = "ZIDE_CSS_LSP" },
            .yaml_node => .{ .service = .yaml, .service_key = "ZIDE_NODE" },
            .yaml_lsp => .{ .kind = .script, .service = .yaml, .service_key = "ZIDE_YAML_LSP" },
            .xml_java => .{ .service = .lemminx, .service_key = "ZIDE_JAVA" },
            .lemminx => .{ .kind = .jar, .service = .lemminx, .service_key = "ZIDE_LEMMINX" },
            .taplo => .{ .command = "taplo", .service = .taplo, .service_key = "ZIDE_TAPLO" },
        };
    }

    pub fn server(self: Field) ?Server {
        return self.spec().service;
    }
    pub fn multiple(self: Field) bool {
        return switch (self) {
            .c_includes, .c_system, .cpp_includes, .cpp_system, .java_libraries, .python_imports => true,
            else => false,
        };
    }
    pub fn file(self: Field) bool {
        return self.spec().kind != .folder;
    }
};

pub fn validateExtension(field: Field, file: Str) !void {
    const ext = std.fs.path.extension(file);
    const eq = std.ascii.eqlIgnoreCase;
    switch (field.spec().kind) {
        .folder => {},
        .jar => if (!eq(ext, ".jar")) return error.InvalidJavaLibrary,
        .executable => if (!eq(ext, ".exe")) return error.InvalidLanguageExecutable,
        .dotnet => if (!eq(ext, ".exe") and !eq(ext, ".dll")) return error.InvalidDotnetTool,
        // npm also ships extensionless Node entry points under bin/.
        .script => if (ext.len > 0 and !eq(ext, ".js") and !eq(ext, ".mjs") and !eq(ext, ".cjs")) return error.InvalidNodeTool,
    }
}

test "language tools distinguish SDKs, Windows programs and Node scripts" {
    const t = std.testing;
    try t.expect(!Field.java_runtime.file());
    try t.expect(!Field.gradle_home.file());
    try validateExtension(.html_lsp, "vscode-html-language-server");
    try validateExtension(.typescript_lsp, "cli.mjs");
    try validateExtension(.csharp_ls, "server.DLL");
    try t.expectError(error.InvalidNodeTool, validateExtension(.typescript_lsp, "run.cmd"));
    try t.expectError(error.InvalidLanguageExecutable, validateExtension(.go, "go.bat"));
    try t.expectError(error.InvalidDotnetTool, validateExtension(.csharp_ls, "service.cs"));
}
