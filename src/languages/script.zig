//! Shell and PowerShell syntax assistance. Never source or execute the file.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Span = m.Span;
const eq = std.mem.eql;

const shell_keywords = "case do done elif else esac fi for function if in select then until while";
const shell_commands = "alias break cd continue declare echo eval exec exit export getopts local printf pwd read readonly return set shift source test trap type unset wait";
const ps_keywords = "begin break catch class continue data do dynamicparam else elseif end enum filter finally for foreach function if in param process return switch throw trap try until using while";
const ps_commands = "Add-Content Clear-Host ConvertFrom-Json ConvertTo-Json Copy-Item Export-Csv ForEach-Object Get-ChildItem Get-Command Get-Content Get-Date Get-Help Get-Item Get-Location Get-Member Get-Process Import-Csv Import-Module Join-Path Measure-Object Move-Item New-Item Out-File Read-Host Remove-Item Rename-Item Resolve-Path Select-Object Set-Content Set-Location Sort-Object Split-Path Start-Process Test-Path Where-Object Write-Error Write-Host Write-Output Write-Verbose Write-Warning";

const Group = struct {
    start: usize,
    closer: u8,
    scope: usize,
    parameters: bool,
    param: bool,
};

fn contains(words: []const u8, word: []const u8, ps: bool) bool {
    var it = std.mem.tokenizeScalar(u8, words, ' ');
    while (it.next()) |choice| {
        if (if (ps) std.ascii.eqlIgnoreCase(choice, word) else eq(u8, word, choice)) return true;
    }
    return false;
}
fn skipSpace(text: []const u8, start: usize) usize {
    var i = start;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return i;
}

