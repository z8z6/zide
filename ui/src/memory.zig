//! Account backing storage at ownership boundaries, without a per-object
//! header. All handles and workers must finish before their Manager goes away.
//! Unmanaged allocators (including a caller's arena) pass through unchanged.
const std = @import("std");
const builtin = @import("builtin");
const Manager = @This();
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Domain = enum { permanent, frame, workspace, document, scratch, cache, background, gpu };
pub const domains = std.enums.values(Domain);
pub const Budgets = std.EnumArray(Domain, usize);
pub const Snapshot = std.EnumArray(Domain, Stats);
pub const Stats = struct {
    live: usize = 0,
    peak: usize = 0,
    limit: usize = 0,
    allocations: u64 = 0,
    growths: u64 = 0,
    denied: u64 = 0,
    violations: u64 = 0,
    last_address: usize = 0,
    samples: u64 = 0,
    reused: u64 = 0,

    /// A sample is one instrumented operation, not an individual byte.
    /// Leave this undefined in the UI for domains with no repeated work.
    pub fn reusePercent(self: Stats) ?f32 {
        if (self.samples == 0) return null;
        return 100 * @as(f32, @floatFromInt(self.reused)) / @as(f32, @floatFromInt(self.samples));
    }
};

child: Allocator,
buckets: std.EnumArray(Domain, Bucket),

/// Initialize in place. Budgets are ceilings, not upfront reservations.
pub fn init(self: *Manager, child: Allocator, budgets: Budgets) void {
    self.child = child;
    for (domains) |id| self.buckets.set(id, .{
        .owner = self,
        .domain = id,
        .stats = .{ .limit = budgets.get(id) },
    });
}

pub fn allocator(self: *Manager, comptime id: Domain) Allocator {
    if (id == .gpu) @compileError("Use the external allocation API for device memory");
    return .{ .ptr = self.buckets.getPtr(id), .vtable = &vtable };
}

pub fn owner(a: Allocator) ?*Manager {
    return if (a.vtable == &vtable) bucket(a.ptr).owner else null;
}

/// Switch domains only when starting a new owner. Never wrap an arena's
/// allocator or charge the same bytes through two nested meters.
pub fn select(a: Allocator, comptime id: Domain) Allocator {
    return if (owner(a)) |m| m.allocator(id) else a;
}

// Legacy decoders and compiler probes build short-lived arenas inside much
// longer-lived result arenas. Binding only their backing allocator avoids
// retaining all intermediate input until the result is discarded. Never
// transfer storage from temporary() out of the bound call.
threadlocal var temporary_backing: Allocator = std.heap.page_allocator;
pub const TemporaryScope = struct {
    previous: Allocator,
    pub fn end(self: TemporaryScope) void {
        temporary_backing = self.previous;
    }
};
pub fn bindTemporary(a: Allocator) TemporaryScope {
    const scope = TemporaryScope{ .previous = temporary_backing };
    if (owner(a)) |m| temporary_backing = m.allocator(.scratch);
    return scope;
}
pub fn temporary() Allocator {
    return temporary_backing;
}

pub fn snapshot(self: *Manager) Snapshot {
    var out = Snapshot.initUndefined();
    for (domains) |id| {
        const b = self.buckets.getPtr(id);
        b.lock();
        out.set(id, b.stats);
        b.mutex.unlock();
    }
    return out;
}

/// Keep live allocations and in-flight reservations across a history reset.
pub fn resetStats(self: *Manager) void {
    for (domains) |id| {
        const b = self.buckets.getPtr(id);
        b.lock();
        b.stats = .{ .live = b.stats.live, .peak = b.stats.live, .limit = b.stats.limit };
        b.mutex.unlock();
    }
}

