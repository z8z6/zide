//! ELF dynamic linkage from SHT_DYNAMIC or PT_DYNAMIC. Keep .symtab and
//! .dynsym distinct. Version requirements can associate imports with a DLL
//! or SO. Otherwise leave the owner unknown rather than guessing by name.
const std = @import("std");
const Info = @import("info.zig");
const bytes = @import("bytes.zig");
const Index = @import("links.zig");
const Allocator = std.mem.Allocator;
const Error = Index.Error;
const invalid = error.InvalidTable;
const Range = Info.Range;
const Version = struct { lib: u32, name: []const u8 };
const Image = @This();

a: Allocator,
info: *const Info,
data: []const u8,
index: *Index,
wide: bool,
endian: std.builtin.Endian,
versions: std.AutoHashMapUnmanaged(u16, Version) = .empty,
owners: std.StringHashMapUnmanaged(u32) = .empty,
versym: []const u8 = "",
dynamic: struct {
    strings: u64 = 0,
    length: u64 = 0,
    symbols: u64 = 0,
    stride: u64 = 0,
    hash: u64 = 0,
    gnu_hash: u64 = 0,
    versions: u64 = 0,
    needs: u64 = 0,
    need_count: u64 = 0,
} = .{},

fn contents(self: *const Image, s: *const Info.Section) []const u8 {
    return self.data[s.offset..][0..s.size];
}

fn field(self: *const Image, row: []const u8, at: usize) u32 {
    return bytes.read(u32, row, at, self.endian);
}

fn address(self: *const Image, row: []const u8, at: usize) u64 {
    return bytes.word(row, at, self.wide, self.endian);
}

fn resolve(self: *const Image, addr: u64) ?Range {
    return if (addr == 0) null else self.info.mapAddress(addr);
}

fn tagSection(self: *const Image, tag: u32) ?*const Info.Section {
    if (!self.info.segments) for (self.info.sections.items) |*s| if (s.tag == tag) return s;
    return null;
}

fn stringsFor(self: *const Image, s: *const Info.Section) ?Range {
    const strings = self.info.sectionById(s.link) orelse return null;
    if (strings.tag != 3) return null;
    return .{ .offset = strings.offset, .size = strings.size };
}

pub fn parse(index: *Index, a: Allocator, info: *const Info, data: []const u8) Error!void {
    var self: Image = .{ .index = index, .a = a, .info = info, .data = data, .wide = info.format == .elf64, .endian = info.endian };
    defer self.versions.deinit(a);
    defer self.owners.deinit(a);
    var dynamic = self.tagSection(6);
    for (info.programs.items) |*p| {
        if (p.tag == 2 and dynamic == null) dynamic = p;
        if (p.tag == 3 and p.size != 0) {
            _ = try index.library(a, .{ .kind = .interpreter, .name = index.name(self.contents(p), 0), .target = p.offset, .record = p.header });
        }
    }
    if (dynamic) |d| self.readDynamic(d) catch |err| switch (err) {
        invalid => index.malformed = true,
        else => return err,
    };
    var has_symbols = false;
    if (!info.segments) for (info.sections.items) |*s| {
        if (s.tag != 2 and s.tag != 11) continue;
        const strings = self.stringsFor(s) orelse {
            index.malformed = true;
            continue;
        };
        self.readSymbols(s.tag == 11, .{ .offset = s.offset, .size = s.size }, s.stride, strings) catch |err| switch (err) {
            invalid => {
                index.malformed = true;
                continue;
            },
            else => return err,
        };
        if (s.tag == 11) has_symbols = true;
    };
    if (!has_symbols and self.dynamic.symbols != 0) try self.strippedSymbols();
}

fn dynStrings(self: *const Image) ?Range {
    var strings = self.resolve(self.dynamic.strings) orelse return null;
    if (self.dynamic.length != 0) strings.size = @intCast(@min(self.dynamic.length, strings.size));
    return strings;
}

fn readDynamic(self: *Image, dyn: *const Info.Section) Error!void {
    const table = self.contents(dyn);
    const word: usize = if (self.wide) 8 else 4;
    var pos: usize = 0;
    const d = &self.dynamic;
    // DT_NEEDED records can precede the string-table address.
    while (pos + word * 2 <= table.len) : (pos += word * 2) {
        try self.index.step();
        const value = self.address(table, pos + word);
        switch (self.address(table, pos)) {
            0 => break,
            4 => d.hash = value,
            5 => d.strings = value,
            6 => d.symbols = value,
            10 => d.length = value,
            11 => d.stride = value,
            0x6ffffef5 => d.gnu_hash = value,
            0x6ffffff0 => d.versions = value,
            0x6ffffffe => d.needs = value,
            0x6fffffff => d.need_count = value,
            else => {},
        }
    }
    const strings = (if (dyn.tag == 6) self.stringsFor(dyn) else null) orelse self.dynStrings() orelse return;
    const str = strings.slice(self.data);
    var cursor: usize = 0;
    while (cursor < pos) : (cursor += word * 2) {
        const kind: Index.Library.Kind = switch (self.address(table, cursor)) {
            1 => .needed,
            14 => .soname,
            15 => .rpath,
            29 => .runpath,
            0x7ffffffd => .auxiliary,
            0x7fffffff => .filter,
            else => continue,
        };
        const offset = self.address(table, cursor + word);
        if (offset >= str.len) {
            self.index.malformed = true;
            continue;
        }
        const name = self.index.name(str, offset);
        const lib = try self.index.library(self.a, .{
            .kind = kind,
            .name = name,
            .record = dyn.offset + cursor,
            .target = strings.offset + @as(usize, @intCast(offset)),
        });
        if (kind == .needed and name.len != 0) try self.owners.put(self.a, name, lib);
    }
    if (self.tagSection(0x6fffffff)) |s| {
        self.versym = self.contents(s);
    } else if (self.resolve(d.versions)) |span| self.versym = span.slice(self.data);
    if (self.tagSection(0x6ffffffe)) |s| {
        try self.requirements(self.contents(s), str);
    } else if (self.resolve(d.needs)) |span| try self.requirements(span.slice(self.data), str);
}

