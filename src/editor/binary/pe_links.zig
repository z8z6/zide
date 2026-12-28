//! PE imports (including delayed/ordinal imports), exports, COFF symbols
//! and the common first linker member of SysV/COFF archives.
const std = @import("std");
const bytes = @import("bytes.zig");
const Info = @import("info.zig");
const Index = @import("links.zig");
const Allocator = std.mem.Allocator;
const Error = Index.Error;
const invalid = error.InvalidTable;

fn le(data: []const u8, pos: usize) u32 {
    return bytes.read(u32, data, pos, .little);
}

const Image = struct {
    index: *Index,
    a: Allocator,
    info: *const Info,
    data: []const u8,
    last: ?*const Info.Section = null,
    probes: usize = 0,

    fn resolve(self: *Image, rva: u64) Error!Info.Range {
        if (rva == 0) return invalid;
        if (self.last) |section| if (Info.mapped(section, rva)) |span| return span;
        if (rva < self.info.header_size) return self.info.mapAddress(rva).?;
        for (self.info.sections.items) |*section| {
            self.probes += 1;
            if (self.probes > 4 * 1024 * 1024) return error.Limit;
            if (Info.mapped(section, rva)) |span| {
                self.last = section;
                return span;
            }
        }
        return invalid;
    }

    fn string(self: *Image, rva: u64) Error![]const u8 {
        const range = try self.resolve(rva);
        return self.index.name(range.slice(self.data), 0);
    }

    fn address(self: *Image, value: u64, va: bool) Error!u64 {
        if (!va or value == 0) return value;
        const base = self.info.image_base orelse return invalid;
        if (value < base) return invalid;
        return value - base;
    }

    fn imports(self: *Image, dir: *const Info.Section, delay: bool) Error!void {
        const len: usize = if (delay) 32 else 20;
        const raw = self.data[dir.offset..][0..dir.size];
        var at: usize = 0;
        while (at + len <= raw.len) : (at += len) {
            try self.index.step();
            const row = raw[at..][0..len];
            if (std.mem.allEqual(u8, row, 0)) return;
            self.descriptor(row, dir.offset + at, delay) catch |err| switch (err) {
                invalid => self.index.malformed = true,
                else => return err,
            };
        }
    }

    fn descriptor(self: *Image, row: []const u8, record: usize, delay: bool) Error!void {
        const va = delay and le(row, 0) & 1 == 0;
        const dll = try self.address(le(row, if (delay) 4 else 12), va);
        const lookup = try self.address(le(row, if (delay) 16 else 0), va);
        const iat = try self.address(le(row, if (delay) 12 else 16), va);
        const range = try self.resolve(dll);
        const lib = try self.index.library(self.a, .{
            .kind = if (delay) .delay else .import,
            .name = self.index.name(range.slice(self.data), 0),
            .target = range.offset,
            .record = record,
            .address = iat,
        });
        const table = try self.resolve(if (lookup != 0) lookup else iat);
        const wide = self.info.format == .pe64;
        const stride: usize = if (wide) 8 else 4;
        const flag: u64 = if (wide) 1 << 63 else 1 << 31;
        var i: usize = 0;
        while (i + stride <= table.size) : (i += stride) {
            try self.index.step();
            const entry = table.offset + i;
            const value = bytes.word(self.data, entry, wide, .little);
            if (value == 0) return;
            var sym = Index.Symbol{
                .table = if (delay) .pe_delay else .pe_import,
                .role = .imported,
                .library = lib,
                .record = @intCast(entry),
                .address = iat + i,
            };
            if (value & flag != 0) {
                sym.ordinal = @truncate(value & 0xffff);
            } else {
                const name_rva = try self.address(value, va);
                const span = self.resolve(name_rva) catch |err| switch (err) {
                    invalid => {
                        self.index.malformed = true;
                        continue;
                    },
                    else => return err,
                };
                sym.name = self.index.name(span.slice(self.data), 2);
            }
            try self.index.symbol(self.a, sym);
        }
        self.index.malformed = true;
    }

    fn exports(self: *Image, dir: *const Info.Section) Error!void {
        if (dir.size < 40) return invalid;
        const head = self.data[dir.offset..][0..40];
        const base = le(head, 16);
        const count = le(head, 20);
        const named = le(head, 24);
        if (count == 0) return;
        const addresses = try self.resolve(le(head, 28));
        const n = @min(count, addresses.size / 4, Index.max_symbols);
        if (n < count) self.index.limited = true;
        const seen = try self.a.alloc(bool, n);
        defer self.a.free(seen);
        @memset(seen, false);
        if (named != 0) {
            const names = try self.resolve(le(head, 32));
            const ordinals = try self.resolve(le(head, 36));
            const length = @min(named, names.size / 4, ordinals.size / 2, Index.max_symbols);
            if (length < named) self.index.limited = true;
            for (0..length) |i| {
                const id = bytes.read(u16, self.data, ordinals.offset + 2 * i, .little);
                if (id >= n) {
                    self.index.malformed = true;
                    continue;
                }
                const name = self.string(le(self.data, names.offset + 4 * i)) catch |err| switch (err) {
                    invalid => {
                        self.index.malformed = true;
                        continue;
                    },
                    else => return err,
                };
                try self.exportEntry(dir, addresses.offset + 4 * @as(usize, id), base +| id, name);
                seen[id] = true;
            }
        }
        for (seen, 0..) |found, i| if (!found)
            try self.exportEntry(dir, addresses.offset + 4 * i, base +| @as(u32, @intCast(i)), "");
    }

    fn exportEntry(self: *Image, dir: *const Info.Section, offset: usize, ordinal: u32, name: []const u8) Error!void {
        const rva = le(self.data, offset);
        if (rva == 0) return;
        const start = dir.address orelse return invalid;
        const forward = rva >= start and rva - start < dir.size;
        try self.index.symbol(self.a, .{
            .table = .pe_export,
            .role = .exported,
            .ordinal = ordinal,
            .record = @intCast(offset),
            .name = name,
            .address = rva,
            .extra = if (forward) self.index.name(self.data[dir.offset..][0..dir.size], rva - start) else "",
        });
    }

    fn symbols(self: *Image) Error!void {
        const start = self.info.symbol_table;
        const count: usize = self.info.symbol_count;
        if (count == 0 or start == 0) return;
        const table = bytes.part(self.data, start, count * 18) orelse return invalid;
        const offset = start + table.len;
        const strings = if (offset + 4 <= self.data.len)
            bytes.part(self.data, offset, le(self.data, offset)) orelse ""
        else
            "";
        var i: usize = 0;
        while (i < count) {
            try self.index.step();
            const entry = table[18 * i ..][0..18];
            const name = if (le(entry, 0) == 0) self.index.name(strings, le(entry, 4)) else Index.safe(std.mem.sliceTo(entry[0..8], 0));
            const id = bytes.read(u16, entry, 12, .little);
            const external = entry[16] == 2 or entry[16] == 105;
            try self.index.symbol(self.a, .{
                .table = .coff,
                .role = if (!external) .local else if (id == 0 and le(entry, 8) == 0) .imported else .global,
                .record = @intCast(start + i * 18),
                .section = id,
                .name = name,
                .address = le(entry, 8),
                .binding = entry[16],
                .kind = entry[14],
            });
            i += 1 + @as(usize, entry[17]);
        }
        if (i > count) return invalid;
    }
};