/// Called after all clients and worker threads have been joined. Report
/// every nonzero balance together to make cross-owner frees identifiable.
pub fn checkEmpty(self: *Manager) !void {
    var balanced = true;
    for (domains) |id| {
        const b = self.buckets.getPtr(id);
        if (b.stats.live != 0 or b.pending != 0 or b.unmatched != 0) {
            std.log.err("Memory imbalance in {s}: {d} live, {d} pending, {d} unmatched bytes", .{ @tagName(id), b.stats.live, b.pending, b.unmatched });
            balanced = false;
        }
    }
    if (!balanced) return error.OutstandingMemory;
}

// The UI thread must not count growth on a language or indexing worker as
// a miss. Only one counter changes on the allocation path, never per glyph.
threadlocal var serial: std.EnumArray(Domain, u64) = .initFill(0);
pub const Probe = struct {
    b: ?*Bucket = null,
    start: u64 = 0,

    pub fn end(self: Probe) void {
        const b = self.b orelse return;
        b.lock();
        defer b.mutex.unlock();
        b.stats.samples +|= 1;
        if (self.start == serial.get(b.domain)) b.stats.reused +|= 1;
    }
};
pub fn probe(a: Allocator, comptime id: Domain) Probe {
    const m = owner(a) orelse return .{};
    return .{ .b = m.buckets.getPtr(id), .start = serial.get(id) };
}

pub const Policy = enum { off, report, deny };
pub const Phase = enum { draw, edit, caret, scroll };
const ActiveGuard = struct { manager: *Manager, phase: Phase, policy: Policy };
threadlocal var active: ?ActiveGuard = null;
pub const Guard = struct {
    previous: ?ActiveGuard,
    pub fn end(self: Guard) void {
        active = self.previous;
    }
};

/// Temporarily audit or reject new backing storage on this thread only.
/// Frees, shrinking and reuse of an arena's existing pages remain valid.
pub fn guard(a: Allocator, phase: Phase, policy: Policy) Guard {
    const scope = Guard{ .previous = active };
    if (policy != .off) if (owner(a)) |m| {
        if (active == null or active.?.policy != .deny)
            active = .{ .manager = m, .phase = phase, .policy = policy };
    };
    return scope;
}

pub fn audit(a: Allocator, phase: Phase, ready: bool) Guard {
    return guard(a, phase, if (builtin.mode == .debug and ready) .report else .off);
}

const Bucket = struct {
    owner: *Manager,
    domain: Domain,
    stats: Stats,
    pending: usize = 0,
    unmatched: usize = 0,
    mutex: std.atomic.Mutex = .unlocked,

    // Never hold a lock over the backing allocator, a driver call or logging.
    fn lock(self: *Bucket) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    fn reserve(self: *Bucket, amount: usize, ra: usize) bool {
        if (amount == 0) return true;
        self.lock();
        const s = &self.stats;
        const watch = if (active) |g| g.manager == self.owner else false;
        const reject = watch and active.?.policy == .deny;
        if (reject or amount > s.limit - s.live - self.pending) {
            s.denied +|= 1;
            if (reject) {
                s.violations +|= 1;
                s.last_address = ra;
            }
            self.mutex.unlock();
            serial.getPtr(self.domain).* +%= 1;
            return false;
        }
        self.pending += amount;
        self.mutex.unlock();
        return true;
    }
    fn cancel(self: *Bucket, amount: usize) void {
        if (amount == 0) return;
        self.lock();
        self.pending -= amount;
        self.mutex.unlock();
    }
    fn commit(self: *Bucket, old: usize, len: usize, ra: usize) void {
        if (old == len) return;
        self.lock();
        const s = &self.stats;
        if (len < old) {
            const removed = old - len;
            // A mismatched owner must never wrap live bytes or effectively
            // disable the ceiling in a build without runtime safety checks.
            if (removed > s.live) self.unmatched +|= removed - s.live;
            s.live -|= removed;
            self.mutex.unlock();
            return;
        }
        const added = len - old;
        self.pending -= added;
        s.live += added;
        s.peak = @max(s.peak, s.live);
        if (old == 0) s.allocations +|= 1 else s.growths +|= 1;
        serial.getPtr(self.domain).* +%= 1;
        const watch = if (active) |g| g.manager == self.owner else false;
        const first = watch and s.violations == 0;
        if (watch) {
            s.violations +|= 1;
            s.last_address = ra;
        }
        self.mutex.unlock();
        if (builtin.mode == .debug and first) {
            const scope = active.?;
            active = null;
            defer active = scope;
            std.debug.print("Zide memory growth in {s}/{s}: +{d} bytes at 0x{x}\n", .{ @tagName(scope.phase), @tagName(self.domain), added, ra });
            std.debug.dumpCurrentStackTrace(.{ .first_address = ra });
        }
    }
};

