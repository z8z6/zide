//! Record storage as reported by Clang. Offsets and bitfield sizes are in
//! bits throughout. Padding is the complement of the union of field ranges.
const std = @import("std");
const Api = @import("clang.zig");
const flags = @import("flags.zig");
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Layout = @This();
pub const Options = flags.Options;
pub const Unsaved = Api.Unsaved;
pub const Kind = enum { field, bit_field, base, virtual_base, padding, implicit };
pub const Row = struct {
    kind: Kind,
    name: Str = "",
    type_name: Str = "",
    offset: u64,
    bits: u64,
    alignment: u32 = 0,
    source: ?usize = null,

    pub fn end(self: Row) u64 {
        return self.offset + self.bits;
    }
    fn before(_: void, x: Row, y: Row) bool {
        return x.offset < y.offset;
    }
};

name: Str = "",
target: Str = "",
size: u64 = 0,
alignment: u32 = 0,
rows: []const Row = &.{},
padding: u64 = 0,
has_bases: bool = false,
has_implicit: bool = false,
union_type: bool = false,
diagnostic: Str = "",

/// Storage for omitted ABI members (e.g. a virtual table pointer) cannot
/// be proven to be padding. Likewise, a base's complete-object size may
/// overlap another subobject when the ABI reuses tail padding.
fn describe(self: *Layout, a: Allocator, fields: []Row) !void {
    std.mem.sort(Row, fields, {}, Row.before);
    var rows: std.ArrayList(Row) = .empty;
    var cursor: u64 = 0;
    const bits = try std.math.mul(u64, self.size, 8);
    const uncertain = self.has_implicit or self.has_bases or fields.len == 0;
    for (fields) |field| {
        if (field.offset > bits or field.bits > std.math.maxInt(u64) - field.offset) return error.InvalidRecord;
        if (field.offset > cursor) try self.gap(a, &rows, cursor, field.offset, uncertain);
        try rows.append(a, field);
        cursor = @max(cursor, field.end());
    }
    if (cursor < bits) try self.gap(a, &rows, cursor, bits, uncertain);
    self.rows = rows.items;
}

fn gap(self: *Layout, a: Allocator, rows: *std.ArrayList(Row), start: u64, end: u64, unknown: bool) !void {
    try rows.append(a, .{ .kind = if (unknown) .implicit else .padding, .offset = start, .bits = end - start });
    if (!unknown) self.padding += end - start;
}

const Collector = struct {
    api: *const Api,
    a: Allocator,
    layout: *Layout,
    file: ?*anyopaque,
    pointer_bytes: i64,
    fields: std.ArrayList(Row) = .empty,
    failure: ?anyerror = null,

    fn visit(cursor: Api.Cursor, parent: Api.Cursor, ctx: ?*anyopaque) callconv(.c) c_uint {
        const self: *Collector = @ptrCast(@alignCast(ctx.?));
        self.collect(cursor, parent) catch |err| {
            self.failure = err;
            return 0;
        };
        return 1;
    }

    fn collect(self: *Collector, cursor: Api.Cursor, parent: Api.Cursor) !void {
        const api = self.api;
        const kind: Api.CursorKind = @fromBackingInt(@intCast(cursor.kind));
        switch (kind) {
            .method, .destructor => {
                if (api.CXXMethod_isVirtual(cursor) != 0) self.layout.has_implicit = true;
                return;
            },
            .structure, .union_type => {
                if (api.Cursor_isAnonymousRecordDecl(cursor) != 0) self.layout.has_implicit = true;
                return;
            },
            .field, .base => {},
            else => return,
        }
        if (self.fields.items.len >= 4096) return error.RecordTooLarge;
        const base = kind == .base;
        const bit = !base and api.Cursor_isBitField(cursor) != 0;
        const offset = if (base) api.getOffsetOfBase(parent, cursor) else api.Cursor_getOffsetOfField(cursor);
        const ty = api.getCursorType(cursor);
        const canonical = api.getCanonicalType(ty);
        // libclang's sizeof/alignof strip references. For a reference data
        // member we need storage for an address, not the referenced object.
        const reference = canonical.kind == 103 or canonical.kind == 104;
        const flexible = canonical.kind == 114;
        const bytes = if (reference) self.pointer_bytes else if (flexible) 0 else api.Type_getSizeOf(ty);
        const alignment = if (reference) self.pointer_bytes else api.Type_getAlignOf(if (flexible) api.getArrayElementType(canonical) else ty);
        if (offset < 0 or bytes < 0 or alignment <= 0 or alignment > std.math.maxInt(u32)) return error.IncompleteRecord;
        const bits: i64 = if (bit) api.getFieldDeclBitWidth(cursor) else try std.math.mul(i64, bytes, 8);
        if (bits < 0) return error.IncompleteRecord;
        var file: ?*anyopaque = null;
        var pos: c_uint = 0;
        api.getFileLocation(api.getCursorLocation(cursor), &file, null, null, &pos);
        if (base) self.layout.has_bases = true;
        try self.fields.append(self.a, .{
            .kind = if (base) (if (api.isVirtualBase(cursor) != 0) .virtual_base else .base) else if (bit) .bit_field else .field,
            .name = try api.copy(self.a, api.getCursorSpelling(cursor)),
            .type_name = try api.copy(self.a, api.getTypeSpelling(ty)),
            .offset = @intCast(offset),
            .bits = @intCast(bits),
            .alignment = @intCast(alignment),
            .source = if (file == self.file) pos else null,
        });
    }
};

