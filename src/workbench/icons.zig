//! Translate language and symbol identities into the UI library's icon model.
const std = @import("std");
const ui = @import("interface.zig");
const BinaryInfo = @import("../editor/binary/info.zig");
const Document = @import("../editor/document.zig");
const SymbolKind = @import("../editor/syntax.zig").SymbolKind;
const Language = @import("../languages/registry.zig").Language;
pub const FileIcon = @import("zide_ui").FileBrowser.FileIcon;

pub fn symbol(theme: ui.Theme, kind: SymbolKind) FileIcon {
    const colors = theme.colors();
    return switch (kind) {
        .function => .{ .kind = .function, .color = colors.lilac },
        .constant => .{ .kind = .variable, .color = colors.sky },
        .type_name => .{ .kind = .type_symbol, .color = colors.aqua },
        .selector => .{ .kind = .hash, .color = colors.lilac },
    };
}

pub fn language(lang: Language) ui.Icon {
    return switch (lang) {
        .zon => .zig,
        .zss => .mark,
        .plain => .file,
        inline else => |lang_tag| @field(ui.Icon, @tagName(lang_tag)),
    };
}

pub fn fileGlyph(lang: Language, pathname: []const u8) ui.Icon {
    return switch (lang.variant(pathname)) {
        .javascript, .jsx => .javascript,
        .vue => .vue,
        else => language(lang),
    };
}

fn badge(theme: ui.Theme, glyph: ui.Icon, label: []const u8) FileIcon {
    return .{ .kind = glyph, .color = theme.iconColor(glyph), .label = label };
}

pub fn binaryFile(theme: ui.Theme, kind: BinaryInfo.Kind) FileIcon {
    return switch (kind) {
        .executable => badge(theme, .executable_file, "可执行文件"),
        .shared => badge(theme, .library, "动态库"),
        .object => badge(theme, .object_file, "目标文件"),
        .library => badge(theme, .archive, "静态库"),
        .unknown, .core => badge(theme, .binary_file, "二进制文件"),
    };
}

pub fn document(theme: ui.Theme, doc: *const Document) FileIcon {
    if (doc.binary) |*binary| return binaryFile(theme, binary.info.kind);
    if (doc.image != null) return badge(theme, .image, "图片");
    return textFile(theme, Language.detect(doc.path), doc.path);
}

pub fn file(theme: ui.Theme, pathname: []const u8) FileIcon {
    if (@import("zide_ui").Image.supportsPath(pathname)) return badge(theme, .image, "图片");
    if (BinaryInfo.pathKind(pathname)) |kind| return binaryFile(theme, kind);
    if (std.fs.path.extension(pathname).len == 0 and !@import("../workspace/filter.zig").isTextFile(std.fs.path.basename(pathname)))
        return .{ .kind = .file, .color = theme.colors().muted, .label = "文件" };
    return textFile(theme, Language.detect(pathname), pathname);
}

fn textFile(theme: ui.Theme, lang: Language, pathname: []const u8) FileIcon {
    const glyph = fileGlyph(lang, pathname);
    return .{
        .kind = glyph,
        .color = if (glyph == .file) theme.colors().muted else theme.iconColor(glyph),
        .label = switch (lang) {
            .zig => "Zig 源码",
            .zss => "ZSS 样式",
            .plain => "文本",
            else => lang.fileLabel(pathname),
        },
    };
}

test "language icons agree across tabs, search and settings" {
    const cases = [_]struct { []const u8, ui.Icon }{
        .{ "zide.exe", .executable_file }, .{ "tool.DLL", .library },        .{ "liba.so.2", .library },
        .{ "liba.a", .archive },           .{ "file.lib", .archive },        .{ "file.o", .object_file },
        .{ "disk.bin", .binary_file },     .{ "binary.elf", .binary_file },  .{ "pic.PNG", .image },
        .{ "main.zig", .zig },             .{ "build.zig.zon", .zig },       .{ "main.c", .c },
        .{ "main.C", .cpp },               .{ "vector.hpp", .cpp },          .{ "vector.ixx", .cpp },
        .{ "App.java", .java },            .{ "lib.pyi", .python },          .{ "main.py", .python },
        .{ "ui.zss", .mark },              .{ "README", .file },             .{ "data.json", .json },
        .{ "config.toml", .toml },         .{ "home.htm", .html },           .{ "ui.css", .css },
        .{ "ReadMe.md", .markdown },       .{ "CMakeLists.txt", .cmake },    .{ "ci.yml", .yaml },
        .{ "info.xml", .xml },             .{ "start.S", .assembly },        .{ "main.asm", .assembly },
        .{ "main.go", .go },               .{ "lib.rs", .rust },             .{ "Program.cs", .csharp },
        .{ "deploy.sh", .shell },          .{ "tools.psm1", .powershell },   .{ "rows.tsv", .csv },
        .{ "app.tsx", .typescript },       .{ "build.gradle.kts", .gradle }, .{ "pom.xml", .maven },
        .{ "main.jsx", .javascript },      .{ "server.JS", .javascript },    .{ "App.vue", .vue },
        .{ "main.mlir", .mlir },           .{ "copy.mir", .mir },            .{ "test.ll", .llvm_ir },
    };
    for (cases) |case| {
        for ([_]ui.Theme{ .dark, .light }) |theme| try std.testing.expectEqual(case[1], file(theme, case[0]).kind);
    }
}
