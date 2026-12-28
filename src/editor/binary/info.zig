//! A file-layout index. Only validated, file-backed ranges go into the map.
//! A malformed header never prevents access to the underlying bytes.
const std = @import("std");
const Info = @This();
const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;
const Error = Allocator.Error || error{InvalidHeader};
const bad = error.InvalidHeader;
pub const max_sections = 4096;

pub const Format = enum {
    raw,
    elf32,
    elf64,
    pe32,
    pe64,
    coff,
    archive,

    pub fn label(self: Format) []const u8 {
        return switch (self) {
            .raw => "HEX",
            .elf32 => "ELF32",
            .elf64 => "ELF64",
            .pe32 => "PE32",
            .pe64 => "PE32+",
            .coff => "COFF",
            .archive => "AR",
        };
    }
};

pub const Kind = enum { executable, shared, object, library, core, unknown };
pub const Section = struct {
    /// Offset and size refer strictly to bytes on disk, even for .bss.
    offset: usize,
    size: usize,
    header: usize,
    /// Original table index, including skipped entries. PE section numbers
    /// start at 1, ELF program headers and PE directories start at 0.
    index: u32 = 0,
    tag: u32 = 0,
    flags: u64 = 0,
    alignment: u64 = 0,
    link: u32 = 0,
    stride: u64 = 0,
    readable: bool = false,
    physical: ?u64 = null,
    address: ?u64 = null,
    virtual_size: u64 = 0,
    executable: bool = false,
    writable: bool = false,
    metadata: bool = false,
    import_record: bool = false,
    member: ?Format = null,
    external_size: ?u64 = null,
    name_buf: [96]u8 = undefined,
    name_len: u8 = 0,

    pub fn name(self: *const Section) []const u8 {
        return if (self.name_len == 0) "—" else self.name_buf[0..self.name_len];
    }

    pub fn target(self: *const Section) usize {
        return if (self.size != 0) self.offset else self.header;
    }

    fn setName(self: *Section, source: []const u8) void {
        var end = @min(source.len, self.name_buf.len);
        // A fixed preview must not split a UTF-8 code point at the boundary.
        if (source.len > end) {
            while (end > 0 and source[end] & 0xc0 == 0x80) end -= 1;
        }
        const s = std.mem.sliceTo(source[0..end], 0);
        @memcpy(self.name_buf[0..s.len], s);
        self.name_len = @intCast(s.len);
        const valid = std.unicode.utf8ValidateSlice(s);
        for (self.name_buf[0..s.len]) |*b| {
            if (b.* < 32 or b.* == 127 or (!valid and b.* >= 128)) b.* = '?';
        }
    }

    fn setImport(self: *Section, symbol: []const u8, object: []const u8) void {
        self.import_record = true;
        var buf: [96]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{s} · {s}", .{ symbol, object }) catch symbol;
        self.setName(label);
    }

    fn fallbackName(self: *Section, index: usize) void {
        if (self.name_len != 0) return;
        const label = std.fmt.bufPrint(&self.name_buf, "#{d}", .{index}) catch unreachable;
        self.name_len = @intCast(label.len);
    }
};

format: Format = .raw,
kind: Kind = .unknown,
endian: Endian = .little,
machine: ?u16 = null,
/// PE uses relative virtual addresses. ELF uses virtual addresses.
entry: ?u64 = null,
image_base: ?u64 = null,
sections: std.ArrayList(Section) = .empty,
/// ELF program headers coexist with sections. PE has data directories,
/// not ELF-style program headers. Neither table is inferred from the other.
programs: std.ArrayList(Section) = .empty,
directories: std.ArrayList(Section) = .empty,
header_size: usize = 0,
file_alignment: u32 = 0,
symbol_table: usize = 0,
symbol_count: u32 = 0,
/// Exclude linker indices and long-name tables from the displayed member
/// count, but keep their file ranges available for navigation.
member_count: usize = 0,
thin_archive: bool = false,
segments: bool = false,
malformed: bool = false,
limited: bool = false,