/// A forced include (for example CMake's /FI...cmake_pch.hxx) can bring
/// in the selected header before Clang processes it as the main file.
/// Its include guard then leaves no cursor in the main FileID. Search
/// declarations by physical file and spelling offset, never just by name.
const Definition = struct {
    api: *const Api,
    file: ?*anyopaque,
    offset: c_uint,
    found: ?Api.Cursor = null,

    fn visit(cursor: Api.Cursor, _: Api.Cursor, ctx: ?*anyopaque) callconv(.c) c_uint {
        const self: *Definition = @ptrCast(@alignCast(ctx.?));
        switch (@as(Api.CursorKind, @fromBackingInt(@intCast(cursor.kind)))) {
            .namespace, .linkage => return 2,
            .class, .structure, .union_type => {},
            else => return 1,
        }
        var file: ?*anyopaque = null;
        var pos: c_uint = 0;
        self.api.getFileLocation(self.api.getCursorLocation(cursor), &file, null, null, &pos);
        if (file != self.file or pos > self.offset) return 1;
        if (pos == self.offset and self.api.isCursorDefinition(cursor) != 0) {
            self.found = cursor;
            return 0;
        }
        return 2;
    }

    fn find(api: *const Api, tu: ?*anyopaque, file: ?*anyopaque, offset: c_uint) !Api.Cursor {
        const cursor = api.getCursor(tu, api.getLocationForOffset(tu, file, offset));
        switch (@as(Api.CursorKind, @fromBackingInt(@intCast(cursor.kind)))) {
            .structure, .class, .union_type => if (api.isCursorDefinition(cursor) != 0) return cursor,
            else => {},
        }
        var search: Definition = .{ .api = api, .file = file, .offset = offset };
        _ = api.visitChildren(api.getTranslationUnitCursor(tu), visit, @ptrCast(&search));
        return search.found orelse error.IncompleteRecord;
    }
};

pub const Input = struct {
    dll: Str,
    options: Options,
    buffers: []Unsaved,
    offset: usize,
    name: Str,
};

/// Run only on a worker. All result strings and rows belong to its arena.
/// No project program is built, linked or executed.
pub fn read(self: *Layout, a: Allocator, io: std.Io, input: Input) !void {
    var api = try Api.open(input.dll);
    defer api.close();
    const index = api.createIndex(1, 0) orelse return error.LayoutToolMissing;
    defer api.disposeIndex(index);
    const args = try flags.collect(a, io, &api, input.options);
    const path = input.options.file;
    var tu: ?*anyopaque = null;
    // Skip function bodies, but retain types and all field declarations.
    const result = api.parseTranslationUnit2(index, path, args.ptr, @intCast(args.len), input.buffers.ptr, @intCast(input.buffers.len), 0x40, &tu);
    if (result != 0 or tu == null) return error.LayoutParseFailed;
    defer api.disposeTranslationUnit(tu);
    var pointer_bytes: i64 = 0;
    if (api.getTranslationUnitTargetInfo(tu)) |target| {
        defer api.TargetInfo_dispose(target);
        self.target = try api.copy(a, api.TargetInfo_getTriple(target));
        pointer_bytes = @divExact(api.TargetInfo_getPointerWidth(target), 8);
    }
    for (0..api.getNumDiagnostics(tu)) |i| {
        const diag = api.getDiagnostic(tu, @intCast(i)) orelse continue;
        defer api.disposeDiagnostic(diag);
        if (api.getDiagnosticSeverity(diag) >= 3) {
            self.diagnostic = try api.copy(a, api.getDiagnosticSpelling(diag));
            return error.LayoutParseFailed;
        }
    }
    const file = api.getFile(tu, path) orelse return error.LayoutParseFailed;
    const cursor = try Definition.find(&api, tu, file, @intCast(input.offset));
    if (api.isInvalidDeclaration(cursor) != 0) return error.IncompleteRecord;
    const kind: Api.CursorKind = @fromBackingInt(@intCast(cursor.kind));
    self.union_type = kind == .union_type;
    self.name = try api.copy(a, api.getCursorSpelling(cursor));
    if (!std.mem.eql(u8, self.name, input.name)) return error.IncompleteRecord;
    const record = api.getCursorType(cursor);
    const size = api.Type_getSizeOf(record);
    const alignment = api.Type_getAlignOf(record);
    if (size <= 0 or alignment <= 0 or alignment > std.math.maxInt(u32)) return error.IncompleteRecord;
    self.size = @intCast(size);
    self.alignment = @intCast(alignment);
    var collector = Collector{ .api = &api, .a = a, .layout = self, .file = file, .pointer_bytes = pointer_bytes };
    _ = api.visitChildren(cursor, Collector.visit, @ptrCast(&collector));
    if (collector.failure) |err| return err;
    try self.describe(a, collector.fields.items);
}