pub fn parse(index: *Index, a: Allocator, info: *const Info, data: []const u8) Error!void {
    var image: Image = .{ .index = index, .a = a, .info = info, .data = data };
    for (info.directories.items) |*dir| {
        const result = switch (dir.index) {
            0 => image.exports(dir),
            1, 13 => image.imports(dir, dir.index == 13),
            else => continue,
        };
        result catch |err| switch (err) {
            invalid => index.malformed = true,
            else => return err,
        };
    }
    try image.symbols();
}

pub fn archive(index: *Index, a: Allocator, info: *const Info, data: []const u8) Error!void {
    for (info.sections.items) |*member| {
        if (!member.metadata) continue;
        const wide = std.mem.eql(u8, member.name(), "/SYM64/");
        if (!wide and !std.mem.eql(u8, member.name(), "/")) continue;
        const stride: usize = if (wide) 8 else 4;
        const payload = data[member.offset..][0..member.size];
        if (payload.len < stride) return invalid;
        const n = bytes.word(payload, 0, wide, .big);
        if (n > payload.len / stride - 1) return invalid;
        var start = (1 + @as(usize, @intCast(n))) * stride;
        for (0..@intCast(n)) |i| {
            try index.step();
            const at = (i + 1) * stride;
            const offset = bytes.word(payload, at, wide, .big);
            const end = std.mem.findScalar(u8, payload[start..][0..@min(65536, payload.len - start)], 0) orelse return invalid;
            if (offset < data.len) {
                try index.symbol(a, .{
                    .table = .archive,
                    .role = .global,
                    .record = @intCast(member.offset + at),
                    .name = Index.safe(payload[start..][0..@min(4096, end)]),
                    .target = @intCast(offset),
                });
            } else index.malformed = true;
            start += end + 1;
        }
        return;
    }
}
