//! One file classification for the editor, indexer, settings and language servers.
//! Keep this module independent of documents, UI and process management.
const std = @import("std");

// The native server accepts only this subset on its command line. Each mode
// uses the name of its language and service, checked when compiling both.
pub const Builtin = enum {
    json,
    markdown,
    assembly,
    shell,
    powershell,
    csv,
    gradle,
    maven,
    mlir,
    mir,
    llvm_ir,

    pub fn language(self: Builtin) Language {
        return switch (self) {
            inline else => |mode| @field(Language, @tagName(mode)),
        };
    }
};

pub const Server = enum {
    clangd,
    jdtls,
    pyright,
    zig_analyzer,
    taplo,
    json,
    html,
    css,
    markdown,
    neocmakelsp,
    lemminx,
    yaml,
    assembly,
    gopls,
    rust_analyzer,
    csharp,
    shell,
    powershell,
    csv,
    typescript,
    gradle,
    maven,
    mlir,
    mir,
    llvm_ir,

    pub fn builtin(comptime self: Server) Builtin {
        if (!@hasField(Builtin, @tagName(self))) @compileError("missing external server handler for " ++ @tagName(self));
        return @field(Builtin, @tagName(self));
    }

    pub fn label(self: Server) []const u8 {
        return switch (self) {
            .clangd => "clangd",
            .jdtls => "Eclipse JDT LS",
            .pyright => "Pyright",
            .zig_analyzer => "zig-analyzer",
            .taplo => "Taplo",
            .html => "VS Code HTML",
            .css => "VS Code CSS",
            .neocmakelsp => "neocmakelsp",
            .lemminx => "LemMinX",
            .yaml => "YAML Language Server",
            .gopls => "gopls",
            .rust_analyzer => "rust-analyzer",
            .csharp => "C# Language Server",
            .typescript => "TypeScript Language Server",
            inline else => |tag| comptime "Zide " ++ tag.builtin().language().label(),
        };
    }
};

const Str = []const u8;
// This exact suffix wins over the ordinary case-insensitive C rule.
const cpp_uppercase = "*.C";
const header_patterns = [_]Str{ "*.h", "*.hh", "*.hpp", "*.hxx", "*.h++", "*.inl", "*.inc", "*.ipp", "*.tpp" };
const javascript_patterns = [_]Str{ "*.js", "*.jsx", "*.mjs", "*.cjs" };

pub const Variant = enum { regular, javascript, jsx, tsx, vue };

const Syntax = enum { native, foreign, source, structured };
const Definition = struct {
    label: Str,
    server: ?Server,
    patterns: []const Str,
    syntax: Syntax,
};

