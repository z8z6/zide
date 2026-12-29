//! Per-language views of shared tools. For example, C and C++ use distinct
//! compilers but edit the same CMake and clangd settings.
const std = @import("std");
const tools = @import("../../toolchain.zig");
const Lang = @import("../../languages/registry.zig").Language;
const Field = tools.Field;
const Canvas = @import("../interface.zig").Canvas;

pub fn fields(lang: Lang) []const Field {
    return switch (lang) {
        .zig, .zon => &.{ .zig_executable, .zig_lib, .zig_analyzer },
        .c => &.{ .c_compiler, .clangd, .cmake, .ctest, .ninja },
        .cpp => &.{ .cpp_compiler, .clangd, .cmake, .ctest, .ninja },
        .cmake => &.{ .cmake, .ctest, .ninja, .c_compiler, .cpp_compiler, .cmake_lsp },
        .java => &.{ .java_runtime, .gradle_home, .maven_home, .jdtls_java, .jdtls_home },
        .gradle => &.{ .gradle_home, .java_runtime },
        .maven => &.{ .maven_home, .java_runtime },
        .python => &.{ .python_executable, .pyright, .python_node },
        .go => &.{ .go, .gopls },
        .rust => &.{ .rustc, .cargo, .rust_analyzer },
        .csharp => &.{ .dotnet, .csharp_ls },
        .typescript => &.{ .node, .tsserver, .typescript_lsp },
        .html => &.{ .html_node, .html_lsp },
        .css => &.{ .css_node, .css_lsp },
        .yaml => &.{ .yaml_node, .yaml_lsp },
        .toml => &.{.taplo},
        .xml => &.{ .xml_java, .lemminx },
        .shell => &.{.shell},
        .powershell => &.{.powershell},
        .assembly => &.{.assembler},
        .mlir => &.{.mlir_opt},
        .mir => &.{.llc},
        .llvm_ir => &.{ .llvm_as, .llc },
        .markdown => &.{.markdown_tool},
        .json => &.{.json_tool},
        .csv => &.{.csv_tool},
        .zss => &.{.zss_tool},
        .plain => &.{.text_tool},
    };
}

pub fn title(field: Field) []const u8 {
    return switch (field) {
        .zig_lib => "标准库目录",
        .zig_executable => "Zig 可执行文件",
        .c_includes, .cpp_includes => "头文件搜索路径",
        .c_system, .cpp_system => "系统头文件路径",
        .java_runtime => "项目 JDK",
        .java_libraries => "依赖库",
        .python_executable => "Python 解释器",
        .python_imports => "模块搜索路径",
        .python_stubs => "类型存根目录",
        .c_compiler => "C 编译器",
        .cpp_compiler => "C++ 编译器",
        .cmake => "CMake",
        .ctest => "CTest",
        .ninja => "Ninja",
        .gradle_home => "Gradle 安装目录",
        .maven_home => "Maven 安装目录",
        .go => "Go",
        .rustc => "Rust 编译器",
        .cargo => "Cargo",
        .dotnet => ".NET CLI",
        .node, .html_node, .css_node, .python_node, .yaml_node => "Node.js",
        .shell => "Shell 解释器",
        .powershell => "PowerShell",
        .assembler => "汇编器",
        .llvm_as => "llvm-as",
        .llc => "llc",
        .mlir_opt => "mlir-opt",
        .markdown_tool => "Markdown 转换工具",
        .json_tool => "JSON 处理工具",
        .csv_tool => "CSV 处理工具",
        .zss_tool => "ZSS 工具",
        .text_tool => "文本处理工具",
        .zig_analyzer => "zig-analyzer",
        .clangd => "clangd",
        .cmake_lsp => "neocmakelsp",
        .jdtls_home => "Eclipse JDT LS",
        .jdtls_java, .xml_java => "语言服务 Java 运行时",
        .pyright => "Pyright",
        .gopls => "gopls",
        .rust_analyzer => "rust-analyzer",
        .csharp_ls => "C# Language Server",
        .tsserver => "TypeScript SDK",
        .typescript_lsp => "TypeScript Language Server",
        .html_lsp => "HTML Language Server",
        .css_lsp => "CSS Language Server",
        .yaml_lsp => "YAML Language Server",
        .lemminx => "LemMinX",
        .taplo => "Taplo",
    };
}