test "field gaps include tail padding and never double count overlapping storage" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var layout: Layout = .{ .size = 12, .alignment = 4 };
    var rows = [_]Row{
        .{ .kind = .field, .offset = 32, .bits = 32 },
        .{ .kind = .field, .offset = 0, .bits = 8 },
        .{ .kind = .bit_field, .offset = 64, .bits = 3 },
        .{ .kind = .field, .offset = 32, .bits = 16 },
    };
    try layout.describe(arena.allocator(), &rows);
    try t.expectEqual(53, layout.padding);
    try t.expectEqual(6, layout.rows.len);
    try t.expectEqual(24, layout.rows[1].bits);
    var polymorphic: Layout = .{ .size = 16, .alignment = 8, .has_implicit = true };
    try polymorphic.describe(arena.allocator(), rows[0..1]);
    try t.expectEqual(0, polymorphic.padding);
    try t.expectEqual(Kind.implicit, polymorphic.rows[1].kind);
}

test {
    _ = flags;
}

test "local Clang reads live C++ buffers, packing, fields and bases" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = std.Io.Dir.cwd().realPathFileAlloc(t.io, "tools/lsp/clang-layout/bin/libclang.dll", a) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "packet.cpp", .data = "struct Old {};" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const file = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(t.io, "packet.cpp", a), 0);
    const text =
        \\struct Packet { char tag; int length; short flags; };
        \\#pragma pack(push, 1)
        \\struct Packed { char tag; int length; };
        \\#pragma pack(pop)
        \\using Ref = const char &;
        \\struct References { Ref data; float &&value; };
        \\struct Base { int n; };
        \\struct Child : Base { unsigned low:3; unsigned high:5; };
    ;
    var buffers = [_]Unsaved{.{ .filename = file, .contents = text, .length = text.len }};
    var input: Input = .{ .dll = dll, .options = .{ .root = root, .file = file, .language = .cpp }, .buffers = &buffers, .name = "Packet", .offset = 7 };
    var layout: Layout = .{};
    try layout.read(a, t.io, input);
    try t.expectEqual(12, layout.size);
    try t.expectEqual(4, layout.alignment);
    try t.expectEqual(40, layout.padding);
    try t.expectEqual(5, layout.rows.len);
    try t.expectEqualStrings("length", layout.rows[2].name);
    try t.expectEqual(32, layout.rows[2].offset);
    try t.expectEqual(std.mem.find(u8, text, "length"), layout.rows[2].source);
    try t.expect(layout.target.len > 0);
    layout = .{};
    input.name = "Packed";
    input.offset = std.mem.find(u8, text, input.name).?;
    try layout.read(a, t.io, input);
    try t.expectEqual(5, layout.size);
    try t.expectEqual(1, layout.alignment);
    try t.expectEqual(0, layout.padding);
    try t.expectEqual(8, layout.rows[1].offset);
    layout = .{};
    input.name = "Child";
    input.offset = std.mem.find(u8, text, input.name).?;
    try layout.read(a, t.io, input);
    try t.expectEqual(Kind.base, layout.rows[0].kind);
    try t.expectEqual(0, layout.rows[0].offset);
    try t.expectEqual(Kind.bit_field, layout.rows[1].kind);
    try t.expectEqual(32, layout.rows[1].offset);
    try t.expectEqual(35, layout.rows[2].offset);
    try t.expectEqual(5, layout.rows[2].bits);
    layout = .{};
    input.name = "References";
    input.offset = std.mem.find(u8, text, input.name).?;
    try layout.read(a, t.io, input);
    try t.expectEqual(16, layout.size);
    try t.expectEqual(2, layout.rows.len);
    try t.expectEqual(64, layout.rows[0].bits);
    try t.expectEqual(64, layout.rows[1].offset);
    try t.expectEqual(0, layout.padding);
}