const Parser = struct {
    a: Allocator,
    ps: bool,
    text: []const u8,
    index: *m.Index,
    definitions: std.StringHashMapUnmanaged(enum { parameter, other }) = .empty,
    functions: std.StringHashMapUnmanaged(usize) = .empty,
    called: ?usize = null,
    pos: usize = 0,
    groups: [192]Group = undefined,
    depth: usize = 0,
    scope: usize = 0,
    function_head: ?usize = null,
    want_function: bool = false,
    want_params: bool = false,
    want_file: bool = false,
    command: bool = true,
    declaration: enum { none, global, local } = .none,
    heredoc: ?[]const u8 = null,

    fn starts(p: *const Parser, value: []const u8) bool {
        return std.mem.startsWith(u8, p.text[p.pos..], value);
    }
    fn diagnostic(p: *Parser, start: usize, message: []const u8) !void {
        try p.index.diagnose(p.a, .{ .span = .{ .start = start, .end = @min(p.text.len, start + 1) }, .message = message });
    }
    fn key(p: *Parser, name: []const u8, scope: usize, is_var: bool) ![]const u8 {
        const canonical = if (p.ps) try std.ascii.allocLowerString(p.a, name) else name;
        return if (is_var) std.fmt.allocPrint(p.a, "v{d}:{s}", .{ scope, canonical }) else std.mem.concat(p.a, u8, &.{ "f:", canonical });
    }
    fn declare(p: *Parser, name: []const u8, id: []const u8, kind: u8, detail: []const u8) !void {
        const entry = try p.definitions.getOrPut(p.a, id);
        if (entry.found_existing) {
            return p.index.refer(p.a, .{ .span = Span.of(p.text, name), .key = id, .detail = detail });
        }
        entry.value_ptr.* = if (eq(u8, detail, "Parameter")) .parameter else .other;
        try p.index.declare(p.a, .{ .span = Span.of(p.text, name), .key = id, .name = name, .kind = kind, .detail = detail });
    }
    fn variable(p: *Parser, name: []const u8, assignment: bool, parameter: bool) !void {
        if (name.len == 0 or name.len > 256) return;
        const global = p.ps and (std.ascii.startsWithIgnoreCase(name, "global:") or std.ascii.startsWithIgnoreCase(name, "script:"));
        const scope = if (global) 0 else p.function_head orelse p.scope;
        var id = try p.key(name, scope, true);
        // Shell assignments are global unless declared local. Expandable
        // strings inherit the current scope and see outer declarations.
        const local = p.definitions.contains(id) or (assignment and (p.declaration == .local or p.ps));
        if (scope != 0 and !local) id = try p.key(name, 0, true);
        if (assignment) return p.declare(name, id, 13, if (parameter) "Parameter" else if (scope != 0 and local) "Local variable" else "Variable");
        try p.index.refer(p.a, .{ .span = Span.of(p.text, name), .key = id, .detail = if (p.ps and std.ascii.startsWithIgnoreCase(name, "env:")) "Environment variable" else "" });
    }
    fn expansion(p: *Parser, in_string: bool) !void {
        const mark = p.pos;
        p.pos += 1;
        const braced = p.starts("{");
        if (braced) p.pos += 1;
        const left = p.pos;
        if (braced and p.ps) {
            while (p.pos < p.text.len and std.mem.findScalar(u8, "}\r\n", p.text[p.pos]) == null) p.pos += 1;
        } else {
            const extra: []const u8 = if (p.ps) ":" else "";
            while (p.pos < p.text.len and m.wordByte(p.text[p.pos], extra)) p.pos += 1;
        }
        const name = p.text[left..p.pos];
        if (braced) {
            // In Shell, the rest may contain :-, %, / and nested expansions.
            // Only consume a bare closing brace here.
            if (p.starts("}")) p.pos += 1 else if (p.ps or p.pos == p.text.len or p.starts("\n")) try p.diagnostic(mark, "Unclosed variable expansion");
        }
        if (name.len == 0) return;
        const parameter = p.ps and !in_string and p.depth > 0 and p.groups[p.depth - 1].param;
        const next = skipSpace(p.text, p.pos);
        const assign = p.ps and !in_string and next < p.text.len and p.text[next] == '=' and !std.mem.startsWith(u8, p.text[next..], "==");
        if (parameter) p.groups[p.depth - 1].param = false;
        try p.variable(name, parameter or assign, parameter);
    }
    fn escape(p: *Parser) void {
        p.pos += 1;
        if (p.pos == p.text.len) return;
        const len = std.unicode.utf8ByteSequenceLength(p.text[p.pos]) catch 1;
        p.pos = @min(p.pos + len, p.text.len);
    }
    fn quote(p: *Parser) !void {
        const start = p.pos;
        const q = p.text[start];
        p.pos += 1;
        while (p.pos < p.text.len) {
            const c = p.text[p.pos];
            if (c == q) {
                p.pos += 1;
                if (p.ps and p.pos < p.text.len and p.text[p.pos] == q) {
                    p.pos += 1;
                    continue;
                }
                return;
            }
            if (q != '\'' and c == (if (p.ps) @as(u8, 96) else '\\')) {
                p.escape();
            } else if (q == '"' and c == '$') {
                try p.expansion(true);
            } else p.pos += 1;
        }
        try p.diagnostic(start, "Unterminated string");
    }
    fn newLine(p: *Parser) !void {
        p.command = true;
        p.called = null;
        p.declaration = .none;
        p.want_file = false;
        p.pos += 1;
        const delimiter = p.heredoc orelse return;
        p.heredoc = null;
        const start = p.pos - 1;
        while (p.pos < p.text.len) {
            const end = std.mem.findScalarPos(u8, p.text, p.pos, '\n') orelse p.text.len;
            const row = std.mem.trim(u8, p.text[p.pos..end], "\r\t ");
            p.pos = @min(end + 1, p.text.len);
            if (eq(u8, row, delimiter)) return;
        }
        try p.diagnostic(start, "Unterminated here document");
    }
    fn hereDocument(p: *Parser) bool {
        if (p.ps) {
            if (!(p.starts("@\"") or p.starts("@'"))) return false;
            p.heredoc = if (p.text[p.pos + 1] == '"') "\"@" else "'@";
            p.pos += 2;
            return true;
        }
        if (!p.starts("<<") or p.starts("<<<") or (p.pos > 0 and p.text[p.pos - 1] == '<')) return false;
        if (p.depth > 0 and p.groups[p.depth - 1].closer == ')') return false;
        var i = skipSpace(p.text, p.pos + 2);
        if (i < p.text.len and p.text[i] == '-') i = skipSpace(p.text, i + 1);
        const q: u8 = if (i < p.text.len and (p.text[i] == '"' or p.text[i] == '\'')) p.text[i] else 0;
        if (q != 0) i += 1;
        const start = i;
        while (i < p.text.len and m.wordByte(p.text[i], "-")) i += 1;
        if (i == start) return false;
        p.heredoc = p.text[start..i];
        p.pos = if (q != 0 and i < p.text.len and p.text[i] == q) i + 1 else i;
        return true;
    }
    fn source(p: *Parser) !void {
        p.want_file = false;
        const q = p.text[p.pos];
        const quoted = q == '"' or q == '\'';
        const start = p.pos + @as(usize, @intFromBool(quoted));
        var end = start;
        while (end < p.text.len and p.text[end] != '\n' and (if (quoted) p.text[end] != q else std.mem.findScalar(u8, " \t\r;|&", p.text[end]) == null)) end += 1;
        var path = p.text[start..end];
        const root = "$PSScriptRoot";
        if (p.ps and q != '\'' and std.ascii.startsWithIgnoreCase(path, root) and path.len > root.len and std.fs.path.isSep(path[root.len]))
            path = path[root.len + 1 ..];
        if (path.len != 0 and std.mem.findAny(u8, path, "$*?") == null)
            try p.index.refer(p.a, .{ .span = .{ .start = start, .end = end }, .key = "", .file = path, .detail = "Imported script" });
        if (quoted and (end == p.text.len or p.text[end] != q)) try p.diagnostic(p.pos, "Unterminated script path");
        p.pos = if (quoted and end < p.text.len and p.text[end] == q) end + 1 else @max(end, p.pos + 1);
    }
    fn bare(p: *Parser) !void {
        const start = p.pos;
        const extra: []const u8 = if (p.ps) "-:" else "-";
        while (p.pos < p.text.len and m.wordByte(p.text[p.pos], extra)) p.pos += 1;
        const name = p.text[start..p.pos];
        if (name.len > 256) return;
        const next = skipSpace(p.text, p.pos);
        const tail = p.text[next..];
        if (p.want_function or (!p.ps and p.command and std.mem.startsWith(u8, tail, "()"))) {
            p.want_function = false;
            p.function_head = start + 1;
            p.command = false;
            const id = try p.key(name, 0, false);
            if (p.ps) try p.functions.put(p.a, id, start + 1);
            try p.declare(name, id, 12, if (p.ps) "PowerShell function" else "Shell function");
            return;
        }
        if (p.ps and std.ascii.eqlIgnoreCase(name, "param") and std.mem.startsWith(u8, tail, "(")) {
            p.want_params = true;
            return;
        }
        const standalone = start == 0 or std.mem.findScalar(u8, " \t", p.text[start - 1]) != null;
        const assigned = p.starts("=") or p.starts("+=");
        const bare_arg = p.pos == p.text.len or std.mem.findScalar(u8, " \t\r\n;|&", p.text[p.pos]) != null;
        if (!p.ps and ((p.command and assigned) or (p.declaration != .none and standalone and (assigned or bare_arg))) and
            !std.ascii.isDigit(name[0]) and std.mem.findScalar(u8, name, '-') == null)
        {
            try p.variable(name, true, false);
            p.command = false;
            return;
        }
        if (!p.command) {
            if (p.called) |scope| {
                if (start >= 2 and p.text[start - 1] == '-' and std.ascii.isWhitespace(p.text[start - 2])) {
                    const id = try p.key(name, scope, true);
                    if (p.definitions.get(id) == .parameter)
                        try p.index.refer(p.a, .{ .span = Span.of(p.text, name), .key = id, .detail = "Named argument" });
                }
            }
            return;
        }
        p.command = false;
        p.called = null;
        if (if (p.ps) contains("function filter", name, true) else eq(u8, name, "function")) {
            p.want_function = true;
        } else if (if (p.ps) std.ascii.eqlIgnoreCase(name, "Import-Module") else eq(u8, name, "source")) {
            p.want_file = true;
        } else if (!p.ps and contains("declare local export readonly typeset", name, false)) {
            p.declaration = if (contains("declare local typeset", name, false)) .local else .global;
        } else if (!p.ps and contains("then do else elif if until while", name, false)) {
            p.command = true;
        } else {
            const known = contains(if (p.ps) ps_commands else shell_commands, name, p.ps);
            const help = if (known) (if (p.ps) "PowerShell cmdlet" else "Shell builtin") else "";
            const id = try p.key(name, 0, false);
            if (p.ps) p.called = p.functions.get(id);
            try p.index.refer(p.a, .{ .span = Span.of(p.text, name), .key = id, .detail = help });
        }
    }
    fn open(p: *Parser, c: u8) !void {
        if (p.depth >= p.groups.len) {
            try p.diagnostic(p.pos, "Script nesting limit reached");
            p.pos = p.text.len;
            return;
        }
        const params = p.ps and c == '(' and (p.want_params or p.function_head != null);
        p.groups[p.depth] = .{
            .start = p.pos,
            .closer = if (c == '(') ')' else if (c == '[') ']' else '}',
            .scope = p.scope,
            .parameters = params,
            .param = params,
        };
        p.depth += 1;
        if (c == '{') {
            if (p.function_head) |id| p.scope = id;
            p.function_head = null;
        }
        p.want_params = false;
        p.command = true;
        p.pos += 1;
    }
    fn close(p: *Parser, c: u8) !void {
        if (p.depth > 0 and p.groups[p.depth - 1].closer == c) {
            p.depth -= 1;
            p.scope = p.groups[p.depth].scope;
        } else if (p.ps) try p.diagnostic(p.pos, "Unexpected closing delimiter");
        p.command = false;
        p.pos += 1;
    }
    fn scan(p: *Parser) !void {
        const start = m.contentStart(p.text);
        p.pos = start;
        while (p.pos < p.text.len) {
            if (p.index.symbols.items.len >= 16384 or p.index.links.items.len >= 65536) return;
            const c = p.text[p.pos];
            const boundary = p.pos == start or std.mem.findScalar(u8, "\r\n \t;|&({", p.text[p.pos - 1]) != null;
            if (c == ' ' or c == '\t' or c == '\r') {
                p.pos += 1;
            } else if (c == '\n') {
                try p.newLine();
            } else if (p.ps and p.starts("<#")) {
                const end = std.mem.findPos(u8, p.text, p.pos + 2, "#>") orelse return p.diagnostic(p.pos, "Unterminated block comment");
                p.pos = end + 2;
            } else if (c == '#' and boundary) {
                p.pos = std.mem.findScalarPos(u8, p.text, p.pos, '\n') orelse p.text.len;
            } else if (p.want_file) {
                try p.source();
            } else if (p.hereDocument()) {
                continue;
            } else if (c == (if (p.ps) @as(u8, 96) else '\\')) {
                p.escape();
            } else if (c == '\'' or c == '"' or c == 96) {
                try p.quote();
                p.command = false;
            } else if (c == '$') {
                try p.expansion(false);
                p.command = false;
            } else if (c == '.' and p.command and skipSpace(p.text, p.pos + 1) != p.pos + 1) {
                p.pos += 1;
                p.want_file = true;
                p.command = false;
            } else if (m.wordByte(c, "")) {
                try p.bare();
            } else if (c == '(' or (c == '{' and (p.ps or p.function_head != null or (boundary and p.shellBrace()))) or (p.ps and c == '[')) {
                try p.open(c);
            } else if (c == ')' or (c == '}' and (p.ps or (boundary and p.shellBrace()))) or (p.ps and c == ']')) {
                try p.close(c);
            } else {
                if (c == ';' or c == '|' or c == '&' or (p.ps and c == '=')) {
                    p.command = true;
                    p.called = null;
                    p.declaration = .none;
                }
                if (p.ps and c == ',' and p.depth > 0) {
                    const group = &p.groups[p.depth - 1];
                    group.param = group.parameters;
                }
                p.pos += 1;
            }
        }
        if (p.depth != 0) try p.diagnostic(p.groups[p.depth - 1].start, "Unclosed script group");
        if (p.want_function) try p.diagnostic(p.text.len, "Expected a function name");
    }
    fn shellBrace(p: *const Parser) bool {
        // {one,two} and {1..10} are brace expansions, not grouping tokens.
        return p.pos + 1 == p.text.len or std.mem.findScalar(u8, " \r\n\t;|&()<>", p.text[p.pos + 1]) != null;
    }
};