pub fn hint(c: Canvas, field: Field) ![]const u8 {
    const info = field.spec();
    return c.tr(switch (field) {
        .zig_lib => "选择含有 std/std.zig 的 lib 目录，也可以直接选择 std",
        .zig_executable => "用于 Zig Build、语法检查和 zig-analyzer",
        .c_includes, .cpp_includes => "附加到当前语言的头文件搜索列表（-I）",
        .c_system, .cpp_system => "标准库、平台 SDK 和第三方系统头文件（-isystem）",
        .java_runtime => "项目 JDK，供 Java、Gradle 和 Maven 共用",
        .java_libraries => "为普通 Java 源码目录添加外部 JAR 文件",
        .python_executable => "选择 python.exe，也可以使用虚拟环境中的解释器",
        .python_imports => "添加包含 Python 包或模块的目录",
        .python_stubs => "选择存放 .pyi 文件的目录",
        .c_compiler => "新 CMake 配置使用 CC，缺少编译数据库时用于 C 分析",
        .cpp_compiler => "新 CMake 配置使用 CXX，缺少编译数据库时用于 C++ 分析",
        .cmake => "用于项目配置和构建，与 C、C++ 共用",
        .ctest => "用于发现和运行 CMake 测试",
        .ninja => "用于新 Ninja 构建目录，已有目录沿用 CMake 缓存",
        .gradle_home => "选择 Gradle 发行版根目录，优先使用项目 Wrapper",
        .maven_home => "选择包含 bin/mvn.cmd 的 Maven 根目录",
        .go => "选择 Go SDK 的 bin/go.exe，同时供 gopls 使用",
        .rustc => "选择 rustc.exe，同时供 Cargo 和 rust-analyzer 使用",
        .cargo => "选择 cargo.exe，同时供 rust-analyzer 使用",
        .dotnet => "选择 dotnet.exe，同时供 C# 语言服务使用",
        .node => "选择用于 TypeScript 和 node 命令的 node.exe",
        .html_node, .css_node, .yaml_node, .python_node => "仅用于当前语言服务的 node.exe",
        .tsserver => "选择 TypeScript 安装目录下的 lib/tsserver.js",
        .jdtls_java, .xml_java => "仅用于当前语言服务的 java.exe，与项目 JDK 独立",
        .jdtls_home => "选择包含 plugins 和 config_win 的 JDT LS 根目录",
        .csharp_ls => "选择 CSharpLanguageServer.dll 或独立的 .exe",
        .lemminx => "选择 LemMinX 的独立 .jar 文件",
        .taplo => "选择 taplo.exe 用于 TOML 语言服务和命令行",
        else => if (info.command) |command|
            return c.formatText(@import("../../strings.zig").catalog.message(.use_in_a_run_configuration_or_custom_command), .{command})
        else if (info.kind == .script)
            "选择语言服务的 Node.js 入口脚本"
        else
            "选择语言服务的 .exe 文件，修改后自动重新加载",
    });
}

test "each language exposes a toolchain and every tool has a settings page" {
    var seen: std.EnumSet(Field) = .empty;
    for (std.meta.tags(Lang)) |lang| {
        const list = fields(lang);
        try std.testing.expect(list.len > 0);
        var here: std.EnumSet(Field) = .empty;
        for (list) |field| {
            try std.testing.expect(!here.contains(field));
            here.insert(field);
            seen.insert(field);
        }
    }
    for (std.meta.tags(Field)) |field| {
        if (field.multiple() or field == .python_stubs) continue;
        try std.testing.expect(seen.contains(field));
    }
}
