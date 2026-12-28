//! Both opt-in SSH test binaries use the same isolated configuration.
const std = @import("std");
pub fn rootPath(proc: std.process.Init) ![]const u8 {
    const env = proc.environ_map;
    const config = env.get("ZIDE_SSH_CONFIG") orelse return error.TestConfigRequired;
    if (!std.mem.eql(u8, config, ".zig-cache/remote-check/ssh_config")) return error.TestConfigRequired;
    try std.Io.Dir.cwd().access(proc.io, config, .{});
    const root = env.get("ZIDE_TEST_ROOT") orelse return error.TestRootRequired;
    const prefix = "/tmp/zide-check.";
    const suffix = "/project";
    if (!std.mem.startsWith(u8, root, prefix) or !std.mem.endsWith(u8, root, suffix) or root.len <= prefix.len + suffix.len) return error.IsolatedProjectRequired;
    for (root[prefix.len .. root.len - suffix.len]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.IsolatedProjectRequired;
    return root;
}
