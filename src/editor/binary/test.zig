const std = @import("std");
const t = std.testing;
const Model = @import("model.zig");
const Info = Model.Info;
const Endian = std.builtin.Endian;

fn put(comptime T: type, data: []u8, at: usize, value: T, order: Endian) void {
    std.mem.writeInt(T, data[at..][0..@sizeOf(T)], value, order);
}

/// Synthetic, non-runnable examples with one data section.
pub fn image(wide: bool) [528]u8 {
    var raw: [528]u8 = @splat(0);
    @memcpy(raw[0..2], "MZ");
    put(u32, &raw, 60, 64, .little);
    @memcpy(raw[64..68], "PE\x00\x00");
    put(u16, &raw, 68, if (wide) 0x8664 else 0x014c, .little);
    put(u16, &raw, 70, 1, .little);
    const optional: u16 = if (wide) 240 else 224;
    put(u16, &raw, 84, optional, .little);
    put(u16, &raw, 86, if (wide) 0x2002 else 2, .little);
    put(u16, &raw, 88, if (wide) 0x20b else 0x10b, .little);
    put(u32, &raw, 104, 0x1002, .little);
    if (wide) put(u64, &raw, 112, 0x140000000, .little) else put(u32, &raw, 116, 0x400000, .little);
    const sec = 88 + optional;
    @memcpy(raw[sec..][0..5], ".data");
    put(u32, &raw, sec + 8, 16, .little);
    put(u32, &raw, sec + 12, 0x1000, .little);
    put(u32, &raw, sec + 16, 16, .little);
    put(u32, &raw, sec + 20, 512, .little);
    put(u32, &raw, sec + 36, 0xc0000040, .little);
    @memcpy(raw[512..528], "sample file data");
    return raw;
}

fn elf(wide: bool, e: Endian) [384]u8 {
    var raw: [384]u8 = @splat(0);
    @memcpy(raw[0..4], "\x7fELF");
    raw[4] = if (wide) 2 else 1;
    raw[5] = if (e == .little) 1 else 2;
    raw[6] = 1;
    put(u16, &raw, 16, 3, e);
    put(u16, &raw, 18, if (wide) 183 else 40, e);
    const end: usize = if (wide) 64 else 52;
    const len: u16 = if (wide) 64 else 40;
    if (wide) put(u64, &raw, 40, 64, e) else put(u32, &raw, 32, 64, e);
    put(u16, &raw, end - 6, len, e);
    put(u16, &raw, end - 4, 4, e);
    put(u16, &raw, end - 2, 3, e);
    for (1..4) |i| {
        const base = 64 + len * i;
        put(u32, &raw, base, switch (i) {
            1 => 1,
            2 => 7,
            else => 12,
        }, e);
        put(u32, &raw, base + 4, switch (i) {
            1 => 1,
            2 => 8,
            else => 3,
        }, e);
        const off: u32 = if (i == 3) 338 else 320;
        const size: u32 = switch (i) {
            1 => 16,
            2 => 0xffffffff,
            else => 32,
        };
        if (wide) {
            put(u64, &raw, base + 24, off, e);
            put(u64, &raw, base + 32, size, e);
        } else {
            put(u32, &raw, base + 16, off, e);
            put(u32, &raw, base + 20, size, e);
        }
    }
    const names = "\x00.data\x00.bss\x00.shstrtab\x00";
    @memcpy(raw[338..][0..names.len], names);
    return raw;
}

test "binary content detection prefers magic, preserves scripts and recognizes library paths" {
    try t.expect(Model.supportsPath("A\\B\\SYSTEM.DLL"));
    try t.expect(Model.supportsPath("libutils.so.3.1"));
    try t.expect(!Model.supportsPath("libutils.so.cpp"));
    try t.expect(!Model.detect("file.so", "GROUP ( libc.so.6 )"));
    try t.expect(!Model.detect("demo.obj", "v 0 1 0\n"));
    try t.expect(!Model.detect("program.exe", "#!/bin/sh\n"));
    try t.expect(!Model.detect("notes.md", "MZ letters\n"));
    try t.expect(Model.detect("test.bin", "AB\x00CD"));
    try t.expect(Model.detect("test.c", &image(false)));
    try t.expect(Model.detect("tool", &elf(true, .big)));
}