pub fn parse(a: Allocator, ps: bool, text: []const u8, index: *m.Index) !void {
    var parser = Parser{ .a = a, .ps = ps, .text = text, .index = index };
    try parser.scan();
}

fn namedArguments(a: Allocator, text: []const u8, span: Span, prefix: []const u8, index: *const m.Index, out: *m.Completions) !void {
    var start = span.start;
    while (start > 0 and std.mem.findScalar(u8, "\n|;&=({", text[start - 1]) == null) start -= 1;
    start = skipSpace(text, if (start == 0) m.contentStart(text) else start);
    var end = start;
    while (end < text.len and m.wordByte(text[end], "-:")) end += 1;
    const command = text[start..end];
    for (index.symbols.items) |fn_symbol| {
        if (fn_symbol.kind != 12 or !std.ascii.eqlIgnoreCase(fn_symbol.name, command)) continue;
        const scope = try std.fmt.allocPrint(a, "v{d}:", .{fn_symbol.span.start + 1});
        for (index.symbols.items) |parameter| {
            if (!std.mem.startsWith(u8, parameter.key, scope) or !eq(u8, parameter.detail, "Parameter")) continue;
            if (!std.ascii.startsWithIgnoreCase(parameter.name, prefix[1..])) continue;
            const label = try std.mem.concat(a, u8, &.{ "-", parameter.name });
            try out.add(a, .{ .span = span, .label = label, .detail = fn_symbol.name, .kind = 5 });
        }
        return;
    }
    if (!contains(ps_commands, command, true)) return;
    if (contains("Get-Content Set-Content Add-Content Get-ChildItem Get-Item Test-Path Remove-Item Copy-Item Move-Item Resolve-Path", command, true))
        try m.offerWords(a, out, span, prefix, "-Path -LiteralPath", 5, "Path parameter");
    if (std.ascii.eqlIgnoreCase(command, "Get-Content"))
        try m.offerWords(a, out, span, prefix, "-Raw -Encoding -TotalCount -Tail -Wait", 5, "Get-Content");
    try m.offerWords(a, out, span, prefix, "-Verbose -Debug -ErrorAction -ErrorVariable -WarningAction -WarningVariable -InformationAction -InformationVariable -OutVariable -OutBuffer -PipelineVariable", 5, "Common cmdlet parameter");
}

