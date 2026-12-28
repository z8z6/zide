const std = @import("std");

const Parser = @This();

pub const Diagnostic = struct {
    message: []const u8,
    line: usize,
    column: usize,
};

pub const Token = struct {
    text: []const u8,
    offset: usize,
};

pub const Selector = struct {
    kind: enum { id, role },
    name: Token,
    preset: ?Token = null,
    state: ?Token = null,
};

pub const Declaration = struct {
    name: Token,
    value: Token,
};

source: []const u8,
diagnostic: *Diagnostic,
offset: usize = 0,

/// Consumers that only scan for syntax errors can ignore selector metadata.
pub fn nextRule(self: *Parser) error{InvalidStylesheet}!?Token {
    return (try self.nextSelector() orelse return null).name;
}

/// #id targets one retained node. @role[.preset][:state] also styles
/// controls that are drawn directly, without a retained widget ID.
pub fn nextSelector(self: *Parser) error{InvalidStylesheet}!?Selector {
    if (self.offset == 0 and std.mem.startsWith(u8, self.source, "\xef\xbb\xbf")) self.offset = 3;
    try self.skipTrivia();
    if (self.offset == self.source.len) return null;
    const role = self.consume('@');
    if (!role) try self.expect('#', "expected a widget ID (#) or a component role (@)");
    var selector: Selector = .{ .kind = if (role) .role else .id, .name = try self.identifier() };
    if (role and self.consume('.')) selector.preset = try self.identifier();
    if (role and self.consume(':')) selector.state = try self.identifier();
    try self.skipTrivia();
    try self.expect('{', "expected '{' after selector");
    return selector;
}

/// A null declaration marks the end of the current rule.
pub fn nextDeclaration(self: *Parser) error{InvalidStylesheet}!?Declaration {
    try self.skipTrivia();
    if (self.consume('}')) return null;
    if (self.offset == self.source.len) return self.failAt(self.offset, "expected '}' after rule");
    const name = try self.identifier();
    try self.skipTrivia();
    try self.expect(':', "expected ':' after property name");
    try self.skipTrivia();
    const start = self.offset;
    while (self.offset < self.source.len) : (self.offset += 1) {
        const byte = self.source[self.offset];
        if (std.ascii.isWhitespace(byte) or byte == ';' or byte == '}' or byte == '/') break;
    }
    if (start == self.offset) return self.failAt(start, "expected a property value");
    const value: Token = .{ .text = self.source[start..self.offset], .offset = start };
    try self.skipTrivia();
    try self.expect(';', "expected ';' after property value");
    return .{ .name = name, .value = value };
}

pub fn failAt(self: *Parser, offset: usize, message: []const u8) error{InvalidStylesheet} {
    var line: usize = 1;
    var column: usize = 1;
    for (self.source[0..offset]) |byte| {
        if (byte == '\n') {
            line += 1;
            column = 1;
        } else {
            column += 1;
        }
    }
    self.diagnostic.* = .{ .message = message, .line = line, .column = column };
    return error.InvalidStylesheet;
}

fn identifier(self: *Parser) error{InvalidStylesheet}!Token {
    const start = self.offset;
    while (self.offset < self.source.len) : (self.offset += 1) {
        const byte = self.source[self.offset];
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') break;
    }
    if (start == self.offset) return self.failAt(start, "expected an identifier");
    return .{ .text = self.source[start..self.offset], .offset = start };
}

fn skipTrivia(self: *Parser) error{InvalidStylesheet}!void {
    while (self.offset < self.source.len) {
        if (std.ascii.isWhitespace(self.source[self.offset])) {
            self.offset += 1;
        } else if (std.mem.startsWith(u8, self.source[self.offset..], "/*")) {
            const end = std.mem.findPos(u8, self.source, self.offset + 2, "*/") orelse
                return self.failAt(self.offset, "unterminated comment");
            self.offset = end + 2;
        } else {
            break;
        }
    }
}

fn consume(self: *Parser, byte: u8) bool {
    if (self.offset == self.source.len or self.source[self.offset] != byte) return false;
    self.offset += 1;
    return true;
}

fn expect(self: *Parser, byte: u8, message: []const u8) error{InvalidStylesheet}!void {
    if (!self.consume(byte)) return self.failAt(self.offset, message);
}