test "binary PE32 and PE32+ distinguish addresses, offsets, executable and DLL" {
    for ([_]bool{ false, true }) |wide| {
        var model = try Model.init(t.allocator, &image(wide));
        defer model.deinit();
        const info = &model.info;
        try t.expect(!info.malformed);
        try t.expectEqual(if (wide) Info.Format.pe64 else .pe32, info.format);
        try t.expectEqual(if (wide) Info.Kind.shared else .executable, info.kind);
        try t.expectEqual(@as(u64, if (wide) 0x140000000 else 0x400000), info.image_base.?);
        try t.expectEqual(514, info.entryOffset().?);
        try t.expectEqualStrings(".data", info.sections.items[0].name());
        try t.expect(info.sections.items[0].writable);
        try model.setByte(0, 0);
        try t.expectEqual(.raw, info.format);
        try t.expectEqual(0, info.sections.items.len);
        model.undo(false);
        try t.expectEqual(1, info.sections.items.len);
        try t.expect(!model.dirty());
        try model.setByte(info.sections.items[0].header + 1, 'D');
        try t.expectEqualStrings(".Data", info.sections.items[0].name());
    }
}

test "binary ELF formats, byte orders, shared libraries and memory-only sections" {
    for ([_]bool{ false, true }) |wide| {
        for ([_]Endian{ .big, .little }) |order| {
            var model = try Model.init(t.allocator, &elf(wide, order));
            defer model.deinit();
            const info = &model.info;
            try t.expect(!info.malformed);
            try t.expectEqual(if (wide) Info.Format.elf64 else .elf32, info.format);
            try t.expectEqual(order, info.endian);
            try t.expectEqual(.shared, info.kind);
            try t.expectEqualStrings(if (wide) "ARM64" else "ARM", info.architecture());
            try t.expectEqual(3, info.sections.items.len);
            try t.expectEqualStrings(".data", info.sections.items[0].name());
            const bss = &info.sections.items[1];
            try t.expectEqualStrings(".bss", bss.name());
            try t.expectEqual(0, bss.size);
            try t.expectEqual(0xffffffff, bss.virtual_size);
            model.selectSection(1);
            try t.expectEqual(bss.header, model.cursor);
            try t.expectEqual(1, model.selected_section.?);
        }
    }
}

test "binary ELF stripped program headers and extended section indices" {
    var raw = elf(true, .little);
    put(u16, &raw, 60, 0, .little);
    put(u16, &raw, 62, 0xffff, .little);
    put(u64, &raw, 96, 4, .little);
    put(u32, &raw, 104, 3, .little);
    var info: Info = .{};
    defer info.deinit(t.allocator);
    try info.update(t.allocator, &raw);
    try t.expectEqual(3, info.sections.items.len);
    @memset(raw[24..], 0);
    put(u64, &raw, 24, 0x4002, .little);
    put(u64, &raw, 32, 64, .little);
    put(u16, &raw, 54, 56, .little);
    put(u16, &raw, 56, 2, .little);
    put(u32, &raw, 64, 1, .little);
    put(u64, &raw, 72, 256, .little);
    put(u64, &raw, 80, 0x4000, .little);
    put(u64, &raw, 96, 8, .little);
    put(u32, &raw, 120, 3, .little);
    try info.update(t.allocator, &raw);
    try t.expect(info.segments);
    try t.expectEqual(.executable, info.kind);
    try t.expectEqual(258, info.entryOffset().?);
}

