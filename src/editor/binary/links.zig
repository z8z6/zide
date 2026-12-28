//! Linkage is indexed only when a dependency or symbol view is first opened.
//! Records refer to bounded slices of the editor snapshot. A byte change
//! invalidates them before another query is served. Never resolve a library
//! by opening it, loading it into this process or invoking a system loader.
const std = @import("std");
const Info = @import("info.zig");
const Index = @This();
const Allocator = std.mem.Allocator;
pub const max_symbols = 262144;
pub const max_libraries = 4096;
pub const none = std.math.maxInt(u32);
pub const Error = Allocator.Error || error{ InvalidTable, Limit };

pub const Library = struct {
    pub const Kind = enum {
        import,
        delay,
        needed,
        interpreter,
        soname,
        rpath,
        runpath,
        filter,
        auxiliary,

        pub fn label(self: Kind) []const u8 {
            return switch (self) {
                .import => "IMPORT",
                .delay => "DELAY IMPORT",
                .needed => "DT_NEEDED",
                .interpreter => "PT_INTERP",
                .soname => "DT_SONAME",
                .rpath => "DT_RPATH",
                .runpath => "DT_RUNPATH",
                .filter => "DT_FILTER",
                .auxiliary => "DT_AUXILIARY",
            };
        }
    };
    kind: Kind,
    name: []const u8,
    record: usize,
    target: usize,
    count: usize = 0,
    address: ?u64 = null,
};

pub const Symbol = struct {
    pub const Table = enum {
        pe_import,
        pe_delay,
        pe_export,
        coff,
        dynamic,
        regular,
        archive,
        pub fn label(self: Table) []const u8 {
            return switch (self) {
                .pe_import => "Import",
                .pe_delay => "Delay",
                .pe_export => "Export",
                .coff => "COFF",
                .dynamic => ".dynsym",
                .regular => ".symtab",
                .archive => "AR",
            };
        }
    };
    /// A public symbol in an object or a static symbol table is not
    /// necessarily exported by the loader.
    pub const Role = enum { imported, exported, global, local };
    table: Table,
    role: Role,
    name: []const u8 = "",
    /// Version for ELF, forwarded target for PE.
    extra: []const u8 = "",
    record: u32,
    library: u32 = none,
    ordinal: u32 = none,
    section: u32 = none,
    target: u32 = none,
    address: u64 = 0,
    size: u64 = 0,
    binding: u8 = 0,
    kind: u8 = 0,
    visibility: u8 = 0,

    pub fn location(self: *const Symbol, info: *const Info) ?usize {
        if (self.target != none) return self.target;
        switch (self.table) {
            .dynamic, .regular, .coff => {
                if (self.section == 0 or self.section == none or self.kind == 6 and self.table != .coff) return null;
                if (info.sectionById(self.section)) |s| {
                    if (info.kind == .object or self.table == .coff) {
                        if (self.address < s.size) return s.offset + @as(usize, @intCast(self.address));
                        return null;
                    }
                    if (Info.mapped(s, self.address)) |span| return span.offset;
                    return null;
                }
                if (self.section >= 0xff00 or info.kind == .object) return null;
            },
            .pe_export => {},
            else => return null,
        }
        if (info.mapAddress(self.address)) |span| return span.offset;
        return null;
    }

    pub fn codeOffset(self: *const Symbol, info: *const Info) ?usize {
        if (self.role == .imported or self.table == .archive) return null;
        if (self.table == .pe_export and self.extra.len != 0) return null;
        if ((self.table == .regular or self.table == .dynamic) and
            (self.kind == 1 or self.kind == 4 or self.kind == 5 or self.kind == 6)) return null;
        const at = self.location(info) orelse return null;
        return if (info.codeAt(at) != null) at else null;
    }

    pub fn destination(self: *const Symbol, info: *const Info) usize {
        return self.location(info) orelse self.record;
    }

    pub fn typeLabel(self: *const Symbol) []const u8 {
        return switch (self.table) {
            .dynamic, .regular => switch (self.kind) {
                0 => "NOTYPE",
                1 => "OBJECT",
                2 => "FUNC",
                3 => "SECTION",
                4 => "FILE",
                5 => "COMMON",
                6 => "TLS",
                10 => "IFUNC",
                else => "OTHER",
            },
            .coff => switch (self.binding) {
                2 => "EXTERNAL",
                3 => "STATIC",
                6 => "LABEL",
                103 => "FILE",
                105 => "WEAK",
                else => "COFF",
            },
            .pe_export => if (self.extra.len != 0) "Forward" else "Export",
            else => self.table.label(),
        };
    }

    pub fn bindLabel(self: *const Symbol) []const u8 {
        return switch (self.table) {
            .dynamic, .regular => switch (self.binding) {
                0 => "LOCAL",
                1 => "GLOBAL",
                2 => "WEAK",
                10 => "UNIQUE",
                else => "OTHER",
            },
            else => "",
        };
    }
};