test "C compilation configuration controls cross-target widths, packing and flexible arrays" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = std.Io.Dir.cwd().realPathFileAlloc(t.io, "tools/lsp/clang-layout/bin/libclang.dll", a) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\#include "config.h"
        \\struct Packed { char tag; WORD *ptr; WORD body[]; };
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "native.c", .data = text });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "config.h", .data = "#error expected unsaved header" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const file = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(t.io, "native.c", a), 0);
    const header = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(t.io, "config.h", a), 0);
    const config = "#if PROFILE != 3\n#error wrong configuration\n#endif\ntypedef unsigned int WORD;\n";
    const db = try std.json.Stringify.valueAlloc(a, .{.{
        .file = @as([]const u8, file),
        .directory = root,
        .arguments = .{ "clang", "--target=i686-pc-windows-msvc", "-DPROFILE=3", "-fpack-struct=2", "-c", "native.c" },
    }}, .{});
    try tmp.dir.writeFile(t.io, .{ .sub_path = "compile_commands.json", .data = db });
    var buffers = [_]Unsaved{.{ .filename = header, .contents = config, .length = config.len }};
    var layout: Layout = .{};
    try layout.read(a, t.io, .{ .dll = dll, .options = .{ .root = root, .file = file, .language = .c }, .buffers = &buffers, .offset = std.mem.find(u8, text, "Packed").?, .name = "Packed" });
    try t.expectEqual(6, layout.size);
    try t.expectEqual(2, layout.alignment);
    try t.expectEqual(8, layout.padding);
    try t.expectEqual(16, layout.rows[2].offset);
    try t.expectEqual(32, layout.rows[2].bits);
    try t.expectEqual(0, layout.rows[3].bits);
}

test "optional LLVM checkout parses the same StringRef token as the visualizer" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = try t.environ.createMap(a);
    const base = env.get("ZIDE_TEST_LAYOUT_ROOT") orelse return;
    const root = try std.Io.Dir.cwd().realPathFileAlloc(t.io, base, a);
    const source = try std.fs.path.join(a, &.{ root, "llvm/include/llvm/ADT/StringRef.h" });
    const dll = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "tools/lsp/clang-layout/bin/libclang.dll", a);
    var doc = try @import("../document.zig").load(a, t.io, source);
    defer doc.deinit();
    const Decl = @import("../inheritance.zig");
    var types: std.ArrayList(Decl.Type) = .empty;
    try Decl.collect(a, .cpp, doc.path, doc.text(), &types);
    const at = std.mem.find(u8, doc.text(), "StringRef {") orelse return error.LlvmFixtureChanged;
    for (types.items) |ty| {
        if (at < ty.start or at >= ty.end) continue;
        try t.expectEqualStrings("StringRef", ty.name);
        try t.expectEqual(at, ty.name_offset);
        const file = try a.dupeSentinel(u8, doc.path, 0);
        var buffers = [_]Unsaved{.{ .filename = file, .contents = doc.text().ptr, .length = @intCast(doc.text().len) }};
        var value: Layout = .{};
        value.read(a, t.io, .{ .dll = dll, .options = .{ .root = root, .file = file, .language = .cpp }, .buffers = &buffers, .name = ty.name, .offset = ty.name_offset }) catch |err| {
            std.debug.print("LLVM record: {s} {s}, error {s}\n", .{ value.name, value.diagnostic, @errorName(err) });
            return err;
        };
        try t.expectEqual(2, value.rows.len);
        try t.expectEqualStrings("Data", value.rows[0].name);
        try t.expectEqualStrings("Length", value.rows[1].name);
        try t.expectEqual(value.alignment * 8, value.rows[1].offset);
        try t.expectEqual(0, value.padding);
        return;
    }
    return error.StringRefNotIndexed;
}

test "CMake forced includes find the selected definition in the earlier header instance" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = std.Io.Dir.cwd().realPathFileAlloc(t.io, "tools/lsp/clang-layout/bin/libclang.dll", a) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const text =
        \\#ifndef UNIT_HPP
        \\#define UNIT_HPP
        \\namespace first { struct Token { double wrong; }; }
        \\namespace second { struct Token { int id; }; }
        \\#endif
    ;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "unit.hpp", .data = text });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cmake_pch.hxx", .data = "#include \"unit.hpp\"\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "compile_flags.txt", .data = "/FIcmake_pch.hxx\n" });
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const file = try a.dupeSentinel(u8, try tmp.dir.realPathFileAlloc(t.io, "unit.hpp", a), 0);
    var layout: Layout = .{};
    try layout.read(a, t.io, .{ .dll = dll, .options = .{ .root = root, .file = file, .language = .cpp }, .buffers = &.{}, .offset = std.mem.findLast(u8, text, "Token").?, .name = "Token" });
    try t.expectEqual(4, layout.size);
    try t.expectEqualStrings("id", layout.rows[0].name);
}