test "binary COFF and archive object names with padding, long names and metadata" {
    var obj: [96]u8 = @splat(0);
    put(u16, &obj, 0, 0x8664, .little);
    put(u16, &obj, 2, 1, .little);
    put(u32, &obj, 8, 64, .little);
    @memcpy(obj[20..22], "/4");
    put(u32, &obj, 36, 4, .little);
    put(u32, &obj, 40, 60, .little);
    put(u32, &obj, 64, 32, .little);
    @memcpy(obj[68..80], ".longsection");
    var info: Info = .{};
    defer info.deinit(t.allocator);
    try info.update(t.allocator, &obj);
    try t.expectEqual(.coff, info.format);
    try t.expectEqualStrings(".longsection", info.sections.items[0].name());
    var ar: std.ArrayList(u8) = .empty;
    defer ar.deinit(t.allocator);
    try ar.appendSlice(t.allocator, "!<arch>\n");
    const Member = struct { []const u8, []const u8 };
    for ([_]Member{ .{ "/", "abc" }, .{ "//", "a long file name.obj/\nsecond.obj\x00" }, .{ "/0", &obj }, .{ "/22", &obj }, .{ "#1/5", "a.b.o123" } }) |m| {
        var header: [60]u8 = undefined;
        _ = try std.fmt.bufPrint(&header, "{s:<16}{s:<32}{d:<10}" ++ std.coff.archive_end_of_header, .{ m[0], "", m[1].len });
        try ar.appendSlice(t.allocator, &header);
        try ar.appendSlice(t.allocator, m[1]);
        if (ar.items.len & 1 != 0) try ar.append(t.allocator, '\n');
    }
    try info.update(t.allocator, ar.items);
    try t.expectEqual(.archive, info.format);
    try t.expectEqual(5, info.sections.items.len);
    try t.expectEqual(3, info.member_count);
    try t.expect(info.sections.items[0].metadata);
    try t.expectEqualStrings("a long file name.obj", info.sections.items[2].name());
    try t.expectEqualStrings("second.obj", info.sections.items[3].name());
    try t.expectEqual(.coff, info.sections.items[2].member.?);
    try t.expectEqualStrings("a.b.o", info.sections.items[4].name());
    try t.expectEqualStrings("123", ar.items[info.sections.items[4].offset..][0..3]);
}

test "binary truncated headers, extreme counts and offsets remain bounded" {
    var info: Info = .{};
    defer info.deinit(t.allocator);
    for ([_][]const u8{ &elf(true, .little), &elf(false, .big), &image(true), &image(false), "!<arch>\ninvalid" }) |sample| {
        for (0..sample.len) |len| {
            try info.update(t.allocator, sample[0..len]);
            for (info.sections.items) |*section| {
                try t.expect(section.target() < len);
                try t.expect(section.size <= len - section.offset);
            }
        }
    }
    var malicious = elf(true, .little);
    @memset(malicious[40..48], 0xff);
    try info.update(t.allocator, &malicious);
    try t.expect(info.malformed);
    var huge = image(true);
    put(u16, &huge, 70, 0xffff, .little);
    try info.update(t.allocator, &huge);
    try t.expect(info.malformed and info.limited);
}

test "binary unknown machines, invalid names and absent string tables retain safe ranges" {
    var info: Info = .{};
    defer info.deinit(t.allocator);
    var image_data = image(true);
    put(u16, &image_data, 68, 0xfffe, .little);
    image_data[329] = 0xfe;
    image_data[330] = 9;
    try info.update(t.allocator, &image_data);
    try t.expectEqualStrings("", info.architecture());
    try t.expectEqualStrings(".??ta", info.sections.items[0].name());
    try t.expectEqual(512, info.sections.items[0].target());
    var elf_data = elf(true, .big);
    put(u16, &elf_data, 18, 0xfffe, .big);
    put(u16, &elf_data, 62, 0xfffe, .big);
    try info.update(t.allocator, &elf_data);
    try t.expect(info.malformed);
    try t.expectEqualStrings("", info.architecture());
    try t.expectEqualStrings("#1", info.sections.items[0].name());
    try t.expectEqual(320, info.sections.items[0].target());
    put(u16, &elf_data, 62, 3, .big);
    put(u32, &elf_data, 128, 0xffffffff, .big);
    try info.update(t.allocator, &elf_data);
    try t.expect(info.malformed);
    try t.expectEqualStrings("#1", info.sections.items[0].name());
    try t.expectEqualStrings(".bss", info.sections.items[1].name());
    try info.update(t.allocator, "MZ\x00\x00");
    try t.expect(info.malformed and info.sections.items.len == 0);
}