libraries: std.ArrayList(Library) = .empty,
symbols: std.ArrayList(Symbol) = .empty,
valid: bool = false,
malformed: bool = false,
limited: bool = false,
/// The same bytes can be referenced by many headers. Bound total work as
/// well as individual table lengths, including scans of long string tables.
work: usize = 0,
string_bytes: usize = 0,

pub fn deinit(self: *Index, a: Allocator) void {
    self.libraries.deinit(a);
    self.symbols.deinit(a);
    self.* = .{};
}

pub fn refresh(self: *Index, a: Allocator, info: *const Info, bytes: []const u8) !void {
    if (self.valid) return;
    self.libraries.clearRetainingCapacity();
    self.symbols.clearRetainingCapacity();
    self.* = .{ .libraries = self.libraries, .symbols = self.symbols };
    const result = switch (info.format) {
        .pe32, .pe64, .coff => @import("pe_links.zig").parse(self, a, info, bytes),
        .elf32, .elf64 => @import("elf_links.zig").parse(self, a, info, bytes),
        .archive => @import("pe_links.zig").archive(self, a, info, bytes),
        else => {},
    };
    result catch |err| switch (err) {
        error.InvalidTable => self.malformed = true,
        error.Limit => self.limited = true,
        error.OutOfMemory => return error.OutOfMemory,
    };
    self.valid = true;
}

pub fn step(self: *Index) Error!void {
    self.work += 1;
    if (self.work > max_symbols * 4) return error.Limit;
}

pub fn name(self: *Index, table: []const u8, at: u64) []const u8 {
    if (at >= table.len) {
        self.malformed = true;
        return "";
    }
    const tail = table[@intCast(at)..];
    if (self.string_bytes >= 32 * 1024 * 1024) {
        self.limited = true;
        return "";
    }
    const value = std.mem.sliceTo(tail[0..@min(4096, tail.len)], 0);
    self.string_bytes += value.len;
    if (value.len == tail.len) self.malformed = true;
    if (value.len == 4096) self.limited = true;
    return safe(value);
}

pub fn safe(text: []const u8) []const u8 {
    if (!std.unicode.utf8ValidateSlice(text)) return "<?>";
    for (text) |b| if (b < 32 or b == 127) return "<?>";
    return text;
}

pub fn library(self: *Index, a: Allocator, lib: Library) Error!u32 {
    if (self.libraries.items.len >= max_libraries) return error.Limit;
    const id = self.libraries.items.len;
    try self.libraries.append(a, lib);
    return @intCast(id);
}

pub fn symbol(self: *Index, a: Allocator, sym: Symbol) Error!void {
    if (self.symbols.items.len >= max_symbols) return error.Limit;
    try self.symbols.append(a, sym);
    if (sym.library < self.libraries.items.len) self.libraries.items[sym.library].count += 1;
}

pub fn owner(self: *const Index, sym: *const Symbol) []const u8 {
    return if (sym.library < self.libraries.items.len) self.libraries.items[sym.library].name else "";
}