pub fn architecture(self: *const Info) []const u8 {
    const code = self.machine orelse return "";
    return switch (self.format) {
        .elf32, .elf64 => switch (code) {
            2 => "SPARC",
            3 => "x86",
            8 => "MIPS",
            20 => "PowerPC",
            21 => "PowerPC64",
            22 => "s390",
            40 => "ARM",
            62 => "x86-64",
            183 => "ARM64",
            243 => "RISC-V",
            247 => "BPF",
            258 => "LoongArch",
            else => "",
        },
        else => coffArch(code),
    };
}

fn coffArch(code: u16) []const u8 {
    return switch (code) {
        0x014c => "x86",
        0x0166, 0x0266, 0x0366, 0x0466 => "MIPS",
        0x01c0, 0x01c2, 0x01c4 => "ARM",
        0x01f0, 0x01f1 => "PowerPC",
        0x0200 => "IA-64",
        0x5032, 0x5064, 0x5128 => "RISC-V",
        0x6232, 0x6264 => "LoongArch",
        0x8664 => "x86-64",
        0xa641 => "ARM64EC",
        0xa64e => "ARM64X",
        0xaa64 => "ARM64",
        else => "",
    };
}

pub fn sectionAt(self: *const Info, pos: usize) ?usize {
    for (self.sections.items, 0..) |*s, i| {
        if (pos >= s.offset and pos - s.offset < s.size) return i;
    }
    return null;
}

pub const Range = struct {
    offset: usize,
    size: usize,
    pub fn slice(self: Range, bytes: []const u8) []const u8 {
        return bytes[self.offset..][0..self.size];
    }
};

pub fn numbered(table: []const Section, id: u32) ?*const Section {
    var left: usize = 0;
    var right = table.len;
    while (left < right) {
        const mid = left + (right - left) / 2;
        if (table[mid].index < id) left = mid + 1 else right = mid;
    }
    return if (left < table.len and table[left].index == id) &table[left] else null;
}

pub fn sectionById(self: *const Info, id: u32) ?*const Section {
    return if (self.segments) null else numbered(self.sections.items, id);
}

pub fn mapped(s: *const Section, address: u64) ?Range {
    const start = s.address orelse return null;
    if (address < start or address - start >= s.size) return null;
    const delta: usize = @intCast(address - start);
    return .{ .offset = s.offset + delta, .size = s.size - delta };
}

/// PE uses RVAs here, ELF uses VAs. Never return the zero-filled tail of
/// a load mapping, even when the virtual size exceeds the on-disk size.
pub fn mapAddress(self: *const Info, address: u64) ?Range {
    if (address < self.header_size) return .{ .offset = @intCast(address), .size = self.header_size - @as(usize, @intCast(address)) };
    for (self.programs.items) |*program| {
        if (program.tag == 1) if (mapped(program, address)) |span| return span;
    }
    for (self.sections.items) |*s| if (mapped(s, address)) |span| return span;
    return null;
}

pub fn entryOffset(self: *const Info) ?usize {
    const address = self.entry orelse return null;
    if (address == 0) return null;
    return (self.mapAddress(address) orelse return null).offset;
}

pub const Code = struct {
    offset: usize,
    size: usize,
    address: u64,
    name: []const u8,

    pub fn contains(self: Code, pos: usize) bool {
        return pos >= self.offset and pos - self.offset < self.size;
    }
};

/// Prefer the precise executable section. A stripped ELF may retain only
/// PT_LOAD mappings. Do not decode a non-code section within a code mapping.
pub fn codeAt(self: *const Info, pos: usize) ?Code {
    if (self.sectionAt(pos)) |i| {
        const range = self.codeRange(&self.sections.items[i]) orelse return null;
        return if (range.contains(pos)) range else null;
    }
    for (self.programs.items) |*p| {
        if (p.tag == 1 and pos >= p.offset and pos - p.offset < p.size) {
            const range = self.codeRange(p) orelse return null;
            return if (range.contains(pos)) range else null;
        }
    }
    return null;
}

pub fn codeRange(self: *const Info, range: *const Section) ?Code {
    if (!range.executable or range.size == 0) return null;
    const size = if (range.virtual_size != 0) @min(range.size, range.virtual_size) else range.size;
    const address = std.math.add(u64, self.image_base orelse 0, range.address orelse 0) catch return null;
    if (size > std.math.maxInt(u64) - address) return null;
    return .{ .offset = range.offset, .size = @intCast(size), .address = address, .name = range.name() };
}