test "binary COFF short import records distinguish archive members sharing a DLL name" {
    const data = "SampleName\x00unit.dll\x00";
    var raw: [68 + 20 + data.len]u8 = @splat(0);
    @memcpy(raw[0..8], std.coff.archive_signature);
    _ = try std.fmt.bufPrint(raw[8..68], "{s:<16}{s:<32}{d:<10}" ++ std.coff.archive_end_of_header, .{ "unit.dll/", "", 20 + data.len });
    const record = raw[68..];
    put(u16, record, 2, 0xffff, .little);
    put(u16, record, 6, 0x8664, .little);
    put(u32, record, 12, data.len, .little);
    @memcpy(record[20..], data);
    var info: Info = .{};
    defer info.deinit(t.allocator);
    try info.update(t.allocator, &raw);
    try t.expectEqualStrings("SampleName · unit.dll", info.sections.items[0].name());
    try t.expect(info.sections.items[0].import_record);
    try info.update(t.allocator, record);
    try t.expectEqual(.coff, info.format);
    try t.expectEqualStrings("SampleName", info.sections.items[0].name());
    try t.expectEqual(20, info.sections.items[0].offset);
}

test "binary thin libraries expose member headers without opening external files" {
    const ar = "!<thin>\n" ++
        "//                                              36        " ++ std.coff.archive_end_of_header ++
        "main.zig/\neditor/binary/model.zig/\n\n" ++
        "/0              0           0     0     644     100       " ++ std.coff.archive_end_of_header ++
        "/10             0           0     0     644     11896     " ++ std.coff.archive_end_of_header;
    try t.expect(Model.detect("archive", ar));
    var m = try Model.init(t.allocator, ar);
    defer m.deinit();
    try t.expect(m.info.thin_archive and !m.info.malformed);
    try t.expectEqual(2, m.info.member_count);
    const last = &m.info.sections.items[2];
    try t.expectEqualStrings("editor/binary/model.zig", last.name());
    try t.expectEqual(11896, last.external_size.?);
    try t.expectEqual(0, last.size);
    m.selectSection(2);
    try t.expectEqual(ar.len - 60, m.cursor);
}

test "binary two digits commit one change, cancellation and a divergent undo branch" {
    var model = try Model.init(t.allocator, "abc");
    defer model.deinit();
    try model.enterHex(10);
    try t.expect(!model.dirty());
    model.jump(1);
    try model.enterHex(0);
    try model.enterHex(15);
    try t.expectEqualStrings("a\x0fc", model.bytes);
    try t.expectEqual(2, model.cursor);
    model.undo(false);
    try t.expect(!model.dirty() and model.cursor == 1);
    model.undo(true);
    try t.expectEqualStrings("a\x0fc", model.bytes);
    model.undo(false);
    try model.setByte(2, 'X');
    model.undo(true);
    try t.expectEqualStrings("abX", model.bytes);
    try model.setByte(2, 'c');
    try t.expect(!model.dirty() and model.revision == model.saved_revision);
    try t.expectError(error.InvalidOffset, model.setByte(3, 0));
}