pub fn complete(a: Allocator, ps: bool, text: []const u8, offset: usize, index: *const m.Index, out: *m.Completions) !void {
    const span = m.word(text, offset, if (ps) "-:" else "-");
    const prefix = text[span.start..offset];
    if (ps and prefix.len != 0 and prefix[0] == '-' and span.start > 0 and std.ascii.isWhitespace(text[span.start - 1]))
        return namedArguments(a, text, span, prefix, index, out);
    const variable = std.mem.endsWith(u8, text[0..span.start], "$") or std.mem.endsWith(u8, text[0..span.start], "${");
    for (index.symbols.items) |symbol| {
        if ((symbol.kind == 13) != variable) continue;
        if (!std.ascii.startsWithIgnoreCase(symbol.name, prefix)) continue;
        try out.add(a, .{ .span = span, .label = symbol.name, .kind = if (variable) 6 else 3, .detail = symbol.detail });
    }
    if (variable) {
        return m.offerWords(a, out, span, prefix, if (ps) "args Error false HOME Host input LASTEXITCODE MyInvocation null PID PSCommandPath PSScriptRoot PSVersionTable PWD true" else "HOME IFS LANG PATH PWD SHELL USER", 6, "Automatic or environment variable");
    }
    try m.offerWords(a, out, span, prefix, if (ps) ps_keywords else shell_keywords, 14, "Keyword");
    try m.offerWords(a, out, span, prefix, if (ps) ps_commands else shell_commands, 3, if (ps) "Cmdlet" else "Shell builtin");
}