/// The Vulkan adapter reserves the requested bytes before a driver call
/// and either commits or cancels it afterwards. GPU memory is never summed
/// with CPU allocation sizes or the OS working set.
pub fn reserveDevice(self: *Manager, bytes: usize, ra: usize) bool {
    return self.buckets.getPtr(.gpu).reserve(bytes, ra);
}
pub fn finishDevice(self: *Manager, bytes: usize, success: bool, ra: usize) void {
    const b = self.buckets.getPtr(.gpu);
    if (success) b.commit(0, bytes, ra) else b.cancel(bytes);
}
pub fn freeDevice(self: *Manager, bytes: usize) void {
    self.buckets.getPtr(.gpu).commit(bytes, 0, 0);
}

const vtable = Allocator.VTable{ .alloc = allocate, .resize = resize, .remap = remap, .free = free };
fn bucket(ctx: *anyopaque) *Bucket {
    return @ptrCast(@alignCast(ctx));
}
fn allocate(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
    const b = bucket(ctx);
    if (!b.reserve(len, ra)) return null;
    const p = b.owner.child.rawAlloc(len, alignment, ra) orelse {
        b.cancel(len);
        return null;
    };
    b.commit(0, len, ra);
    return p;
}
fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
    const b = bucket(ctx);
    const extra = len -| buf.len;
    if (!b.reserve(extra, ra)) return false;
    if (!b.owner.child.rawResize(buf, alignment, len, ra)) {
        b.cancel(extra);
        return false;
    }
    b.commit(buf.len, len, ra);
    return true;
}
fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
    const b = bucket(ctx);
    const extra = len -| buf.len;
    if (!b.reserve(extra, ra)) return null;
    const p = b.owner.child.rawRemap(buf, alignment, len, ra) orelse {
        b.cancel(extra);
        return null;
    };
    b.commit(buf.len, len, ra);
    return p;
}
fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
    const b = bucket(ctx);
    b.owner.child.rawFree(buf, alignment, ra);
    b.commit(buf.len, 0, ra);
}

test "managed allocations respect budgets, shrink and reset without losing live bytes" {
    const t = std.testing;
    var backing: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&backing);
    var m: Manager = undefined;
    m.init(fba.allocator(), .initFill(64));
    const a = m.allocator(.frame);
    const d = select(a, .document);
    const standalone = select(t.allocator, .workspace);
    try t.expect(standalone.ptr == t.allocator.ptr);
    var data = try a.alloc(u8, 20);
    try t.expect(a.resize(data, 48));
    data = data.ptr[0..48];
    try t.expect(!a.resize(data, 65));
    try t.expect(a.remap(data, 80) == null);
    try t.expectError(error.OutOfMemory, a.alloc(u8, 18));
    try t.expect(a.resize(data, 16));
    data = data.ptr[0..16];
    const before = m.snapshot().get(.frame);
    try t.expectEqual(16, before.live);
    try t.expectEqual(48, before.peak);
    try t.expectEqual(3, before.denied);
    try t.expectEqual(1, before.growths);
    const other = try d.alloc(u8, 64);
    m.resetStats();
    try t.expectEqual(16, m.snapshot().get(.frame).peak);
    try t.expectEqual(64, m.snapshot().get(.document).live);
    try t.expectEqual(0, m.snapshot().get(.frame).allocations);
    d.free(other);
    a.free(data);
    try m.checkEmpty();
}