test "binary distribution counts edits on both sides of a partial scan and tracks undo" {
    var m = try Model.init(t.allocator, "abca\xffb");
    defer m.deinit();
    try t.expect(m.distributionPending() and m.distribution == null);
    const stats = try m.scanDistribution(2);
    try t.expectEqual(2, stats.scanned);
    try t.expectEqual(1, stats.counts['a']);
    try m.setByte(1, 'a');
    try m.setByte(4, 'a');
    try t.expectEqual(2, stats.counts['a']);
    try t.expectEqual(0, stats.counts['b']);
    _ = try m.scanDistribution(64);
    try t.expect(!m.distributionPending());
    try t.expectEqual(4, stats.counts['a']);
    try t.expectEqual(1, stats.counts['b']);
    m.undo(false);
    m.undo(false);
    try t.expectEqual(2, stats.counts['a']);
    try t.expectEqual(2, stats.counts['b']);
    try t.expectEqual(1, stats.counts[255]);
    m.jump(0);
    m.nextSample('a');
    try t.expectEqual(3, m.cursor);
    m.nextSample('a');
    try t.expectEqual(0, m.cursor);
    m.nextSample('z');
    try t.expectEqual(0, m.cursor);
    try t.expect(stats == try m.scanDistribution(1));
}

test "binary save preserves bytes and rejects missing, resized or same-sized external changes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const name = "数据.dll";
    const raw = image(true);
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = &raw });
    const path = try tmp.dir.realPathFileAlloc(t.io, name, t.allocator);
    defer t.allocator.free(path);
    var model = try Model.init(t.allocator, &raw);
    defer model.deinit();
    try model.setByte(525, 0x0d);
    try model.save(t.io, path, true);
    try t.expect(!model.dirty());
    const stored = try tmp.dir.readFileAlloc(t.io, name, t.allocator, .limited(raw.len + 1));
    defer t.allocator.free(stored);
    try t.expectEqualSlices(u8, model.bytes, stored);
    model.undo(false);
    try t.expect(model.dirty());
    model.undo(true);
    try t.expect(!model.dirty());
    try model.setByte(515, 0xff);
    for ([_][]const u8{ &raw, "changed" }) |replacement| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = replacement });
        try t.expectError(error.FileChanged, model.save(t.io, path, true));
        const content = try tmp.dir.readFileAlloc(t.io, name, t.allocator, .limited(raw.len + 1));
        defer t.allocator.free(content);
        try t.expectEqualSlices(u8, replacement, content);
        try t.expect(model.dirty());
    }
    try tmp.dir.deleteFile(t.io, name);
    try t.expectError(error.FileChanged, model.save(t.io, path, true));
    try model.save(t.io, path, false);
    try t.expect(!model.dirty());
}

extern "kernel32" fn SetFileAttributesW(path: [*:0]const u16, attr: u32) callconv(.winapi) i32;
extern "kernel32" fn GetFileAttributesW(path: [*:0]const u16) callconv(.winapi) u32;

test "binary save does not override read-only attributes and retains hidden files" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const name = "attributes.o";
    try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "abcd" });
    const path = try tmp.dir.realPathFileAlloc(t.io, name, t.allocator);
    defer t.allocator.free(path);
    const wide = try std.unicode.wtf8ToWtf16LeAllocZ(t.allocator, path);
    defer t.allocator.free(wide);
    var model = try Model.init(t.allocator, "abcd");
    defer model.deinit();
    try model.setByte(2, 'X');
    try t.expect(SetFileAttributesW(wide, 1) != 0);
    defer _ = SetFileAttributesW(wide, 0x80);
    try t.expectError(error.AccessDenied, model.save(t.io, path, true));
    try t.expect(model.dirty());
    try t.expect(SetFileAttributesW(wide, 2) != 0);
    try model.save(t.io, path, true);
    try t.expect(!model.dirty());
    const attr = GetFileAttributesW(wide);
    try t.expect(attr != 0xffffffff and attr & 2 != 0);
}

fn checkAllocations(a: std.mem.Allocator) !void {
    var model = try Model.init(a, &image(true));
    defer model.deinit();
    try model.setByte(520, 0xff);
    _ = try model.scanDistribution(128);
    model.undo(false);
    try t.expect(!model.dirty());
}

test "binary allocations unwind across snapshot, section, history and chart creation" {
    try t.checkAllAllocationFailures(t.allocator, checkAllocations, .{});
}