test "Shell functions, expansion, comments, heredocs and quoted strings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\#!/usr/bin/env bash
        \\name='world'
        \\# pretend() { }
        \\greet() { local s=hello; echo "$s ${name}"; }
        \\cat <<'END'
        \\fiction() { echo "$name"; }
        \\END
        \\greet hello
    ;
    var index = m.Index{};
    try parse(a, false, text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expectEqual(3, index.symbols.items.len);
    const fn_hit = index.linkAt(text.len - 9).?;
    try t.expectEqualStrings("greet", index.find(fn_hit.key).?.name);
    const var_hit = index.linkAt(std.mem.find(u8, text, "name}").?).?;
    try t.expectEqualStrings("name", index.find(var_hit.key).?.name);
    var out = m.Completions{};
    try complete(a, false, text, text.len - 8, &index, &out);
    try t.expectEqualStrings("greet", out.items.items[0].label);
    try t.expectEqualStrings("greet", out.items.items[0].span.slice(text));
    index = .{};
    try parse(a, false, "echo 'none", &index);
    try t.expectEqual(1, index.diagnostics.items.len);
}

test "PowerShell parameters have local scopes and hyphenated functions are case insensitive" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\<# function Bogus { } #>
        \\$Label='outer'
        \\function Get-Greeting { param([string]$Label, $Count=1) Write-Output "$label" }
        \\get-greeting -Label $Label
    ;
    var index = m.Index{};
    try parse(a, true, text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expectEqual(4, index.symbols.items.len);
    const fn_at = std.mem.find(u8, text, "get-greeting").?;
    try t.expectEqualStrings("Get-Greeting", index.find(index.linkAt(fn_at).?.key).?.name);
    const inner = index.linkAt(std.mem.find(u8, text, "$label").? + 1).?;
    try t.expectEqualStrings("Parameter", index.find(inner.key).?.detail);
    const outer = index.linkAt(text.len - 1).?;
    try t.expectEqualStrings("Variable", index.find(outer.key).?.detail);
    var out = m.Completions{};
    try complete(a, true, text, fn_at + 6, &index, &out);
    try t.expectEqualStrings("Get-Greeting", out.items.items[0].label);
    try t.expectEqualStrings("get-greeting", out.items.items[0].span.slice(text));
    index = .{};
    try parse(a, true, "function Fail {", &index);
    try t.expectEqual(1, index.diagnostics.items.len);
}

