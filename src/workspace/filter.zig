const std = @import("std");

pub fn ignoredFolder(name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(name, @import("../storage/paths.zig").project_dir)) return true;
    for ([_][]const u8{ "zig-out", "zig-cache", "build-debug", "build-release", "node_modules", "__pycache__" }) |ignored| {
        if (std.mem.eql(u8, name, ignored)) return true;
    }
    return false;
}

pub fn isTextFile(name: []const u8) bool {
    if (@import("../languages/registry.zig").Language.detect(name) != .plain) return true;
    const ext = std.fs.path.extension(name);
    // Unclassified text formats are still searchable without a highlighter.
    for ([_][]const u8{ ".td", ".def", ".test", ".kts", ".properties", ".txt", ".manifest", ".glsl", ".hlsl", ".lua", ".ini", ".bat", ".log" }) |known| {
        if (std.ascii.eqlIgnoreCase(ext, known)) return true;
    }
    return std.ascii.eqlIgnoreCase(name, "LICENSE") or std.ascii.eqlIgnoreCase(name, "README");
}

test "the workspace admits all registered types, including editor-only formats" {
    const Language = @import("../languages/registry.zig").Language;
    for (std.meta.tags(Language)) |lang| for (lang.patterns()) |pattern| {
        try std.testing.expect(isTextFile(pattern));
    };
    try std.testing.expect(isTextFile("sample.td"));
    try std.testing.expect(!isTextFile("sample.dll"));
}