fn peWithTables(wide: bool) [1152]u8 {
    var raw: [1152]u8 = @splat(0);
    @memcpy(raw[0..528], &image(wide));
    @memset(raw[512..528], 0);
    const dirs: usize = if (wide) 200 else 184;
    const section = dirs + 16 * 8;
    put(u32, &raw, dirs - 4, 16, .little);
    put(u32, &raw, section + 8, 656, .little);
    put(u32, &raw, section + 16, 640, .little);
    put(u32, &raw, section + 36, 0x60000020, .little);
    put(u32, &raw, 120, 4096, .little);
    put(u32, &raw, 124, 512, .little);
    // Import descriptor, a named lookup and an ordinal.
    put(u32, &raw, dirs + 8, 0x1000, .little);
    put(u32, &raw, dirs + 12, 40, .little);
    put(u32, &raw, 512, 0x1040, .little);
    put(u32, &raw, 524, 0x1030, .little);
    put(u32, &raw, 528, 0x1080, .little);
    @memcpy(raw[560..568], "test.dll");
    put(u32, &raw, 576, 0x1060, .little);
    if (wide) put(u64, &raw, 584, 0x800000000000000f, .little) else put(u32, &raw, 580, 0x8000000f, .little);
    @memcpy(raw[610..616], "sample");
    // The certificate directory is the one file-relative exception.
    put(u32, &raw, dirs + 32, 1136, .little);
    put(u32, &raw, dirs + 36, 16, .little);
    put(u32, &raw, dirs + 13 * 8, 0x10a0, .little);
    put(u32, &raw, dirs + 13 * 8 + 4, 64, .little);
    put(u32, &raw, 672, 1, .little);
    put(u32, &raw, 676, 0x1030, .little);
    put(u32, &raw, 684, 0x1080, .little);
    put(u32, &raw, 688, 0x1040, .little);
    // One named export and an ordinal-only forwarder.
    put(u32, &raw, dirs, 0x1100, .little);
    put(u32, &raw, dirs + 4, 96, .little);
    put(u32, &raw, 784, 10, .little);
    put(u32, &raw, 788, 2, .little);
    put(u32, &raw, 792, 1, .little);
    put(u32, &raw, 796, 0x1128, .little);
    put(u32, &raw, 800, 0x1130, .little);
    put(u32, &raw, 804, 0x1134, .little);
    put(u32, &raw, 808, 0x1200, .little);
    put(u32, &raw, 812, 0x1148, .little);
    put(u32, &raw, 816, 0x1138, .little);
    @memcpy(raw[824..829], "entry");
    @memcpy(raw[840..851], "other.entry");
    return raw;
}

test "PE link view maps named, ordinal, forward and delay records and follows live edits" {
    for ([_]bool{ false, true }) |wide| {
        var m = try Model.init(t.allocator, &peWithTables(wide));
        defer m.deinit();
        const index = try m.linkage();
        try t.expect(!m.info.malformed and !index.malformed);
        try t.expectEqual(4, m.info.directories.items.len);
        try t.expectEqual(1136, m.info.directories.items[2].target());
        try t.expectEqual(4096, m.info.sections.items[0].alignment);
        try t.expect(m.info.mapAddress(0x1280) == null);
        try t.expectEqual(2, index.libraries.items.len);
        try t.expectEqualStrings("test.dll", index.libraries.items[0].name);
        try t.expectEqual(2, index.libraries.items[0].count);
        try t.expectEqual(.delay, index.libraries.items[1].kind);
        const syms = index.symbols.items;
        try t.expectEqual(6, syms.len);
        try t.expectEqualStrings("entry", syms[0].name);
        try t.expectEqual(1024, syms[0].destination(&m.info));
        try t.expectEqualStrings("other.entry", syms[1].extra);
        try t.expectEqualStrings("sample", syms[2].name);
        try t.expectEqual(15, syms[3].ordinal);
        try t.expectEqual(.pe_delay, syms[4].table);
        try t.expectEqual(576, syms[4].destination(&m.info));
        try m.setByte(610, 'S');
        try t.expect(!m.links.valid);
        try t.expectEqualStrings("Sample", (try m.linkage()).symbols.items[2].name);
        m.undo(false);
        try t.expectEqualStrings("sample", (try m.linkage()).symbols.items[2].name);
    }
}

