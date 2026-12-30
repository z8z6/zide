//! A layer owns one catalog and one pending operation. Workers only read the
//! old snapshot. There is no UI lock or filesystem access in panel painting.
const std = @import("std");
const m = @import("model.zig");
const cmake = @import("cmake.zig");
const discovery = @import("discovery.zig");
const steps = @import("steps.zig");
const commands = @import("commands.zig");
const Selection = @import("selection.zig");
const Storage = @import("../storage/paths.zig");
const A = m.Allocator;
const Io = std.Io;
const Str = m.Str;
const Manager = @This();
pub const Scope = discovery.Scope;
pub const TaskKind = enum { scan, related, probe, generator };
pub const SourceRequest = struct { uid: u64, revision: u64, row: usize, mode: m.Mode, configured: bool = false };
pub const Completed = struct { kind: TaskKind, mode: m.Mode, index: usize, err: ?anyerror = null };
const Worker = struct {
    arena: std.heap.ArenaAllocator,
    io: Io,
    kind: TaskKind,
    mode: m.Mode = .build,
    scope: Scope = .{ .roots = &.{} },
    future: ?Io.Future(anyerror!void) = null,
    done: std.atomic.Value(bool) = .init(false),
    index: usize = 0,
    select_key: Str = "",
    ctx: m.Context = undefined,
    file: Str = "",
    command: m.Command = undefined,
    env: ?std.process.Environ.Map = null,
    catalog: m.Catalog = undefined,
    loaded: []?*Worker = &.{},
    // Profile edits do not invalidate a large CMake catalog or a dynamically
    // queried list. Swap the corresponding profile arena after an atomic save.
    profiles: [2]?std.heap.ArenaAllocator.State = .{ null, null },
    choice: ?std.heap.ArenaAllocator.State = null,
    result: steps.Lists = .{ .targets = &.{}, .tests = &.{} },
    message: Str = "",

    fn create(parent: A, io: Io, kind: TaskKind) !*Worker {
        const a = @import("zide_ui").Memory.select(parent, .background);
        const w = try a.create(Worker);
        w.* = .{ .arena = .init(a), .io = io, .kind = kind };
        return w;
    }
    fn destroy(w: *Worker) void {
        if (w.future) |*f| _ = f.cancel(w.io) catch {};
        for (w.loaded) |job| if (job) |j| j.destroy();
        for (w.profiles) |state| if (state) |s| s.promote(w.arena.child_allocator).deinit();
        if (w.choice) |s| s.promote(w.arena.child_allocator).deinit();
        if (w.env) |*env| env.deinit();
        const a = w.arena.child_allocator;
        w.arena.deinit();
        a.destroy(w);
    }
    fn run(w: *Worker) anyerror!void {
        defer w.done.store(true, .release);
        const temporary = @import("zide_ui").Memory.bindTemporary(w.arena.child_allocator);
        defer temporary.end();
        const a = w.arena.allocator();
        switch (w.kind) {
            .scan => {
                w.catalog = try discovery.scan(a, w.io, w.scope);
                w.loaded = try a.alloc(?*Worker, w.catalog.entries.items.len);
                @memset(w.loaded, null);
            },
            .related => w.result.targets = try cmake.related(a, w.io, w.ctx, w.file),
            .probe, .generator => {
                const gpa = w.arena.child_allocator;
                const out = try std.process.run(gpa, w.io, .{
                    .argv = w.command.argv,
                    .cwd = .{ .path = w.command.cwd },
                    .environ_map = &w.env.?,
                    .create_no_window = true,
                    .stdout_limit = .limited(128 << 20),
                    .stderr_limit = .limited(8 << 20),
                    .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } },
                });
                defer gpa.free(out.stdout);
                defer gpa.free(out.stderr);
                if (!out.term.success()) {
                    w.message = try a.dupe(u8, if (out.stderr.len > 0) out.stderr else out.stdout);
                    return error.TargetDiscoveryFailed;
                }
                w.result = if (w.kind == .generator) .{ .targets = try cmake.ninja(a, out.stdout), .tests = &.{} } else switch (w.ctx.kind) {
                    .cmake => .{ .targets = &.{}, .tests = try cmake.projectTests(a, w.io, w.ctx, out.stdout) },
                    .zig => try steps.probedZig(a, out.stdout, w.ctx.installedProgram("install") != null),
                    .gradle => try steps.gradle(a, out.stdout),
                    .custom => unreachable,
                };
            },
        }
    }
};