fn requirements(self: *Image, needs: []const u8, strings: []const u8) Error!void {
    var start: usize = 0;
    var count: usize = 0;
    while (start + 16 <= needs.len and (self.dynamic.need_count == 0 or count < self.dynamic.need_count)) : (count += 1) {
        try self.index.step();
        const n = bytes.read(u16, needs, start + 2, self.endian);
        const file = self.index.name(strings, self.field(needs, start + 4));
        const lib = self.owners.get(file) orelse Index.none;
        var aux = start + self.field(needs, start + 8);
        for (0..n) |_| {
            try self.index.step();
            if (aux + 16 > needs.len) return invalid;
            const id = bytes.read(u16, needs, aux + 6, self.endian) & 0x7fff;
            try self.versions.put(self.a, id, .{ .lib = lib, .name = self.index.name(strings, self.field(needs, aux + 8)) });
            const next = self.field(needs, aux + 12);
            if (next == 0) break;
            if (next < 16) return invalid;
            aux += next;
        }
        const advance = self.field(needs, start + 12);
        if (advance == 0) break;
        if (advance < 16) return invalid;
        start += advance;
    }
}

fn readSymbols(self: *Image, dyn: bool, table: Range, stride: u64, strings: Range) Error!void {
    const size: usize = if (self.wide) 24 else 16;
    if (stride < size or stride > table.size) return invalid;
    if (table.size % stride != 0) self.index.malformed = true;
    const step: usize = @intCast(stride);
    // Entry zero is STN_UNDEF, not a user-visible symbol.
    for (1..table.size / step) |i| {
        try self.index.step();
        const record = table.offset + step * i;
        const row = self.data[record..][0..size];
        const attr: usize = if (self.wide) 4 else 12;
        const bind = row[attr] >> 4;
        const kind = row[attr] & 0x0f;
        const visibility = row[attr + 1] & 3;
        const section = bytes.read(u16, row, attr + 2, self.endian);
        const name = self.index.name(strings.slice(self.data), self.field(row, 0));
        var sym: Index.Symbol = .{
            .table = if (dyn) .dynamic else .regular,
            .role = if (bind == 0) .local else if (section == 0) .imported else if (dyn and (visibility == 0 or visibility == 3)) .exported else .global,
            .name = name,
            .record = @intCast(record),
            .section = section,
            .address = self.address(row, if (self.wide) 8 else 4),
            .size = self.address(row, if (self.wide) 16 else 8),
            .binding = bind,
            .kind = kind,
            .visibility = visibility,
        };
        if (dyn and sym.role == .imported and (i + 1) * 2 <= self.versym.len) {
            const version = bytes.read(u16, self.versym, i * 2, self.endian) & 0x7fff;
            if (self.versions.get(version)) |ver| {
                sym.library = ver.lib;
                sym.extra = ver.name;
            }
        }
        try self.index.symbol(self.a, sym);
    }
}

fn strippedSymbols(self: *Image) Error!void {
    const d = &self.dynamic;
    const strings = self.dynStrings() orelse return invalid;
    var syms = self.resolve(d.symbols) orelse return invalid;
    const stride = if (d.stride != 0) d.stride else @as(u64, if (self.wide) 24 else 16);
    const count = if (self.resolve(d.hash)) |hash| blk: {
        if (hash.size < 8) return invalid;
        break :blk self.field(self.data, hash.offset + 4);
    } else if (self.resolve(d.gnu_hash)) |hash| try self.gnuSymbolCount(hash.slice(self.data)) else return;
    if (count == 0) return;
    if (count > syms.size / stride) return invalid;
    syms.size = @intCast(stride * count);
    try self.readSymbols(true, syms, stride, strings);
}

/// GNU hash stores only the first symbol of each bucket. Walk from the
/// largest bucket to its terminating chain bit, never into another mapping.
fn gnuSymbolCount(self: *Image, hash: []const u8) Error!u32 {
    if (hash.len < 16) return invalid;
    const n: usize = self.field(hash, 0);
    const first = self.field(hash, 4);
    const filter: usize = self.field(hash, 8);
    const buckets = 16 + filter * @as(usize, if (self.wide) 8 else 4);
    const chains = buckets + 4 * n;
    if (chains > hash.len) return invalid;
    var last: u32 = 0;
    for (0..n) |i| {
        try self.index.step();
        last = @max(last, self.field(hash, buckets + 4 * i));
    }
    if (last == 0) return first;
    if (last < first) return invalid;
    var pos = chains + 4 * @as(usize, last - first);
    while (pos + 4 <= hash.len) : (pos += 4) {
        try self.index.step();
        if (last == std.math.maxInt(u32)) return invalid;
        last += 1;
        if (self.field(hash, pos) & 1 != 0) return last;
    }
    return invalid;
}