fn putWord(raw: []u8, offset: usize, value: u32, wide: bool, e: Endian) void {
    if (wide) put(u64, raw, offset, value, e) else put(u32, raw, offset, value, e);
}

fn programImage(wide: bool, e: Endian, gnu: bool) [1024]u8 {
    var raw: [1024]u8 = @splat(0);
    const h: usize = if (wide) 64 else 52;
    const ph: u16 = if (wide) 56 else 32;
    const w: usize = if (wide) 8 else 4;
    const stride: u32 = if (wide) 24 else 16;
    @memcpy(raw[0..h], elf(wide, e)[0..h]);
    @memset(raw[24..h], 0);
    putWord(&raw, 24, 0x4380, wide, e);
    putWord(&raw, 24 + w, 64, wide, e);
    put(u16, &raw, h - 10, ph, e);
    put(u16, &raw, h - 8, 3, e);
    for ([_]u32{ 1, 2, 3 }, [_]u32{ 0, 256, 236 }, [_]u32{ 1024, 210, 11 }, 0..) |tag, offset, size, i| {
        const start = 64 + i * ph;
        put(u32, &raw, start, tag, e);
        put(u32, &raw, start + if (wide) @as(usize, 4) else 24, if (tag == 1) 5 else 4, e);
        putWord(&raw, start + w, offset, wide, e);
        putWord(&raw, start + 2 * w, 0x4000 + offset, wide, e);
        putWord(&raw, start + 4 * w, size, wide, e);
        putWord(&raw, start + 5 * w, size, wide, e);
        putWord(&raw, start + ph - w, 8, wide, e);
    }
    @memcpy(raw[236..246], "/lib/ld.so");
    const tags = [_][2]u32{
        .{ 1, 1 },                               .{ 5, 0x4200 },          .{ 10, 68 },             .{ 6, 0x4260 },     .{ 11, stride }, .{ 29, 29 },
        .{ if (gnu) 0x6ffffef5 else 4, 0x42c0 }, .{ 0x6ffffff0, 0x4300 }, .{ 0x6ffffffe, 0x4310 }, .{ 0x6fffffff, 1 },
    };
    for (tags, 0..) |pair, i| {
        putWord(&raw, 256 + 2 * i * w, pair[0], wide, e);
        putWord(&raw, 256 + (2 * i + 1) * w, pair[1], wide, e);
    }
    const names = "\x00libunit.so\x00puts\x00go\x00UNIT_2.0\x00$ORIGIN\x00";
    @memcpy(raw[512..][0..names.len], names);
    for (1..3) |i| {
        const symbol = 608 + stride * i;
        put(u32, &raw, symbol, if (i == 1) 12 else 17, e);
        const off: usize = if (wide) 4 else 12;
        raw[symbol + off] = 0x12;
        if (i == 2) {
            put(u16, &raw, symbol + off + 2, 1, e);
            putWord(&raw, symbol + w, 0x4380, wide, e);
            putWord(&raw, symbol + w * 2, 17, wide, e);
        }
    }
    if (gnu) {
        put(u32, &raw, 704, 1, e);
        put(u32, &raw, 708, 2, e);
        put(u32, &raw, 712, 1, e);
        put(u32, &raw, 720 + w, 2, e);
        put(u32, &raw, 724 + w, 1, e);
    } else put(u32, &raw, 708, 3, e);
    put(u16, &raw, 770, 2, e);
    put(u16, &raw, 786, 1, e);
    put(u32, &raw, 788, 1, e);
    put(u32, &raw, 792, 16, e);
    put(u16, &raw, 806, 2, e);
    put(u32, &raw, 808, 20, e);
    return raw;
}