// These tags are also the keys in saved formatter and color preferences.
pub const Language = enum {
    zig,
    zon,
    zss,
    c,
    cpp,
    java,
    python,
    plain,
    toml,
    json,
    html,
    css,
    markdown,
    cmake,
    xml,
    yaml,
    assembly,
    go,
    rust,
    csharp,
    shell,
    powershell,
    csv,
    typescript,
    gradle,
    maven,
    mlir,
    mir,
    llvm_ir,

    fn definition(self: Language) Definition {
        return switch (self) {
            .zig => .{ .label = "Zig", .server = .zig_analyzer, .syntax = .native, .patterns = &.{"*.zig"} },
            .zon => .{ .label = "ZON", .server = .zig_analyzer, .syntax = .native, .patterns = &.{"*.zon"} },
            .zss => .{ .label = "ZSS", .server = null, .syntax = .native, .patterns = &.{"*.zss"} },
            .c => .{ .label = "C", .server = .clangd, .syntax = .foreign, .patterns = &.{"*.c"} },
            .cpp => .{ .label = "C++", .server = .clangd, .syntax = .foreign, .patterns = &([_]Str{ cpp_uppercase, "*.cc", "*.cpp", "*.cxx", "*.c++" } ++ header_patterns ++ [_]Str{ "*.ixx", "*.cppm" }) },
            .java => .{ .label = "Java", .server = .jdtls, .syntax = .foreign, .patterns = &.{"*.java"} },
            .python => .{ .label = "Python", .server = .pyright, .syntax = .foreign, .patterns = &.{ "*.py", "*.pyi", "*.pyw" } },
            .plain => .{ .label = "纯文本", .server = null, .syntax = .native, .patterns = &.{} },
            .toml => .{ .label = "TOML", .server = .taplo, .syntax = .structured, .patterns = &.{"*.toml"} },
            .json => .{ .label = "JSON", .server = .json, .syntax = .structured, .patterns = &.{ "*.json", "*.jsonc" } },
            .html => .{ .label = "HTML", .server = .html, .syntax = .structured, .patterns = &.{ "*.html", "*.htm", "*.vue" } },
            .css => .{ .label = "CSS", .server = .css, .syntax = .structured, .patterns = &.{"*.css"} },
            .markdown => .{ .label = "Markdown", .server = .markdown, .syntax = .structured, .patterns = &.{ "*.md", "*.markdown", "*.mdown", "*.mkd" } },
            .cmake => .{ .label = "CMake", .server = .neocmakelsp, .syntax = .structured, .patterns = &.{ "CMakeLists.txt", "*.cmake", "CMakeLists.txt.in", "*.cmake.in" } },
            .xml => .{ .label = "XML", .server = .lemminx, .syntax = .structured, .patterns = &.{ "*.xml", "*.xsd", "*.xsl", "*.xslt", "*.svg" } },
            .yaml => .{ .label = "YAML", .server = .yaml, .syntax = .structured, .patterns = &.{ "*.yaml", "*.yml" } },
            .assembly => .{ .label = "Assembly", .server = .assembly, .syntax = .structured, .patterns = &.{ "*.asm", "*.s", "*.nasm" } },
            .go => .{ .label = "Go", .server = .gopls, .syntax = .source, .patterns = &.{"*.go"} },
            .rust => .{ .label = "Rust", .server = .rust_analyzer, .syntax = .source, .patterns = &.{"*.rs"} },
            .csharp => .{ .label = "C#", .server = .csharp, .syntax = .source, .patterns = &.{ "*.cs", "*.csx" } },
            .shell => .{ .label = "Shell", .server = .shell, .syntax = .structured, .patterns = &.{ "*.sh", "*.bash", "*.zsh", "*.ksh", ".bashrc", ".bash_profile", ".zshrc", ".profile", ".zprofile", ".bash_login" } },
            .powershell => .{ .label = "PowerShell", .server = .powershell, .syntax = .structured, .patterns = &.{ "*.ps1", "*.psm1", "*.psd1" } },
            .csv => .{ .label = "CSV", .server = .csv, .syntax = .structured, .patterns = &.{ "*.csv", "*.tsv" } },
            .typescript => .{ .label = "TypeScript", .server = .typescript, .syntax = .source, .patterns = &([_]Str{ "*.ts", "*.tsx", "*.mts", "*.cts" } ++ javascript_patterns) },
            .gradle => .{ .label = "Gradle", .server = .gradle, .syntax = .source, .patterns = &.{ "*.gradle", "*.gradle.kts" } },
            .maven => .{ .label = "Maven", .server = .maven, .syntax = .structured, .patterns = &.{ "pom.xml", "*.pom" } },
            .mlir => .{ .label = "MLIR", .server = .mlir, .syntax = .structured, .patterns = &.{"*.mlir"} },
            .mir => .{ .label = "MIR", .server = .mir, .syntax = .structured, .patterns = &.{"*.mir"} },
            .llvm_ir => .{ .label = "LLVM IR", .server = .llvm_ir, .syntax = .structured, .patterns = &.{"*.ll"} },
        };
    }

    pub fn detect(path: Str) Language {
        const name = std.fs.path.basename(path);
        if (names.get(name)) |lang| return lang;
        const ext = std.fs.path.extension(name);
        if (std.mem.eql(u8, ext, cpp_uppercase[1..])) return .cpp;
        if (extensions.get(ext)) |lang| return lang;
        for (compound) |entry| {
            if (std.ascii.endsWithIgnoreCase(name, entry[0])) return entry[1];
        }
        return .plain;
    }

    /// A C++ module interface (.ixx) is a translation unit. The header set
    /// also covers inline and template fragments used by native navigation.
    pub fn isHeader(file: Str) bool {
        const ext = std.fs.path.extension(file);
        for (header_patterns) |pattern| {
            if (std.ascii.eqlIgnoreCase(ext, pattern[1..])) return true;
        }
        return false;
    }

    pub fn patterns(self: Language) []const Str {
        return self.definition().patterns;
    }

    /// The first ordinary suffix is also used for unsaved documents.
    /// Fixed names and the case-sensitive .C exception are detection rules.
    pub fn draftSuffix(comptime self: Language) Str {
        for (self.patterns()) |pattern| {
            if (std.mem.startsWith(u8, pattern, "*.") and !std.mem.eql(u8, pattern, cpp_uppercase)) return pattern[1..];
        }
        @compileError("no draft suffix for " ++ @tagName(self));
    }

    pub fn server(self: Language) ?Server {
        return self.definition().server;
    }

    pub fn usesServer(self: Language) bool {
        return self.server() != null;
    }

    pub fn label(self: Language) Str {
        return self.definition().label;
    }

    /// Variants share editor settings and a server but have distinct icons,
    /// display names or LSP document IDs.
    pub fn variant(self: Language, file: Str) Variant {
        if (self != .typescript and self != .html) return .regular;
        const ext = std.fs.path.extension(file);
        if (self == .html) return if (std.ascii.eqlIgnoreCase(ext, ".vue")) .vue else .regular;
        if (std.ascii.eqlIgnoreCase(ext, ".tsx")) return .tsx;
        if (std.ascii.eqlIgnoreCase(ext, ".jsx")) return .jsx;
        for (javascript_patterns) |pattern| {
            if (std.ascii.eqlIgnoreCase(ext, pattern[1..])) return .javascript;
        }
        return .regular;
    }

    pub fn fileLabel(self: Language, file: Str) Str {
        return switch (self.variant(file)) {
            .javascript, .jsx => "JavaScript",
            .vue => "Vue",
            else => self.label(),
        };
    }

    pub fn structuredSyntax(self: Language) bool {
        return self.definition().syntax == .structured;
    }
    pub fn foreignSyntax(self: Language) bool {
        return self.definition().syntax == .foreign;
    }
    pub fn sourceSyntax(self: Language) bool {
        return self.definition().syntax == .source;
    }
};