const Reader = @import("bytes.zig");
const word = Reader.word;
const read = Reader.read;
const part = Reader.part;

/// A PT_LOAD can start with headers, constants or padding. Prefer a real
/// executable section within it. Stripped images can use their entry PC.
pub fn programCode(self: *const Info, p: *const Section) ?usize {
    if (p.tag != 1 or !p.executable or p.size == 0) return null;
    if (!self.segments) for (self.sections.items) |*s| {
        if (s.offset >= p.offset and s.offset - p.offset < p.size and self.codeRange(s) != null) return s.offset;
    };
    if (self.entryOffset()) |offset| {
        if (offset >= p.offset and offset - p.offset < p.size and self.codeAt(offset) != null) return offset;
    }
    if (self.codeAt(p.offset) != null) return p.offset;
    return null;
}

fn starts(data: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, data, prefix);
}

fn isCoff(data: []const u8) bool {
    // COFF has no magic. Require a known target, object header and a complete
    // first section header before treating an arbitrary path as an object.
    return data.len >= 60 and coffArch(read(u16, data, 0, .little)).len != 0 and
        read(u16, data, 2, .little) > 0 and read(u16, data, 16, .little) == 0;
}

/// Short COFF import objects have a different header from regular objects.
/// Their ar member names are often identical, so include the symbol in the
/// label. Bound the name read even if the declared payload is enormous.
fn importSymbol(data: []const u8) ?[]const u8 {
    if (data.len < 20 or !starts(data, "\x00\x00\xff\xff\x00\x00")) return null;
    if (coffArch(read(u16, data, 6, .little)).len == 0) return null;
    const payload = part(data, 20, read(u32, data, 12, .little)) orelse return null;
    if (payload.len < 4 or payload[0] == 0 or payload[payload.len - 1] != 0) return null;
    return std.mem.sliceTo(payload[0..@min(payload.len, 96)], 0);
}

fn signature(data: []const u8) Format {
    if (starts(data, "\x7fELF")) return if (data.len > 4 and data[4] == 2) .elf64 else .elf32;
    if (starts(data, std.coff.archive_signature) or starts(data, "!<thin>\n")) return .archive;
    if (starts(data, "MZ") and data.len >= 64) {
        const pe = read(u32, data, 60, .little);
        if (part(data, pe, 4)) |magic| if (starts(magic, std.coff.pe_signature)) {
            const opt = part(data, @as(u64, pe) + 24, 2) orelse return .pe32;
            return if (read(u16, opt, 0, .little) == 0x20b) .pe64 else .pe32;
        };
    }
    if (isCoff(data) or importSymbol(data) != null) return .coff;
    return .raw;
}

/// Only a hint for unopened files. Once loaded, the header wins over the suffix.
pub fn pathKind(path: []const u8) ?Kind {
    const name = std.fs.path.basename(path);
    const ext = std.fs.path.extension(name);
    for ([_]struct { []const u8, Kind }{
        .{ ".exe", .executable }, .{ ".sys", .executable }, .{ ".efi", .executable },
        .{ ".dll", .shared },     .{ ".ocx", .shared },     .{ ".pyd", .shared },
        .{ ".so", .shared },      .{ ".o", .object },       .{ ".obj", .object },
        .{ ".lib", .library },    .{ ".a", .library },      .{ ".elf", .unknown },
        .{ ".bin", .unknown },
    }) |item| if (std.ascii.eqlIgnoreCase(ext, item[0])) return item[1];
    const idx = std.ascii.findIgnoreCase(name, ".so.") orelse return null;
    const version = name[idx + 4 ..];
    if (version.len == 0 or !std.ascii.isDigit(version[0])) return null;
    for (version) |b| if (!std.ascii.isDigit(b) and b != '.') return null;
    return .shared;
}

pub fn supportsPath(path: []const u8) bool {
    return pathKind(path) != null;
}