test "Shell bare locals shadow globals and brace expansions stay literal" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\value=outside
        \\run() {
        \\    local -r value
        \\    export FLAG=on
        \\    echo {foo,bar} {1..4} $value
        \\}
        \\echo $value $FLAG
    ;
    var index = m.Index{};
    try parse(a, false, text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    try t.expectEqual(4, index.symbols.items.len);
    const inner = index.linkAt(std.mem.find(u8, text, "$value").? + 1).?;
    const outer = index.linkAt(std.mem.findLast(u8, text, "$value").? + 1).?;
    try t.expectEqualStrings("Local variable", index.find(inner.key).?.detail);
    try t.expectEqualStrings("Variable", index.find(outer.key).?.detail);
    try t.expectEqualStrings("FLAG", index.find(index.linkAt(text.len).?.key).?.name);
}

test "PowerShell parameter lists keep types, default expressions and subsequent parameters distinct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = "function Report { PARAM([string]$A=$env:UserName,[int]$Count=2) Write-Host $a $Count }";
    var index = m.Index{};
    try parse(arena.allocator(), true, text, &index);
    try std.testing.expectEqual(3, index.symbols.items.len);
    const param = index.linkAt(std.mem.findLast(u8, text, "Count").?).?;
    try std.testing.expectEqualStrings("Parameter", index.find(param.key).?.detail);
}

test "PowerShell named arguments only expose the called function's parameters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "\xef\xbb\xbffunction Get-Info { param([string]$Name) $Nick = 'demo' }\n" ++
        "function Get-Other($Number) { $Number }\n" ++
        "$item = get-info -name '周'\nGet-Content -Pa";
    var index = m.Index{};
    try parse(a, true, text, &index);
    try t.expectEqual(0, index.diagnostics.items.len);
    const arg = std.mem.find(u8, text, "-name").?;
    try t.expectEqualStrings("Name", index.find(index.linkAt(arg + 2).?.key).?.name);
    var out = m.Completions{};
    try complete(a, true, text, arg + 2, &index, &out);
    try t.expectEqual(1, out.items.items.len);
    try t.expectEqualStrings("-Name", out.items.items[0].label);
    try t.expectEqualStrings("-name", out.items.items[0].span.slice(text));
    out = .{};
    try complete(a, true, text, text.len, &index, &out);
    try t.expectEqualStrings("-Path", out.items.items[0].label);
}