test "ELF program headers find linked symbols and version owners without a section table" {
    for ([_]bool{ true, false }) |wide| for ([_]Endian{ .big, .little }) |order| for ([_]bool{ true, false }) |gnu| {
        var m = try Model.init(t.allocator, &programImage(wide, order, gnu));
        defer m.deinit();
        const idx = try m.linkage();
        try t.expect(!m.info.malformed and !idx.malformed and !idx.limited);
        try t.expectEqual(3, m.info.programs.items.len);
        try t.expectEqualStrings("PT_DYNAMIC", m.info.programs.items[1].name());
        try t.expectEqual(8, m.info.programs.items[0].alignment);
        try t.expectEqual(3, idx.libraries.items.len);
        try t.expectEqualStrings("/lib/ld.so", idx.libraries.items[0].name);
        try t.expectEqualStrings("libunit.so", idx.libraries.items[1].name);
        try t.expectEqual(1, idx.libraries.items[1].count);
        try t.expectEqualStrings("$ORIGIN", idx.libraries.items[2].name);
        try t.expectEqual(2, idx.symbols.items.len);
        const first = &idx.symbols.items[0];
        const last = &idx.symbols.items[1];
        try t.expectEqualStrings("puts", first.name);
        try t.expectEqualStrings("libunit.so", idx.owner(first));
        try t.expectEqualStrings("UNIT_2.0", first.extra);
        try t.expectEqual(.imported, first.role);
        try t.expectEqual(null, first.location(&m.info));
        try t.expectEqual(.exported, last.role);
        try t.expectEqualStrings("go", last.name);
        try t.expectEqualStrings("GLOBAL", last.bindLabel());
        try t.expectEqualStrings("FUNC", last.typeLabel());
        try t.expectEqual(17, last.size);
        try t.expectEqual(896, last.destination(&m.info));
        try t.expectEqual(0x4000, m.info.codeAt(896).?.address);
    };
}

test "partial or modified linkage tables expose only valid file destinations" {
    var info: Info = .{};
    var idx: Model.Links = .{};
    defer info.deinit(t.allocator);
    defer idx.deinit(t.allocator);
    for ([_][]const u8{ &programImage(true, .little, true), &programImage(false, .big, false), &peWithTables(true), &peWithTables(false) }) |source| {
        const raw = try t.allocator.dupe(u8, source);
        defer t.allocator.free(raw);
        for (0..raw.len * 2) |i| {
            const at = i % raw.len;
            const part = if (i < raw.len) raw[0..i] else raw;
            if (i >= raw.len) raw[at] = 0xff;
            try info.update(t.allocator, part);
            idx.valid = false;
            try idx.refresh(t.allocator, &info, part);
            for (idx.libraries.items) |lib| try t.expect(lib.target < part.len and lib.record < part.len);
            for (idx.symbols.items) |*sym| try t.expect(sym.record < part.len and sym.destination(&info) < part.len);
            raw[at] = source[at];
        }
    }
}

test "local ELF placeholders and hidden definitions do not become imports or exports" {
    var raw = programImage(true, .little, true);
    raw[608 + 24 + 4] = 0; // unnamed binding, SHN_UNDEF
    raw[608 + 48 + 5] = 2; // STV_HIDDEN, STB_GLOBAL
    var bin = try Model.init(t.allocator, &raw);
    defer bin.deinit();
    const idx = try bin.linkage();
    const syms = idx.symbols.items;
    try t.expectEqual(.local, syms[0].role);
    try t.expectEqual(Model.Links.none, syms[0].library);
    try t.expectEqual(null, syms[0].codeOffset(&bin.info));
    try t.expectEqual(.global, syms[1].role);
    try t.expectEqual(896, syms[1].codeOffset(&bin.info).?);
    try bin.setByte(608 + 48 + 4, 0x11); // data object in a mixed RX mapping
    const obj = (try bin.linkage()).symbols.items[1];
    try t.expectEqual(896, obj.destination(&bin.info));
    try t.expectEqual(null, obj.codeOffset(&bin.info));
}
