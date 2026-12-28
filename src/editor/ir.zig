//! LLVM IR, MLIR and the YAML/assembly mix used by LLVM MIR. Keep sigils as
//! part of the token for colouring, and strip them for outline navigation.
const std = @import("std");
const syntax = @import("syntax.zig");
const Lexer = syntax.Lexer;
const Kind = syntax.Kind;
const Token = syntax.Token;
const Symbol = @import("structured.zig").Symbol;
const opcodes = syntax.words("ret br switch indirectbr invoke callbr resume catchswitch catchret cleanupret unreachable fneg add fadd sub fsub mul fmul udiv sdiv fdiv urem srem frem shl lshr ashr and or xor extractelement insertelement shufflevector extractvalue insertvalue alloca load store fence cmpxchg atomicrmw getelementptr trunc zext sext fptrunc fpext fptoui fptosi uitofp sitofp ptrtoint inttoptr bitcast addrspacecast icmp fcmp phi select freeze call va_arg landingpad catchpad cleanuppad return yield");
const keywords = syntax.words("define declare module source_filename target datalayout triple private protected public internal external available_externally linkonce linkonce_odr weak_odr weak hidden dso_local unnamed_addr local_unnamed_addr alias global constant comdat common type attributes align noinline alwaysinline nounwind noundef readonly readnone noalias inbounds nsw nuw exact fast tail musttail volatile atomic addrspace to from byval distinct label loc affine_map dense opaque unit killed implicit implicit-def dead undef early-clobber renamable liveins successors");
const types = syntax.words("void half float double fp128 x86_fp80 bfloat ptr token metadata x86_mmx index vector tensor memref complex tuple none");
const constants = syntax.words("true false null poison zeroinitializer undef blockaddress");
const space = " \t";

fn starts(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

fn name(c: u8) bool {
    return Lexer.ident(c) or c == '.' or c == '-' or c == '$';
}

fn quote(l: *Lexer, end: u8) void {
    const s = l.line;
    while (l.pos < s.len) {
        const c = s[l.pos];
        l.pos += 1;
        if (c == end) return;
        if (c == '\\' and l.pos < s.len) l.pos += 1;
    }
}

pub fn read(l: *Lexer) Kind {
    const s = l.line;
    const start = l.pos;
    const c = s[start];
    const tail = s[start..];
    const mlir = l.lang == .mlir;
    const mir = l.lang == .mir;
    if ((mlir and starts(tail, "//")) or (!mlir and c == ';') or (mir and c == '#')) {
        l.pos = s.len;
        return .comment;
    }
    l.pos += 1;
    if (c == '"' or (mir and c == '\'')) {
        quote(l, c);
        return if (mlir and l.pos < s.len and s[l.pos] == '(') .function else .literal;
    }
    if (std.mem.findScalar(u8, "%@$!#^", c) != null) {
        if (l.pos < s.len and s[l.pos] == '"') {
            l.pos += 1;
            quote(l, '"');
        } else {
            while (l.pos < s.len and name(s[l.pos])) l.pos += 1;
        }
        return switch (c) {
            '@' => .field,
            '%' => .builtin,
            '$' => if (mir) .builtin else .field,
            '^' => .type_name,
            else => .special,
        };
    }
    if (!name(c) and c != '+') return .punctuation;
    while (l.pos < s.len and name(s[l.pos])) l.pos += 1;
    const value = s[start..l.pos];
    if (mir and starts(value, "bb.")) return .type_name;
    if (l.pos < s.len and s[l.pos] == ':' and !mlir) {
        return if (mir) .field else .type_name;
    }
    if (std.ascii.isDigit(c) or ((c == '-' or c == '+') and value.len > 1 and std.ascii.isDigit(value[1]))) return .number;
    if (constants.has(value)) return .special;
    if (types.has(value)) return .type_name;
    if (value.len > 1 and (c == 'i' or c == 'f') and std.mem.findNone(u8, value[1..], "0123456789") == null) return .type_name;
    if (keywords.has(value)) return .keyword;
    if (opcodes.has(value) or (mlir and std.mem.findScalar(u8, value, '.') != null) or (mir and std.ascii.isUpper(c))) return .function;
    return .normal;
}

pub fn symbol(l: *Lexer, head: Token) ?Symbol {
    const s = l.line;
    const value = s[head.start..head.end];
    if (l.lang == .mir and head.kind == .field and std.mem.eql(u8, value, "name")) {
        const colon = l.next() orelse return null;
        if (s[colon.start] != ':') return null;
        var target = l.next() orelse return null;
        if (target.kind == .literal and target.end > target.start + 2) {
            target.start += 1;
            target.end -= 1;
        }
        if (target.kind == .comment) return null;
        return .{ .token = target, .kind = .function };
    }
    const tail = std.mem.trimStart(u8, s[head.end..], space);
    if (head.kind == .type_name and (starts(tail, ":") or ((value[0] == '^' or starts(value, "bb.")) and starts(tail, "(")))) {
        return .{ .token = head, .kind = .selector };
    }
    if ((value[0] == '@' or value[0] == '%' or value[0] == '!') and value.len > 1 and starts(tail, "=")) {
        // Numeric LLVM debug records can outnumber real symbols by orders of magnitude.
        if (value[0] == '!' and std.ascii.isDigit(value[1])) return null;
        const type_definition = starts(std.mem.trimStart(u8, tail[1..], space), "type");
        if (value[0] == '%' and !type_definition) return null;
        var target = head;
        target.start += 1;
        return .{ .token = target, .kind = if (type_definition) .type_name else .constant };
    }
    const module = std.mem.eql(u8, value, "module") or std.mem.endsWith(u8, value, ".module");
    const func = std.mem.eql(u8, value, "define") or std.mem.eql(u8, value, "declare") or std.mem.eql(u8, value, "func") or std.mem.endsWith(u8, value, ".func");
    if (!module and !func) return null;
    while (l.next()) |tok| {
        if (tok.kind != .field or s[tok.start] != '@' or tok.end <= tok.start + 1) continue;
        var target = tok;
        target.start += 1;
        if (s[target.start] == '"' and target.end > target.start + 2 and s[target.end - 1] == '"') {
            target.start += 1;
            target.end -= 1;
        }
        return .{ .token = target, .kind = if (func) .function else .type_name };
    }
    if (module) return .{ .token = head, .kind = .type_name };
    return null;
}