pub fn detect(path: []const u8, data: []const u8) bool {
    if (signature(data) != .raw) return true;
    // GNU linker scripts can have .so/.a names, and .obj can be a text mesh.
    if (!supportsPath(path) and !starts(data, "MZ")) return false;
    return std.mem.findScalar(u8, data, 0) != null or !std.unicode.utf8ValidateSlice(data);
}

pub fn update(self: *Info, a: Allocator, data: []const u8) Allocator.Error!void {
    self.sections.clearRetainingCapacity();
    self.programs.clearRetainingCapacity();
    self.directories.clearRetainingCapacity();
    self.* = .{ .format = signature(data), .sections = self.sections, .programs = self.programs, .directories = self.directories };
    const result = switch (self.format) {
        .raw => {
            self.malformed = starts(data, "MZ");
            return;
        },
        .pe32, .pe64, .coff => self.parseCoff(a, data),
        .elf32, .elf64 => self.parseElf(a, data),
        .archive => self.parseArchive(a, data),
    };
    result catch |err| switch (err) {
        error.InvalidHeader => self.malformed = true,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub fn deinit(self: *Info, a: Allocator) void {
    self.sections.deinit(a);
    self.programs.deinit(a);
    self.directories.deinit(a);
}

fn countLimit(self: *Info, count: u64) usize {
    if (count > max_sections) self.limited = true;
    return @intCast(@min(count, max_sections));
}

fn decimal(data: []const u8) Error!usize {
    const digits = std.mem.trim(u8, data, " ");
    for (digits) |b| if (!std.ascii.isDigit(b)) return bad;
    return std.fmt.parseInt(usize, digits, 10) catch bad;
}

/// COFF stores long names after the symbol table, indexed from its size word.
fn coffNames(data: []const u8, head: []const u8) []const u8 {
    const symbols = read(u32, head, 8, .little);
    if (symbols == 0) return "";
    const count: u64 = read(u32, head, 12, .little);
    const offset = symbols + count * 18;
    const header = part(data, offset, 4) orelse return "";
    return part(data, offset, read(u32, header, 0, .little)) orelse "";
}

fn parseCoff(self: *Info, a: Allocator, data: []const u8) Error!void {
    if (importSymbol(data)) |symbol| {
        self.kind = .object;
        self.machine = read(u16, data, 6, .little);
        var record = Section{ .header = 0, .offset = 20, .size = read(u32, data, 12, .little), .import_record = true };
        record.setName(symbol);
        try self.sections.append(a, record);
        return;
    }
    const image = self.format != .coff;
    const offset: u64 = if (image) @as(u64, read(u32, data, 60, .little)) + 4 else 0;
    const head = part(data, offset, 20) orelse return bad;
    self.machine = read(u16, head, 0, .little);
    self.symbol_table = read(u32, head, 8, .little);
    self.symbol_count = read(u32, head, 12, .little);
    var alignment: u32 = 0;
    const count = read(u16, head, 2, .little);
    const opt_len = read(u16, head, 16, .little);
    const flags = read(u16, head, 18, .little);
    self.kind = if (!image) .object else if (flags & 0x2000 != 0) .shared else .executable;
    if (image) {
        const opt = part(data, offset + 20, opt_len) orelse return bad;
        if (opt.len < 32) return bad;
        self.image_base = switch (read(u16, opt, 0, .little)) {
            0x10b => read(u32, opt, 28, .little),
            0x20b => read(u64, opt, 24, .little),
            else => return bad,
        };
        self.entry = read(u32, opt, 16, .little);
        if (opt.len >= 40) {
            alignment = read(u32, opt, 32, .little);
            self.file_alignment = read(u32, opt, 36, .little);
        }
        if (opt.len >= 64) self.header_size = @min(data.len, read(u32, opt, 60, .little));
    }
    const table = offset + 20 + opt_len;
    const names = coffNames(data, head);
    for (0..self.countLimit(count)) |i| {
        const at = table + i * 40;
        const h = part(data, at, 40) orelse return bad;
        const bits = read(u32, h, 36, .little);
        const start = read(u32, h, 20, .little);
        const size = read(u32, h, 16, .little);
        const empty = start == 0 and bits & 0x80 != 0;
        if (!empty and (part(data, start, size) == null or (size != 0 and start == 0))) {
            self.malformed = true;
            continue;
        }
        var section = Section{
            .header = @intCast(at),
            .offset = if (empty) 0 else start,
            .size = if (empty) 0 else size,
            .virtual_size = if (image) read(u32, h, 8, .little) else size,
            .address = if (image) read(u32, h, 12, .little) else null,
            .index = @intCast(i + 1),
            .flags = bits,
            .alignment = if (image) alignment else coffAlignment(bits),
            .readable = bits & 0x40000000 != 0,
            .executable = bits & 0x20000000 != 0,
            .writable = bits & 0x80000000 != 0,
        };
        var name: []const u8 = std.mem.sliceTo(h[0..8], 0);
        if (starts(name, "/")) {
            const index = decimal(name[1..]) catch names.len;
            if (index >= 4 and index < names.len) name = names[index..];
        }
        section.setName(name);
        section.fallbackName(i + 1);
        try self.sections.append(a, section);
    }
    if (image) try self.parseDirectories(a, data, @intCast(offset + 20), opt_len);
}

fn coffAlignment(bits: u32) u32 {
    const flag = (bits >> 20) & 15;
    return if (flag == 0 or flag == 15) 0 else @as(u32, 1) << @intCast(flag - 1);
}

fn parseDirectories(self: *Info, a: Allocator, data: []const u8, start: usize, len: usize) Error!void {
    const at: usize = if (self.format == .pe64) 112 else 96;
    if (len < at) return;
    const labels = [_][]const u8{
        "Export",               "Import",       "Resource",       "Exception", "Certificate", "Base relocation",
        "Debug",                "Architecture", "Global pointer", "TLS",       "Load config", "Bound import",
        "Import address table", "Delay import", "CLR runtime",    "Reserved",
    };
    const count = read(u32, data, start + at - 4, .little);
    const available = (len - at) / 8;
    if (count > available) self.malformed = true;
    for (0..@min(count, available, labels.len)) |i| {
        const header = start + at + 8 * i;
        const addr = read(u32, data, header, .little);
        const size = read(u32, data, header + 4, .little);
        if (addr == 0 and size == 0) continue;
        // IMAGE_DIRECTORY_ENTRY_SECURITY is a file offset, never an RVA.
        const span: ?Range = if (addr == 0) null else if (i == 4)
            (if (addr < data.len) .{ .offset = addr, .size = data.len - addr } else null)
        else
            self.mapAddress(addr);
        var entry = Section{
            .index = @intCast(i),
            .header = header,
            .address = if (i == 4) null else addr,
            .offset = if (span) |m| m.offset else 0,
            .size = if (span) |m| @min(m.size, size) else 0,
            .virtual_size = size,
        };
        if (entry.size < size) self.malformed = true;
        entry.setName(labels[i]);
        try self.directories.append(a, entry);
    }
}

fn parseElf(self: *Info, a: Allocator, data: []const u8) Error!void {
    const wide = self.format == .elf64;
    const head = part(data, 0, if (wide) 64 else 52) orelse return bad;
    if (head[4] != 1 and head[4] != 2) return bad;
    const e: Endian = switch (head[5]) {
        1 => .little,
        2 => .big,
        else => return bad,
    };
    self.endian = e;
    self.kind = switch (read(u16, head, 16, e)) {
        1 => .object,
        2 => .executable,
        3 => .shared,
        4 => .core,
        else => .unknown,
    };
    self.machine = read(u16, head, 18, e);
    if (self.kind == .executable or self.kind == .shared) self.entry = word(head, 24, wide, e);
    const ph = word(head, if (wide) 32 else 28, wide, e);
    const sh = word(head, if (wide) 40 else 32, wide, e);
    const end = head.len;
    const ph_len = read(u16, head, end - 10, e);
    var ph_count: u64 = read(u16, head, end - 8, e);
    const sh_len = read(u16, head, end - 6, e);
    var sh_count: u64 = read(u16, head, end - 4, e);
    var strings: u64 = read(u16, head, end - 2, e);

    // In large objects, section zero carries the extended counts and index.
    if (sh != 0) {
        if (sh_len < @as(u16, if (wide) 64 else 40)) return bad;
        const null_section = part(data, sh, sh_len) orelse return bad;
        if (sh_count == 0) sh_count = word(null_section, if (wide) 32 else 20, wide, e);
        if (strings == 0xffff) strings = read(u32, null_section, if (wide) 40 else 24, e);
        if (ph_count == 0xffff) ph_count = read(u32, null_section, if (wide) 44 else 28, e);
    } else if (sh_count != 0) return bad;

    // Stripped files may have only program headers. PT_INTERP distinguishes
    // a dynamically linked PIE from a regular ET_DYN shared library.
    if (ph_count != 0) {
        if (ph == 0 or ph > data.len or ph_len < @as(u16, if (wide) 56 else 32)) return bad;
        self.segments = sh_count == 0;
        for (0..self.countLimit(ph_count)) |i| {
            const at = ph + i * ph_len;
            const h = part(data, at, ph_len) orelse return bad;
            const ty = read(u32, h, 0, e);
            if (ty == 3 and self.kind == .shared) self.kind = .executable;
            const start = word(h, if (wide) 8 else 4, wide, e);
            const size = word(h, if (wide) 32 else 16, wide, e);
            if (size != 0 and part(data, start, size) == null) {
                self.malformed = true;
                continue;
            }
            const flags = read(u32, h, if (wide) 4 else 24, e);
            var segment = Section{
                .header = @intCast(at),
                .index = @intCast(i),
                .flags = flags,
                .tag = ty,
                .alignment = word(h, if (wide) 48 else 28, wide, e),
                .physical = word(h, if (wide) 24 else 12, wide, e),
                .readable = flags & 4 != 0,
                .offset = if (size == 0 and start > data.len) 0 else @intCast(start),
                .size = @intCast(size),
                .virtual_size = word(h, if (wide) 40 else 20, wide, e),
                .address = word(h, if (wide) 16 else 8, wide, e),
                .executable = flags & 1 != 0,
                .writable = flags & 2 != 0,
            };
            var buf: [26]u8 = undefined;
            segment.setName(programName(ty) orelse std.fmt.bufPrint(&buf, "PT_0x{X}", .{ty}) catch unreachable);
            try self.programs.append(a, segment);
            if (self.segments and ty == 1) try self.sections.append(a, segment);
        }
    }
    if (sh_count == 0) return;
    const at_offset: usize = if (wide) 24 else 16;
    const at_size: usize = if (wide) 32 else 20;
    var names: []const u8 = "";
    if (strings != 0) {
        // Names are optional. Keep valid section ranges when only the string
        // table was truncated, or its index is being edited.
        const table = if (strings < sh_count) part(data, sh + strings * sh_len, sh_len) else null;
        if (table) |h| {
            names = part(data, word(h, at_offset, wide, e), word(h, at_size, wide, e)) orelse "";
        }
        if (names.len == 0) self.malformed = true;
    }
    for (1..self.countLimit(sh_count)) |i| {
        const at = sh + i * sh_len;
        const h = part(data, at, sh_len) orelse return bad;
        const ty = read(u32, h, 4, e);
        if (ty == 0) continue;
        const start = word(h, at_offset, wide, e);
        const size = word(h, at_size, wide, e);
        const flags = word(h, 8, wide, e);
        const empty = ty == 8;
        if (!empty and part(data, start, size) == null) {
            self.malformed = true;
            continue;
        }
        var section = Section{
            .header = @intCast(at),
            .index = @intCast(i),
            .tag = ty,
            .flags = flags,
            .link = read(u32, h, if (wide) 40 else 24, e),
            .alignment = word(h, if (wide) 48 else 32, wide, e),
            .stride = word(h, if (wide) 56 else 36, wide, e),
            .readable = flags & 2 != 0,
            .offset = if (empty) 0 else @intCast(start),
            .size = if (empty) 0 else @intCast(size),
            .virtual_size = size,
            .address = if (flags & 2 != 0) word(h, if (wide) 16 else 12, wide, e) else null,
            .executable = flags & 4 != 0,
            .writable = flags & 1 != 0,
            .metadata = flags & 2 == 0,
        };
        const index = read(u32, h, 0, e);
        if (index < names.len) section.setName(names[index..]) else if (index != 0) {
            self.malformed = true;
        }
        section.fallbackName(i);
        try self.sections.append(a, section);
    }
}

fn parseArchive(self: *Info, a: Allocator, data: []const u8) Error!void {
    self.kind = .library;
    self.thin_archive = starts(data, "!<thin>\n");
    var offset: usize = std.coff.archive_signature.len;
    var names: []const u8 = "";
    while (offset < data.len) {
        if (self.sections.items.len == max_sections) {
            self.limited = true;
            return;
        }
        const h = part(data, offset, 60) orelse return bad;
        if (!std.mem.eql(u8, h[58..60], std.coff.archive_end_of_header)) return bad;
        var name = std.mem.trimEnd(u8, h[0..16], " ");
        const table = std.mem.eql(u8, name, "//");
        var meta = table or std.mem.eql(u8, name, "/") or std.mem.eql(u8, name, "/SYM64/");
        // Thin archives store members as paths. The declared file size is
        // informational only. Never follow a reference outside the archive.
        const external = self.thin_archive and !meta;
        const declared = try decimal(h[48..58]);
        const size = if (external) 0 else declared;
        var payload = part(data, offset + 60, size) orelse return bad;
        if (table) {
            names = payload;
        } else if (starts(name, "#1/")) {
            const len = try decimal(name[3..]);
            if (len > payload.len) return bad;
            name = payload[0..@min(96, len)];
            payload = payload[len..];
        } else if (!meta and starts(name, "/")) {
            const idx = try decimal(std.mem.sliceTo(name[1..], ':'));
            if (idx < names.len) {
                // GNU names end in "/\n". MSVC names are zero terminated.
                name = names[idx..][0..@min(97, names.len - idx)];
                name = std.mem.sliceTo(std.mem.sliceTo(name, '\n'), 0);
            } else self.malformed = true;
        }
        if (!meta) name = std.mem.trimEnd(u8, name, "/");
        meta = meta or starts(name, "__.SYMDEF");
        var member = Section{
            .header = offset,
            .offset = offset + 60 + size - payload.len,
            .size = payload.len,
            .member = if (meta) null else signature(payload),
            .metadata = meta,
            .external_size = if (external) declared else null,
        };
        if (member.member == .coff) {
            if (importSymbol(payload)) |symbol| member.setImport(symbol, name) else member.setName(name);
        } else member.setName(name);
        member.fallbackName(self.sections.items.len + 1);
        try self.sections.append(a, member);
        if (!meta) self.member_count += 1;
        offset += 60 + size;
        if (offset & 1 != 0) offset += 1;
    }
}

fn programName(tag: u32) ?[]const u8 {
    return switch (tag) {
        0 => "PT_NULL",
        1 => "PT_LOAD",
        2 => "PT_DYNAMIC",
        3 => "PT_INTERP",
        4 => "PT_NOTE",
        5 => "PT_SHLIB",
        6 => "PT_PHDR",
        7 => "PT_TLS",
        0x6474e550 => "PT_GNU_EH_FRAME",
        0x6474e551 => "PT_GNU_STACK",
        0x6474e552 => "PT_GNU_RELRO",
        0x6474e553 => "PT_GNU_PROPERTY",
        0x70000001 => "PT_ARM_EXIDX",
        else => null,
    };
}

pub fn elfType(tag: u32) ?[]const u8 {
    return switch (tag) {
        0 => "NULL",
        1 => "PROGBITS",
        2 => "SYMTAB",
        3 => "STRTAB",
        4 => "RELA",
        5 => "HASH",
        6 => "DYNAMIC",
        7 => "NOTE",
        8 => "NOBITS",
        9 => "REL",
        10 => "SHLIB",
        11 => "DYNSYM",
        14 => "INIT_ARRAY",
        15 => "FINI_ARRAY",
        16 => "PREINIT_ARRAY",
        17 => "GROUP",
        18 => "SYMTAB_SHNDX",
        19 => "RELR",
        0x6ffffff6 => "GNU_HASH",
        0x6ffffffd => "VERDEF",
        0x6ffffffe => "VERNEED",
        0x6fffffff => "VERSYM",
        else => null,
    };
}