// Build lookups at compile time. A workspace scan must not test every pattern
// for every file. Only compound suffixes such as .gradle.kts need a tail match.
const Map = std.StaticStringMapWithEql(Language, std.static_string_map.eqlAsciiIgnoreCase);
const Entry = struct { Str, Language };
const PatternKind = enum { name, extension, compound };
const names = Map.initComptime(entries(.name));
const extensions = Map.initComptime(entries(.extension));
const compound = entries(.compound);

fn entries(comptime kind: PatternKind) []const Entry {
    @setEvalBranchQuota(100_000);
    comptime var count: usize = 0;
    for (std.meta.tags(Language)) |lang| count += lang.patterns().len;
    var result: [count]Entry = undefined;
    var n: usize = 0;
    for (std.meta.tags(Language)) |lang| {
        for (lang.patterns()) |pattern| {
            if (std.mem.eql(u8, pattern, cpp_uppercase)) continue;
            const actual: PatternKind = if (!std.mem.startsWith(u8, pattern, "*.")) .name else if (std.mem.findScalar(u8, pattern[2..], '.') != null) .compound else .extension;
            if (actual != kind) continue;
            const key = if (kind == .name) pattern else pattern[1..];
            for (result[0..n]) |existing| {
                if (std.ascii.eqlIgnoreCase(existing[0], key)) @compileError("duplicate language pattern " ++ pattern);
            }
            result[n] = .{ key, lang };
            n += 1;
        }
    }
    const selected = result[0..n].*;
    return &selected;
}

test "native server modes match registered languages and executable arguments" {
    inline for (comptime std.meta.tags(Builtin)) |mode| {
        const lang = comptime mode.language();
        const server = comptime lang.server().?;
        try std.testing.expectEqual(mode, server.builtin());
        try std.testing.expectEqualStrings("Zide " ++ comptime lang.label(), server.label());
    }
}

test "registered patterns round trip and every server has an editor language" {
    const t = std.testing;
    var covered: std.EnumSet(Server) = .empty;
    for (std.meta.tags(Language)) |lang| {
        if (lang.server()) |service| covered.insert(service);
        for (lang.patterns()) |pattern| try t.expectEqual(lang, Language.detect(pattern));
    }
    try t.expectEqual(std.meta.tags(Server).len, covered.count());
    try t.expect(!Language.detect("layouts/editor.ZSS").usesServer());
    try t.expect(!Language.detect("unknown.ext").usesServer());
}