active: ?*Worker = null,
pending: ?*Worker = null,
selection: ?*Selection = null,
graph: ?*Worker = null,
native: ?*Worker = null,
failed: ?*Worker = null,
index: usize = 0,
generation: u64 = 0,
choice_revision: u64 = 0,
queued: ?struct { task: m.Task, mode: m.Mode = .build, built: bool = false, configured: bool = false } = null,
source_request: ?SourceRequest = null,
after_build: ?struct { task: m.Task, mode: m.Mode, revision: u64, source: ?SourceRequest = null } = null,
refresh_after_build: bool = false,
script_changed: bool = false,
problem: ?anyerror = null,

pub fn clear(self: *Manager) void {
    if (self.selection) |s| s.destroy();
    if (self.pending) |w| w.destroy();
    if (self.failed) |w| w.destroy();
    if (self.graph) |w| w.destroy();
    if (self.native) |w| w.destroy();
    if (self.active) |w| w.destroy();
    self.* = .{ .generation = self.generation +% 1 };
}
pub fn inspect(self: *Manager, item: ?m.Target) !bool {
    if (self.selection) |s| {
        if (s.poll()) return true;
        if (s.future != null) return false;
    }
    const t = item orelse return false;
    const ctx = self.current() orelse return false;
    if (t.file.len == 0 or ctx.kind != .cmake) return false;
    if (self.selection) |s| {
        if (s.matches(ctx, t)) return false;
        s.destroy();
        self.selection = null;
    }
    const w = self.active.?;
    self.selection = try Selection.request(w.arena.child_allocator, w.io, ctx, t);
    return false;
}
pub fn artifact(self: *const Manager, ctx: m.Context, t: m.Target) ?Str {
    const s = self.selection orelse return null;
    if (s.future != null or !s.matches(ctx, t)) return null;
    return s.artifact;
}
pub fn matches(self: *const Manager, scope: Scope) bool {
    const w = self.active orelse self.pending orelse return false;
    return w.scope.equals(scope);
}
pub fn book(self: *const Manager) ?*m.Catalog {
    const w = self.active orelse return null;
    return &w.catalog;
}
pub fn current(self: *const Manager) ?m.Context {
    const b = self.book() orelse return null;
    if (self.index >= b.entries.items.len) return null;
    return b.entries.items[self.index];
}
pub fn busy(self: *const Manager) ?TaskKind {
    return if (self.pending) |w| w.kind else null;
}
pub fn select(self: *Manager, index: usize) void {
    const b = self.book() orelse return;
    if (index >= b.entries.items.len or self.index == index) return;
    self.index = index;
    self.generation +%= 1;
}
fn start(self: *Manager, w: *Worker) !void {
    if (self.pending != null) return error.DiscoveryInProgress;
    if (self.failed) |failed| failed.destroy();
    self.failed = null;
    self.problem = null;
    w.future = try w.io.concurrent(Worker.run, .{w});
    self.pending = w;
}
/// Coalesce edits while another discovery or build is in progress.
/// Saving alone must never execute a project script.
pub fn saved(self: *Manager, name: Str) void {
    if (std.ascii.eqlIgnoreCase(name, "build.zig") or std.ascii.eqlIgnoreCase(name, "CMakeLists.txt") or
        std.ascii.eqlIgnoreCase(name, "CMakePresets.json") or std.ascii.eqlIgnoreCase(name, "CMakeUserPresets.json")) self.script_changed = true;
}
pub fn refresh(self: *Manager, a: A, io: Io, scope: Scope, prefer: Str) !void {
    return self.refreshFor(a, io, scope, .build, prefer);
}
pub fn refreshFor(self: *Manager, a: A, io: Io, scope: Scope, mode: m.Mode, prefer: Str) !void {
    if (scope.roots.len == 0) return error.NoWorkspace;
    const w = try Worker.create(a, io, .scan);
    errdefer w.destroy();
    w.mode = mode;
    w.scope = try scope.clone(w.arena.allocator());
    w.select_key = try w.arena.allocator().dupe(u8, prefer);
    try self.start(w);
    self.script_changed = false;
}
pub fn related(self: *Manager, file: Str) !void {
    if (file.len == 0) return error.NoFile;
    const active = self.active orelse return error.NoWorkspace;
    const w = try Worker.create(active.arena.child_allocator, active.io, .related);
    errdefer w.destroy();
    w.index = self.index;
    w.ctx = self.current() orelse return error.NoBuildEntry;
    w.file = try w.arena.allocator().dupe(u8, file);
    try self.start(w);
}
pub fn owners(self: *const Manager, file: Str) ?m.Targets {
    const w = self.graph orelse return null;
    if (w.index != self.index or !m.samePath(file, w.file)) return null;
    return w.result.targets;
}
pub fn nativeTargets(self: *const Manager) ?m.Targets {
    return self.nativeFor(self.index);
}
pub fn nativeFor(self: *const Manager, index: usize) ?m.Targets {
    const w = self.native orelse return null;
    return if (w.index == index) w.result.targets else null;
}
pub fn probe(self: *Manager, storage: *const Storage, env: *const std.process.Environ.Map, mode: m.Mode) !void {
    return self.probeAt(storage, env, mode, self.index);
}
pub fn probeAt(self: *Manager, storage: *const Storage, env: *const std.process.Environ.Map, mode: m.Mode, index: usize) !void {
    if (self.busy() != null) return error.DiscoveryInProgress;
    const active = self.active orelse return error.NoWorkspace;
    if (index >= active.catalog.entries.items.len) return error.NoBuildEntry;
    const ctx = active.catalog.entries.items[index];
    if (ctx.kind == .custom) return error.UnsupportedBuildAction;
    const generator = ctx.kind == .cmake and mode == .build;
    const w = try Worker.create(active.arena.child_allocator, active.io, if (generator) .generator else .probe);
    errdefer w.destroy();
    w.mode = mode;
    w.index = index;
    w.ctx = ctx;
    w.command = try commands.prepare(w.arena.allocator(), w.io, env, &active.catalog, ctx, if (generator) .generator else if (mode == .tests) .tests else .targets, null);
    w.env = try storage.buildEnvironment(w.arena.child_allocator, env, ctx.root);
    try @import("tools.zig").apply(w.arena.allocator(), &w.env.?, active.catalog.tools);
    try self.start(w);
}
pub fn failureOutput(self: *Manager) Str {
    const w = self.failed orelse return "";
    return w.message;
}
pub fn poll(self: *Manager) ?Completed {
    const w = self.pending orelse return null;
    if (!w.done.load(.acquire)) return null;
    const result = w.future.?.await(w.io);
    w.future = null;
    self.pending = null;
    if (w.env) |*env| env.deinit();
    w.env = null;
    defer self.generation +%= 1;
    var event: Completed = .{ .kind = w.kind, .mode = w.mode, .index = w.index };
    result catch |err| {
        event.err = err;
        self.problem = err;
        self.failed = w;
        return event;
    };
    switch (w.kind) {
        .scan => {
            if (self.graph) |old| old.destroy();
            self.graph = null;
            if (self.native) |old| old.destroy();
            self.native = null;
            const b = &w.catalog;
            if (@import("entry.zig").initial(b)) |pin| b.settings.active = pin;
            const previous_build = self.current();
            const requested = b.find(w.select_key);
            self.index = requested orelse
                (if (previous_build) |ctx| b.find(ctx.key) else null) orelse b.find(b.settings.active.key) orelse 0;
            self.choice_revision +%= 1;
            if (self.active) |old| old.destroy();
            self.active = w;
        },
        .related => {
            if (self.graph) |old| old.destroy();
            self.graph = w;
        },
        .generator => {
            if (self.native) |old| old.destroy();
            self.native = w;
        },
        .probe => {
            const active = self.active.?;
            const ctx = &active.catalog.entries.items[w.index];
            if (ctx.kind != .cmake) {
                ctx.targets = w.result.targets;
                ctx.targets_complete = true;
            }
            ctx.tests = w.result.tests;
            ctx.tests_complete = true;
            if (active.loaded[w.index]) |old| old.destroy();
            active.loaded[w.index] = w;
        },
    }
    return event;
}
/// A selection is independent of the worker that discovered a row. Replacing
/// a configuration, refreshing CTest or reloading a Zig list cannot dangle it.
fn commit(self: *Manager, proposed: m.Settings) !void {
    if (self.pending != null) return error.DiscoveryInProgress;
    const w = self.active orelse return error.NoWorkspace;
    const a = w.arena.child_allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var owned = std.heap.ArenaAllocator.init(a);
    errdefer owned.deinit();
    var settings = proposed;
    settings.version = 2;
    const pin = &settings.active;
    pin.key = try owned.allocator().dupe(u8, pin.key);
    pin.target = try owned.allocator().dupe(u8, pin.target);
    pin.test_filter = try owned.allocator().dupe(u8, pin.test_filter);
    pin.profile = try owned.allocator().dupe(u8, pin.profile);
    try w.catalog.save(scratch.allocator(), w.io, settings);
    if (w.choice) |old| old.promote(a).deinit();
    w.choice = owned.state;
    w.catalog.settings = settings;
    self.choice_revision +%= 1;
    self.generation +%= 1;
    if (w.catalog.find(pin.key)) |i| self.select(i);
}

