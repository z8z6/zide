//! Match literal Zig Build steps to executable roots without running build.zig.
//! Computed paths and ambiguous bindings stay unresolved.
const std = @import("std");
const Token = @import("../zig_tokens.zig").Token;
const Cursor = @import("../zig_tokens.zig").Cursor;
const A = std.mem.Allocator;
const Str = []const u8;
const eq = @import("model.zig").eq;
const Programs = @This();

pub const App = struct {
    name: Str = "",
    source: Str = "",
    step: Str = "",
};

const Binding = union(enum) {
    unknown,
    module: Str,
    executable: App,
    run: Str,
    step: Str,
};
const Dependency = struct { step: Str, run: Str };
names: std.StringHashMapUnmanaged(Binding) = .empty,
dependencies: std.ArrayList(Dependency) = .empty,
installed: ?Str = null,
executables: usize = 0,

/// Require a complete literal. A computed "test-" ++ name is only known
/// after the project supplies its actual step list.
pub fn stepName(after_step: Cursor) ?Str {
    var s = after_step;
    if (!s.eat("(")) return null;
    const name = s.next().string() orelse return null;
    return if (s.eat(",")) name else null;
}

fn bind(self: *Programs, a: A, name: Str, value: Binding) !void {
    const slot = try self.names.getOrPut(a, name);
    slot.value_ptr.* = if (slot.found_existing) .unknown else value;
}

fn singleArg(after: Cursor) ?Str {
    var s = after;
    if (!s.eat("(")) return null;
    const name = s.next().id() orelse return null;
    _ = s.eat(",");
    return if (s.eat(")")) name else null;
}
fn literal(s: *Cursor) ?Str {
    const name = s.next().string() orelse return null;
    if (std.mem.findScalar(u8, name, '\\') != null) return null;
    return name;
}
fn sourcePath(s: Cursor) ?Str {
    var args = s;
    if (args.next().id() == null or !args.eat(".") or !args.eat("path") or !args.eat("(")) return null;
    const path = literal(&args) orelse return null;
    if (!args.eat(")") or !(args.eat(",") or args.eat("}"))) return null;
    return path;
}
fn options(self: *const Programs, after: Cursor) App {
    var s = after;
    if (!s.eat("(") or !s.eat(".") or !s.eat("{")) return .{};
    var result: App = .{};
    var depth: usize = 1;
    while (depth != 0) {
        const token = s.next();
        if (token.tag == .eof) return .{};
        if (token.tag == .l_brace) depth += 1;
        if (token.tag == .r_brace) depth -= 1;
        if (token.tag != .period) continue;
        var field = s;
        const key = field.next();
        if (!field.eat("=")) continue;
        if (depth == 1 and key.is("name")) {
            const name = literal(&field) orelse continue;
            if (field.eat(",") or field.eat("}")) result.name = name;
        } else if (key.is("root_source_file")) {
            result.source = sourcePath(field) orelse "";
        } else if (depth == 1 and key.is("root_module")) {
            const id = field.next().id() orelse continue;
            if (!field.eat(",") and !field.eat("}")) continue;
            const binding = self.names.get(id) orelse continue;
            if (binding == .module) result.source = binding.module;
        }
    }
    return result;
}
fn dependency(self: *Programs, a: A, step: Str, after: Cursor) !void {
    var s = after;
    if (!s.eat("(") or !s.eat("&")) return;
    const run = s.next().id() orelse return;
    if (!s.eat(".") or !s.eat("step") or !s.eat(")")) return;
    try self.dependencies.append(a, .{ .step = step, .run = run });
}
fn inlineDependency(self: *Programs, a: A, step: Str, after: Cursor) !void {
    var s = after;
    if (!s.eat("(")) return;
    var depth: usize = 1;
    while (depth != 0) {
        const t = s.next();
        if (t.tag == .eof) return;
        if (t.tag == .l_paren) depth += 1;
        if (t.tag == .r_paren) depth -= 1;
    }
    if (s.eat(".") and s.eat("dependOn")) try self.dependency(a, step, s);
}

/// The caller retains its step names. Only these names and copied executable
/// metadata survive the scratch arena used to traverse the script.
pub fn inspect(self: *Programs, a: A, previous: [4]Token, method: Token, args: Cursor) !void {
    const value = if ((previous[0].is("const") or previous[0].is("var")) and previous[2].is("=")) previous[1].id() else null;
    if (method.is("addExecutable")) {
        self.executables += 1;
        if (value) |id| try self.bind(a, id, .{ .executable = self.options(args) });
    } else if (method.is("createModule")) {
        if (value) |id| try self.bind(a, id, .{ .module = self.options(args).source });
    } else if (method.is("addRunArtifact")) {
        if (value) |id| try self.bind(a, id, .{ .run = singleArg(args) orelse return });
    } else if (method.is("installArtifact")) {
        self.installed = singleArg(args);
    } else if (method.is("step")) {
        const name = stepName(args) orelse return;
        if (value) |id| try self.bind(a, id, .{ .step = name });
        try self.inlineDependency(a, name, args);
    } else if (method.is("dependOn")) {
        const source = self.names.get(previous[3].id() orelse return) orelse return;
        if (source == .step) try self.dependency(a, source.step, args);
    }
}
fn appFor(self: *const Programs, step: Str) ?App {
    var app: ?App = null;
    for (self.dependencies.items) |d| {
        if (!eq(d.step, step)) continue;
        const run = self.names.get(d.run) orelse continue;
        if (run != .run) continue;
        const exe = self.names.get(run.run) orelse continue;
        if (exe != .executable) continue;
        if (app != null) return null;
        app = exe.executable;
    }
    if (app != null or self.executables != 1) return app;
    var it = self.names.valueIterator();
    while (it.next()) |v| if (v.* == .executable) return v.executable;
    return null;
}

pub fn finish(self: *const Programs, a: A, targets: []@import("model.zig").Target) ![]const App {
    var result: std.ArrayList(App) = .empty;
    var runs: usize = 0;
    for (targets) |target| if (target.runnable and !target.testing) {
        runs += 1;
    };
    for (targets) |*target| {
        const install = eq(target.name, "install") and self.executables == 1 and runs == 0;
        if (!install and (!target.runnable or target.testing)) continue;
        var app = self.appFor(target.name) orelse continue;
        if (install) {
            const binding = self.names.get(self.installed orelse continue) orelse continue;
            if (binding != .executable or app.name.len == 0 or app.source.len == 0 or std.mem.findAny(u8, app.name, "\\/:*?\"<>|") != null) continue;
            target.runnable = true;
        }
        app.name = try a.dupe(u8, app.name);
        app.source = try a.dupe(u8, app.source);
        app.step = target.name;
        try result.append(a, app);
    }
    return result.items;
}