test "header classification is shared by navigation and compilation" {
    for (header_patterns) |pattern| {
        try std.testing.expect(Language.isHeader(pattern));
        try std.testing.expectEqual(Language.cpp, Language.detect(pattern));
    }
    try std.testing.expect(Language.isHeader("demo.HPP"));
    try std.testing.expect(!Language.isHeader("module.ixx"));
    try std.testing.expect(!Language.isHeader("page.html"));
    try std.testing.expect(!Language.isHeader("source.C"));
}

test "headers share the C++ server and .C is not a C source" {
    const t = std.testing;
    try t.expectEqual(Language.c, Language.detect("impl.c"));
    try t.expectEqual(Language.cpp, Language.detect("impl.C"));
    try t.expectEqual(Server.clangd, Language.detect("Header.HPP").server().?);
    try t.expectEqual(Server.jdtls, Language.detect("Foo.java").server().?);
    try t.expectEqual(Server.pyright, Language.detect("types.pyi").server().?);
    try t.expectEqual(Server.zig_analyzer, Language.detect("main.zig").server().?);
    try t.expectEqual(Server.zig_analyzer, Language.detect("build.zig.zon").server().?);
    try t.expect(Language.detect("README") == .plain);
}

test "markup, build files and configuration formats route to the expected language servers" {
    const t = std.testing;
    const cases = [_]struct { []const u8, Language, Server }{
        .{ "Cargo.TOML", .toml, .taplo },
        .{ "package.json", .json, .json },
        .{ "settings.jsonc", .json, .json },
        .{ "index.html", .html, .html },
        .{ "index.HTM", .html, .html },
        .{ "style.css", .css, .css },
        .{ "readme.MD", .markdown, .markdown },
        .{ "guide.markdown", .markdown, .markdown },
        .{ "tools/CMakeLists.txt", .cmake, .neocmakelsp },
        .{ "CMakeLists.txt.in", .cmake, .neocmakelsp },
        .{ "FindLibrary.cmake", .cmake, .neocmakelsp },
        .{ "config.CMake.in", .cmake, .neocmakelsp },
        .{ "pom.xml", .maven, .maven },
        .{ "build/out.pom", .maven, .maven },
        .{ "notpom.xml", .xml, .lemminx },
        .{ "main.go", .go, .gopls },
        .{ "lower.mlir", .mlir, .mlir },
        .{ "layout.mir", .mir, .mir },
        .{ "input.LL", .llvm_ir, .llvm_ir },
        .{ "lib.rs", .rust, .rust_analyzer },
        .{ "Test.cs", .csharp, .csharp },
        .{ ".bashrc", .shell, .shell },
        .{ "scripts/test.sh", .shell, .shell },
        .{ "Module.psm1", .powershell, .powershell },
        .{ "script.PS1", .powershell, .powershell },
        .{ "rows.csv", .csv, .csv },
        .{ "rows.tsv", .csv, .csv },
        .{ "main.tsx", .typescript, .typescript },
        .{ "main.jsx", .typescript, .typescript },
        .{ "server.JS", .typescript, .typescript },
        .{ "App.vue", .html, .html },
        .{ "lib.d.ts", .typescript, .typescript },
        .{ "build.gradle", .gradle, .gradle },
        .{ "settings.gradle.kts", .gradle, .gradle },
        .{ "schema.xsd", .xml, .lemminx },
        .{ "metadata.yaml", .yaml, .yaml },
        .{ "ci.YML", .yaml, .yaml },
        .{ "data.zon", .zon, .zig_analyzer },
        .{ "data.inc", .cpp, .clangd },
        .{ "start.S", .assembly, .assembly },
        .{ "hello.asm", .assembly, .assembly },
        .{ "hello.nasm", .assembly, .assembly },
    };
    for (cases) |case| {
        const language = Language.detect(case[0]);
        try t.expectEqual(case[1], language);
        try t.expectEqual(case[2], language.server().?);
    }
    try t.expect(Language.detect("otherCMakeLists.txt") == .plain);
    try t.expect(Language.detect("template.in") == .plain);
}