pub fn activate(self: *Manager, choice: m.Pin) !void {
    const b = self.book() orelse return error.NoWorkspace;
    var settings = b.settings;
    settings.active = choice;
    if (choice.profile.len != 0 and settings.currentProfile() == null) return error.ConfigurationChanged;
    try self.commit(settings);
}

pub fn saveProfiles(self: *Manager, kind: m.LaunchKind, profiles: m.Profiles) !void {
    if (self.pending != null) return error.DiscoveryInProgress;
    const w = self.active orelse return error.NoWorkspace;
    const a = w.arena.child_allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var next = std.heap.ArenaAllocator.init(a);
    errdefer next.deinit();
    const bytes = try std.json.Stringify.valueAlloc(scratch.allocator(), profiles, .{});
    const copy = try std.json.parseFromSliceLeaky(m.Profiles, next.allocator(), bytes, .{ .allocate = .alloc_always });
    var settings = w.catalog.settings;
    if (kind == .run) settings.run_configs = copy else settings.test_configs = copy;
    settings.active = if (copy.selected()) |p| .configured(kind, p) else .{};
    try self.commit(settings);
    const previous = &w.profiles[@backingInt(kind)];
    if (previous.*) |state| state.promote(a).deinit();
    previous.* = next.state;
}

pub fn changeVariant(self: *Manager, index: usize) !void {
    const b = self.book() orelse return error.NoWorkspace;
    if (index >= b.entries.items.len) return error.NoBuildEntry;
    const dest = b.entries.items[index];
    const pin = b.settings.active;
    if (pin.empty()) return self.activate(.{ .key = dest.key });
    const source = b.entries.items[b.find(pin.key) orelse return error.MissingBuildEntry];
    if (source.kind != dest.kind or !m.samePath(source.root, dest.root) or source.custom != dest.custom)
        return error.MissingBuildEntry;
    if (m.eq(pin.key, dest.key)) return;
    if (!pin.generator and pin.target.len != 0 and dest.complete(pin.mode) and !dest.contains(pin.mode, pin.target))
        return error.TargetNotFound;

    if (b.settings.currentProfile()) |profile| {
        var updated = profile;
        updated.key = dest.key;
        if (updated.build_target.len > 0 and dest.targets_complete and !dest.contains(.build, updated.build_target))
            return error.TargetNotFound;
        var tmp = std.heap.ArenaAllocator.init(self.active.?.arena.child_allocator);
        defer tmp.deinit();
        const set = b.settings.profiles(pin.kind());
        try self.saveProfiles(pin.kind(), try set.update(tmp.allocator(), profile.name, updated));
    } else {
        var changed = pin;
        changed.key = dest.key;
        try self.activate(changed);
    }
}