test "strict scopes allow reuse, reject growth and restore the previous scope" {
    const t = std.testing;
    var m: Manager = undefined;
    m.init(t.allocator, .initFill(1024));
    const a = m.allocator(.scratch);
    const allocating = probe(a, .scratch);
    const bytes = try a.alloc(u8, 10);
    allocating.end();
    {
        const audit_scope = guard(a, .edit, .deny);
        defer audit_scope.end();
        const scope = guard(a, .draw, .report);
        defer scope.end();
        try t.expectError(error.OutOfMemory, a.alloc(u8, 1));
        try t.expect(!a.resize(bytes, 24));
        a.free(bytes);
        const reused = probe(a, .scratch);
        reused.end();
    }
    const sample = m.snapshot().get(.scratch);
    try t.expectEqual(2, sample.violations);
    try t.expect(sample.last_address != 0);
    try t.expectEqual(50, sample.reusePercent().?);
    const normal = try a.alloc(u8, 128);
    a.free(normal);
    try m.checkEmpty();
}

test "failed CPU and device allocations leave no reservation or phantom peak" {
    const t = std.testing;
    var failing = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    var m: Manager = undefined;
    m.init(failing.allocator(), .initFill(64));
    const a = m.allocator(.workspace);
    try t.expectError(error.OutOfMemory, a.alloc(u8, 64));
    try t.expectEqual(0, m.snapshot().get(.workspace).peak);
    try t.expect(m.reserveDevice(64, 1));
    m.resetStats();
    try t.expect(!m.reserveDevice(1, 2));
    m.finishDevice(64, false, 3);
    try t.expectEqual(0, m.snapshot().get(.gpu).peak);
    try t.expect(m.reserveDevice(32, 4));
    m.finishDevice(32, true, 5);
    try t.expectEqual(32, m.snapshot().get(.gpu).live);
    m.freeDevice(32);
    try m.checkEmpty();
}

test "concurrent owners share the ceiling but keep hot path checks and reuse samples local" {
    const t = std.testing;
    const Work = struct {
        fn acquire(a: Allocator) ?[]u8 {
            const temp = bindTemporary(a);
            defer temp.end();
            const scratch = temporary().alloc(u8, 4) catch return null;
            defer temporary().free(scratch);
            return a.alloc(u8, 32) catch null;
        }
    };
    var m: Manager = undefined;
    m.init(t.allocator, .initFill(48));
    const a = m.allocator(.background);
    const ui = probe(a, .background);
    const watch = guard(a, .draw, .deny);
    defer watch.end();
    var first = try t.io.concurrent(Work.acquire, .{a});
    var second = t.io.concurrent(Work.acquire, .{a}) catch |err| {
        if (first.await(t.io)) |data| a.free(data);
        return err;
    };
    const one = first.await(t.io);
    const two = second.await(t.io);
    ui.end();
    if (one) |bytes| a.free(bytes);
    if (two) |bytes| a.free(bytes);
    try t.expect((one == null) != (two == null));
    const snap = m.snapshot();
    try t.expectEqual(2, snap.get(.scratch).allocations);
    const jobs = snap.get(.background);
    try t.expectEqual(32, jobs.peak);
    try t.expectEqual(1, jobs.denied);
    try t.expectEqual(0, jobs.violations);
    try t.expectEqual(100, jobs.reusePercent().?);
    try m.checkEmpty();
}

test "successful remaps change only the size difference and preserve high water marks" {
    const t = std.testing;
    var storage: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    var manager: Manager = undefined;
    manager.init(fba.allocator(), .initFill(64));
    const a = manager.allocator(.cache);
    const first = try a.alloc(u8, 24);
    const larger = a.remap(first, 64) orelse return error.RemapFailed;
    const smaller = a.remap(larger, 8) orelse return error.RemapFailed;
    const cache = manager.snapshot().get(.cache);
    try t.expectEqual(1, cache.allocations);
    try t.expectEqual(1, cache.growths);
    try t.expectEqual(8, cache.live);
    try t.expectEqual(64, cache.peak);
    a.free(smaller);
    try manager.checkEmpty();
}
