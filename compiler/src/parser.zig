//! Line-oriented recursive-descent parser for Yum (SPEC.md sections 2-5).
//! Statements end at the end of a line, so the parser walks lines and only
//! drops to character level for expressions and `explicit` blocks.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const Parser = struct {
    lines: [][]const u8,
    /// `lines` with `/* ... */` comments blanked out (same length, same columns).
    code: [][]const u8,
    i: usize = 0,
    diags: *ast.Diags,
    /// Set when a block ended on `} else ...`: the text after `}`.
    pending_else: ?[]const u8 = null,
    /// Set when an `if` chain ended on `} unless ...`: the text after `unless`.
    pending_unless: ?[]const u8 = null,
    /// Line number of the line before the first: files of a project get their own ranges.
    base: u32 = 0,

    fn lineNo(p: *Parser) u32 {
        return p.base + @as(u32, @intCast(p.i + 1));
    }

    fn err(p: *Parser, col: u32, msg: []const u8) void {
        p.diags.err("E001", p.lineNo(), col, msg);
    }
};

/// Cut a `//` comment off a line. `//` counts only at the start of the line
/// or after whitespace, and not inside a "string".
pub fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    var k: usize = 0;
    while (k < line.len) : (k += 1) {
        const ch = line[k];
        if (in_str) {
            if (ch == '\\') {
                k += 1;
            } else if (ch == '"') {
                in_str = false;
            }
            continue;
        }
        if (ch == '"') {
            in_str = true;
        } else if (ch == '/' and k + 1 < line.len and line[k + 1] == '/' and
            (k == 0 or line[k - 1] == ' ' or line[k - 1] == '\t'))
        {
            return line[0..k];
        }
    }
    return line;
}

fn firstCol(line: []const u8) u32 {
    var k: usize = 0;
    while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
    return @intCast(k + 1);
}

fn dropSemicolon(s: []const u8) []const u8 {
    const t = u.trimRight(s);
    return if (t.len > 0 and t[t.len - 1] == ';') u.trimRight(t[0 .. t.len - 1]) else t;
}

/// Where the raw code of an `explicit [lang] {` block ends: the line and
/// column of its closing brace. `pos` is just after the opening brace.
/// Braces are counted, skipping strings, character literals and `//` comments.
pub const RawEnd = struct { line: usize, pos: usize };

pub fn explicitEnd(lines: []const []const u8, start_line: usize, start_pos: usize) ?RawEnd {
    var depth: usize = 1;
    var li = start_line;
    var pos = start_pos;
    while (li < lines.len) : ({
        li += 1;
        pos = 0;
    }) {
        const line = lines[li];
        var quote: u8 = 0;
        while (pos < line.len) : (pos += 1) {
            const ch = line[pos];
            if (quote != 0) {
                if (ch == '\\') {
                    pos += 1;
                } else if (ch == quote) {
                    quote = 0;
                }
                continue;
            }
            if (ch == '"' or ch == '\'') {
                quote = ch;
            } else if (ch == '/' and pos + 1 < line.len and line[pos + 1] == '/') {
                break; // rest of the line is a comment
            } else if (ch == '{') {
                depth += 1;
            } else if (ch == '}') {
                depth -= 1;
                if (depth == 0) return .{ .line = li, .pos = pos };
            }
        }
    }
    return null;
}

/// Column just after the `{` of an `explicit [lang] {` line, or null if the
/// line isn't one.
pub fn explicitOpen(line: []const u8) ?usize {
    const t = u.trim(stripComment(line));
    if (!u.startsWithWord(t, "explicit") or t[t.len - 1] != '{') return null;
    const kw = std.mem.indexOf(u8, line, "explicit").?;
    return if (std.mem.indexOfScalarPos(u8, line, kw, '{')) |b| b + 1 else null;
}

/// Replace `/* ... */` comments with spaces, so the parser never sees them.
/// Strings, `//` comments and the raw code of `explicit` blocks are left alone.
fn blankBlockComments(lines: []const []const u8) [][]const u8 {
    const out = u.gpa.alloc([]const u8, lines.len) catch u.oom();
    var in_comment = false;
    var li: usize = 0;
    while (li < lines.len) : (li += 1) {
        const line = lines[li];
        if (!in_comment) if (explicitOpen(line)) |open| {
            // raw target code: copied as it is, up to the closing brace
            const end = explicitEnd(lines, li, open) orelse RawEnd{ .line = lines.len - 1, .pos = 0 };
            while (li < end.line) : (li += 1) out[li] = lines[li];
            out[li] = lines[li];
            continue;
        };
        var buf: ?[]u8 = null;
        var in_str = false;
        var k: usize = 0;
        while (k < line.len) : (k += 1) {
            const ch = line[k];
            if (in_comment) {
                if (buf == null) buf = u.dupe(line);
                if (ch == '*' and k + 1 < line.len and line[k + 1] == '/') {
                    buf.?[k] = ' ';
                    buf.?[k + 1] = ' ';
                    k += 1;
                    in_comment = false;
                } else if (ch != '\t') buf.?[k] = ' ';
                continue;
            }
            if (in_str) {
                if (ch == '\\') k += 1 else if (ch == '"') in_str = false;
                continue;
            }
            if (ch == '"') {
                in_str = true;
            } else if (ch == '/' and k + 1 < line.len and line[k + 1] == '/' and (k == 0 or line[k - 1] == ' ' or line[k - 1] == '\t')) {
                break; // a `//` comment: the rest of the line is not code
            } else if (ch == '/' and k + 1 < line.len and line[k + 1] == '*') {
                if (buf == null) buf = u.dupe(line);
                buf.?[k] = ' ';
                buf.?[k + 1] = ' ';
                k += 1;
                in_comment = true;
            }
        }
        out[li] = if (buf) |b| b else line;
    }
    return out;
}

const Balance = struct { paren: i32 = 0, brace: i32 = 0 };

/// Count `( [` against `) ]` and `{` against `}` outside strings.
fn balanceOf(s: []const u8) Balance {
    var b: Balance = .{};
    var in_str = false;
    var k: usize = 0;
    while (k < s.len) : (k += 1) {
        const ch = s[k];
        if (in_str) {
            if (ch == '\\') k += 1 else if (ch == '"') in_str = false;
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '(', '[' => b.paren += 1,
            ')', ']' => b.paren -= 1,
            '{' => b.brace += 1,
            '}' => b.brace -= 1,
            else => {},
        }
    }
    return b;
}

/// A line that ends a block header: `... {` with everything else balanced.
fn isHeader(s: []const u8) bool {
    if (s.len == 0 or s[s.len - 1] != '{') return false;
    const b = balanceOf(s);
    return b.paren == 0 and b.brace == 1;
}

fn isComplete(s: []const u8) bool {
    if (isHeader(s)) return true;
    if (s.len == 0 or s[s.len - 1] != ';') return false;
    const b = balanceOf(s);
    return b.paren == 0 and b.brace == 0;
}

fn isKeywordLine(t: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |w| if (u.startsWithWord(t, w)) return true;
    return false;
}

/// `import x`, `type X | ...`: lines that are not statements, as opposed to
/// `type := 3;`.
fn isDeclLine(t: []const u8) bool {
    for ([_][]const u8{ "import", "type" }) |w| {
        if (!u.startsWithWord(t, w)) continue;
        const rest = u.trim(t[w.len..]);
        if (rest.len == 0) return true;
        if (!(u.isIdentStart(rest[0]) or rest[0] == '"')) return false;
        return std.mem.indexOfAny(u8, rest, "=(:;") == null;
    }
    return false;
}

/// Is `t` the start of a new statement (so the unfinished one before it is
/// missing its `;`) rather than a continuation of the same statement?
fn startsNewStatement(buf: []const u8, t: []const u8) bool {
    if (buf.len == 0 or t.len == 0) return false;
    const b = balanceOf(buf);
    if (b.paren != 0 or b.brace != 0) return false;
    const last = buf[buf.len - 1];
    const ends_value = u.isIdentChar(last) or last == ')' or last == ']' or last == '"' or last == '}' or
        u.endsWith(buf, "++") or u.endsWith(buf, "--");
    if (!ends_value) return false;
    if (!(u.isIdentStart(t[0]) or std.ascii.isDigit(t[0]) or t[0] == '"')) return false;
    return !isKeywordLine(t, &.{ "and", "or", "given", "in", "else", "unless" });
}

/// The `§` that starts a hint line (two bytes in UTF-8).
const hint_mark = "§";

fn isHintLine(t: []const u8) bool {
    return u.startsWith(t, hint_mark);
}

fn isBoundary(t: []const u8) bool {
    if (t.len == 0) return false;
    if (t[0] == '}' or t[0] == '|' or t[0] == '~' or isHintLine(t)) return true;
    return isKeywordLine(t, &.{ "struct", "enum", "union", "explicit" }) or isDeclLine(t);
}

/// Turn physical lines into statements. A statement of code ends with `;`
/// (or opens a block with `{`) and may run over several lines: the lines are
/// joined onto the first one and the others become empty, so line numbers
/// stay right. `|` and `~` lines, type bodies, `import`, `explicit` blocks and
/// descriptions (`int x | text`) end with the line, as before.
fn joinStatements(code: []const []const u8, diags: *ast.Diags, base: u32) [][]const u8 {
    const out = u.gpa.alloc([]const u8, code.len) catch u.oom();
    var buf: u.Str = .empty;
    var gathering = false;
    var buf_line: usize = 0;
    var buf_indent: []const u8 = "";
    var prose_depth: usize = 0;

    var li: usize = 0;
    while (li < code.len) : (li += 1) {
        const raw = code[li];
        const t = u.trim(stripComment(raw));
        out[li] = "";

        if (gathering) {
            if (t.len == 0) continue;
            if (!isBoundary(t) and !startsNewStatement(buf.items, t)) {
                u.put(&buf, " ");
                u.put(&buf, t);
                if (isComplete(buf.items)) {
                    out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
                    gathering = false;
                }
                continue;
            }
            // the statement before this line never got its `;`
            diags.err("E034", base + @as(u32, @intCast(buf_line + 1)), firstCol(code[buf_line]), "missing `;` at the end of this statement");
            out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
            gathering = false;
        }

        if (t.len == 0) {
            out[li] = raw;
            continue;
        }
        // raw target code is copied untouched
        if (explicitOpen(raw)) |open| {
            const end = explicitEnd(code, li, open) orelse RawEnd{ .line = code.len - 1, .pos = 0 };
            while (li <= end.line) : (li += 1) out[li] = code[li];
            li -= 1;
            continue;
        }
        // inside `| { ... }` every line is prose
        if (prose_depth > 0) {
            out[li] = raw;
            if (u.eql(t, "}") or u.eql(t, "};")) {
                prose_depth -= 1;
            } else if (t[t.len - 1] == '{') prose_depth += 1;
            continue;
        }
        if (t[0] == '|' or isHintLine(t)) {
            out[li] = raw;
            const rest = u.trim(if (t[0] == '|') t[1..] else t[hint_mark.len..]);
            if (t[0] == '|' and u.eql(rest, "{")) {
                prose_depth = 1;
            } else if (opensLongProse(rest)) {
                // `| (` ... `)`: one prompt over several lines
                var depth = balanceOf(rest).paren;
                while (depth > 0 and li + 1 < code.len) {
                    li += 1;
                    out[li] = code[li];
                    depth += balanceOf(u.trim(stripComment(code[li]))).paren;
                }
            }
            continue;
        }
        if (t[0] == '~' or t[0] == '}' or isDeclLine(t) or
            (u.startsWithWord(t, "law") and u.startsWith(u.trim(t[3..]), "|")))
        {
            out[li] = raw;
            continue;
        }
        if (isKeywordLine(t, &.{ "struct", "enum", "union" })) {
            // the body is read line by line, up to the closing brace
            out[li] = raw;
            var depth = balanceOf(t).brace;
            while (depth > 0 and li + 1 < code.len) {
                li += 1;
                out[li] = code[li];
                depth += balanceOf(u.trim(stripComment(code[li]))).brace;
            }
            continue;
        }
        // a description (`int x = 3 | text`) ends the statement
        if (findBar(t) != null or isHeader(t)) {
            out[li] = raw;
            continue;
        }
        // an ordinary statement: gather lines up to its `;`
        buf = .empty;
        u.put(&buf, t);
        buf_line = li;
        buf_indent = raw[0 .. firstCol(raw) - 1];
        if (isComplete(buf.items)) {
            out[li] = raw;
        } else gathering = true;
    }
    if (gathering) {
        diags.err("E034", base + @as(u32, @intCast(buf_line + 1)), firstCol(code[buf_line]), "missing `;` at the end of this statement");
        out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
    }
    return out;
}

pub fn parse(path: []const u8, source: []const u8, diags: *ast.Diags) ast.File {
    return parseAt(path, source, 0, diags);
}

/// Parse one file of a project whose lines are numbered from `base + 1`.
pub fn parseAt(path: []const u8, source: []const u8, base: u32, diags: *ast.Diags) ast.File {
    const all_lines = u.splitLines(source);
    var p: Parser = .{ .lines = all_lines, .code = joinStatements(blankBlockComments(all_lines), diags, base), .diags = diags, .base = base };
    var imports: std.ArrayList(ast.Import) = .empty;
    var fns: std.ArrayList(ast.Fn) = .empty;
    var lets: std.ArrayList(ast.Let) = .empty;
    var attrs: std.ArrayList(ast.Attr) = .empty;
    var types: std.ArrayList(ast.TypeDecl) = .empty;
    var consts: std.ArrayList(ast.Const) = .empty;

    while (p.i < p.lines.len) {
        const raw = p.code[p.i];
        const t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "import")) {
            if (parseImport(&p, t, col)) |im| u.append(ast.Import, &imports, im);
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "extern")) {
            const rest = u.trim(t["extern".len..]);
            if (u.startsWithWord(rest, "type")) {
                if (parseOpaque(&p, rest, col)) |td| {
                    var ext = td;
                    ext.is_extern = true;
                    u.append(ast.TypeDecl, &types, ext);
                }
            } else if (parseExtern(&p, rest, col)) |f| u.append(ast.Fn, &fns, f);
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "type")) {
            if (parseOpaque(&p, t, col)) |td| u.append(ast.TypeDecl, &types, td);
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "struct") or u.startsWithWord(t, "enum") or u.startsWithWord(t, "union")) {
            if (parseTypeDecl(&p, t, col)) |td| u.append(ast.TypeDecl, &types, td);
            continue;
        }
        if (t[0] == '~') {
            if (parseAttr(&p, t, col)) |a| u.append(ast.Attr, &attrs, a);
            p.i += 1;
            continue;
        }
        if (isHintLine(t)) {
            p.err(col, "a `§` hint goes inside a function, next to the code it is about");
            p.i += 1;
            continue;
        }
        const opens_block = t[t.len - 1] == '{';
        if (oldTopLevel(t)) |hint| {
            p.err(col, hint);
            p.i += 1;
            if (opens_block) _ = parseBlock(&p, p.lineNo() - 1, "the block", .none);
            continue;
        }
        const head = if (findBar(t)) |bar| t[0..bar] else t;
        if (findTop(head, "::")) |at| {
            if (parseConst(&p, t, col, at)) |k| u.append(ast.Const, &consts, k);
            p.i += 1;
            continue;
        }
        if (opens_block and findAssign(head) == null) {
            if (parseFn(&p, t, col)) |f| u.append(ast.Fn, &fns, f);
            continue;
        }
        if (parseGlobal(&p, t, col)) |l| u.append(ast.Let, &lets, l);
        p.i += 1;
    }

    return .{
        .path = path,
        .source = source,
        .lines = p.lines,
        .fns = fns.toOwnedSlice(u.gpa) catch u.oom(),
        .lets = lets.toOwnedSlice(u.gpa) catch u.oom(),
        .attrs = attrs.toOwnedSlice(u.gpa) catch u.oom(),
        .types = types.items,
        .consts = consts.items,
        .imports = imports.items,
    };
}

/// Keywords of the syntax before v0.2, with what to write now.
fn oldTopLevel(t: []const u8) ?[]const u8 {
    if (u.startsWithWord(t, "fn")) return "`fn` is not used any more: write `ReturnType name(Type param) {`, or `name(Type param) {` when nothing is returned";
    if (u.startsWithWord(t, "let")) return "`let` is not used any more: write `Type name = value`";
    if (u.startsWithWord(t, "const")) return "`const` is not used any more: write `NAME :: value`";
    return null;
}

const TypeName = struct { ty: ?[]const u8, name: []const u8 };

/// A type as it is written: a name, `?`, `[T]` or `!T`.
fn isTypeText(t: []const u8) bool {
    var s = t;
    if (s.len > 0 and s[0] == '!') s = s[1..];
    // `?T`: a value that may be `null`
    if (s.len > 1 and s[0] == '?') return isTypeText(s[1..]);
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') return isTypeText(u.trim(s[1 .. s.len - 1]));
    return u.isIdent(s) or u.eql(s, "?");
}

/// `name` or `Type name`. Null if `s` is neither (`a.b`, `xs[i]`, ...).
fn splitTypeName(s: []const u8) ?TypeName {
    var k = s.len;
    while (k > 0 and u.isIdentChar(s[k - 1])) k -= 1;
    const name = s[k..];
    if (!u.isIdent(name)) return null;
    const ty = u.trim(s[0..k]);
    if (ty.len == 0) return .{ .ty = null, .name = name };
    const before = s[k - 1];
    if (before != ' ' and before != '\t' and before != ']') return null;
    if (!isTypeText(ty)) return null;
    return .{ .ty = ty, .name = name };
}

/// `[ReturnType] name(Type a, b) {` ... `}`. A function without parameters
/// may leave out the `()`, as in `main {`.
fn parseFn(p: *Parser, t: []const u8, col: u32) ?ast.Fn {
    const line = p.lineNo();
    const head = u.trimRight(t[0 .. t.len - 1]);
    p.i += 1;
    var bad: ?[]const u8 = null;
    var sig = head;
    var params: std.ArrayList(ast.Param) = .empty;
    if (head.len > 0 and head[head.len - 1] == ')') {
        const open = std.mem.indexOfScalar(u8, head, '(') orelse 0;
        sig = u.trimRight(head[0..open]);
        const inner = u.trim(head[open + 1 .. head.len - 1]);
        var parts: std.ArrayList([]const u8) = .empty;
        splitItems(inner, &parts);
        for (parts.items) |ps| {
            if (std.mem.indexOfScalar(u8, ps, ':') != null) {
                p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: the type comes first, as in `int count`", .{ps}));
                continue;
            }
            const nt = splitTypeName(ps) orelse {
                p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: expected `Type name`, or just `name` to take the type from the calls", .{ps}));
                continue;
            };
            const untyped = nt.ty == null or u.eql(nt.ty.?, "?");
            u.append(ast.Param, &params, .{
                .name = nt.name,
                .ty = if (untyped) "?" else nt.ty.?,
                .inferred = untyped,
                .line = line,
                .col = col,
            });
        }
    }
    const nt = splitTypeName(sig);
    if (nt == null) bad = "expected a function: `ReturnType name(Type param, ...) {`, or `name {` when it takes and returns nothing";
    if (bad) |msg| {
        p.diags.err("E001", line, col, msg);
        _ = parseBlock(p, line, "the function", .none);
        return null;
    }
    const name = nt.?.name;
    const body = parseBlock(p, line, u.fmt("`{s}`", .{name}), .none);
    return .{
        .name = name,
        .params = params.toOwnedSlice(u.gpa) catch u.oom(),
        .ret_type = nt.?.ty,
        .body = body,
        .line = line,
        .col = col,
        .end_line = p.base + @as(u32, @intCast(p.i)),
    };
}

/// `extern ReturnType name(Type a, Type b);`: a C function (SPEC.md 4.6).
/// `rest` is the line after `extern`.
fn parseExtern(p: *Parser, rest: []const u8, col: u32) ?ast.Fn {
    const line = p.lineNo();
    const head = u.trimRight(dropSemicolon(rest));
    const open = std.mem.indexOfScalar(u8, head, '(');
    if (open == null or head[head.len - 1] != ')') {
        p.err(col, "expected a C function: `extern ReturnType name(Type param, ...);` (or `extern type Name;`)");
        return null;
    }
    var params: std.ArrayList(ast.Param) = .empty;
    var parts: std.ArrayList([]const u8) = .empty;
    splitItems(u.trim(head[open.? + 1 .. head.len - 1]), &parts);
    for (parts.items) |ps| {
        const nt = splitTypeName(ps);
        if (nt == null or nt.?.ty == null or u.eql(nt.?.ty.?, "?")) {
            p.err(col, u.fmt("bad parameter `{s}`: an `extern` function names every type, as in `int count`", .{ps}));
            continue;
        }
        u.append(ast.Param, &params, .{ .name = nt.?.name, .ty = nt.?.ty.?, .line = line, .col = col });
    }
    const nt = splitTypeName(u.trimRight(head[0..open.?])) orelse {
        p.err(col, "expected a C function: `extern ReturnType name(Type param, ...);`");
        return null;
    };
    return .{
        .name = nt.name,
        .params = params.toOwnedSlice(u.gpa) catch u.oom(),
        .ret_type = nt.ty,
        .body = &.{},
        .line = line,
        .col = col,
        .end_line = line,
        .is_extern = true,
    };
}

/// `Type name [= value] [| description]`: a global variable.
fn parseGlobal(p: *Parser, t: []const u8, col: u32) ?ast.Let {
    var s = t;
    var desc: ?[]const u8 = null;
    if (findBar(s)) |bar| {
        desc = u.trim(s[bar + 1 ..]);
        s = u.trim(s[0..bar]);
    }
    s = dropSemicolon(s);
    var value: ?ast.Expr = null;
    if (findAssign(s)) |eq| {
        const vtext = u.trim(s[eq + 1 ..]);
        // `int days = | text` is the same as `int days | text`
        if (vtext.len > 0) value = parseWholeExpr(p, vtext, p.lineNo(), col + @as(u32, @intCast(eq + 1))) orelse return null;
        s = u.trim(s[0..eq]);
    }
    const nt = splitTypeName(s);
    if (nt == null or nt.?.ty == null) {
        p.err(col, "expected a declaration: `Type name [= value]`, `NAME :: value`, `ReturnType name(...) {`, `struct`, `enum`, `union`, `type`, `import` or `~`");
        return null;
    }
    return .{ .name = nt.?.name, .ty = nt.?.ty.?, .desc = desc, .value = value, .line = p.lineNo(), .col = col };
}

/// `NAME :: value` or `Type NAME :: value`; `at` is where the `::` is.
fn parseConst(p: *Parser, t: []const u8, col: u32, at: usize) ?ast.Const {
    const s = dropSemicolon(t);
    const nt = splitTypeName(u.trim(s[0..at])) orelse {
        p.err(col, "expected `NAME :: value` or `Type NAME :: value`");
        return null;
    };
    const vtext = u.trim(s[at + 2 ..]);
    if (vtext.len == 0) {
        p.err(col, u.fmt("expected a value after `{s} ::`", .{nt.name}));
        return null;
    }
    const value = parseWholeExpr(p, vtext, p.lineNo(), col + @as(u32, @intCast(at + 2))) orelse return null;
    return .{ .name = nt.name, .ty = nt.ty orelse "", .value = value, .line = p.lineNo(), .col = col };
}

/// `~ key value` (a `:` after the key is allowed)
fn parseAttr(p: *Parser, t: []const u8, col: u32) ?ast.Attr {
    const s = dropSemicolon(u.trim(t[1..]));
    var n: usize = 0;
    while (n < s.len and u.isIdentChar(s[n])) n += 1;
    const key = s[0..n];
    if (!u.isIdent(key)) {
        p.err(col, "expected `~ key value`, as in `~ style dark`");
        return null;
    }
    var value = u.trim(s[n..]);
    if (value.len > 0 and value[0] == ':') value = u.trim(value[1..]);
    return .{ .key = key, .value = value, .line = p.lineNo(), .col = col };
}

/// What may follow the closing brace of a block on the same line.
const Tail = enum { none, else_or_unless, unless };

/// Parse statements until the matching `}` line, which is consumed.
fn parseBlock(p: *Parser, open_line: u32, what: []const u8, tail: Tail) []ast.Stmt {
    var list: std.ArrayList(ast.Stmt) = .empty;
    while (p.i < p.lines.len) {
        const raw = p.code[p.i];
        const t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        const line = p.lineNo();
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.eql(t, "}") or u.eql(t, "};")) {
            p.i += 1;
            return list.toOwnedSlice(u.gpa) catch u.oom();
        }
        if (t[0] == '}') {
            const after = u.trim(t[1..]);
            if (u.startsWithWord(after, "else")) {
                p.i += 1;
                if (tail == .else_or_unless) {
                    p.pending_else = after;
                } else {
                    p.diags.err("E001", line, col, "`else` without a matching `if`");
                }
                return list.toOwnedSlice(u.gpa) catch u.oom();
            }
            if (u.startsWithWord(after, "unless")) {
                p.i += 1;
                if (tail != .none) {
                    p.pending_unless = u.trim(after["unless".len..]);
                } else {
                    p.diags.err("E001", line, col, "`unless` goes after the last block of an `if`: `} unless condition`");
                }
                return list.toOwnedSlice(u.gpa) catch u.oom();
            }
        }
        if (u.startsWithWord(t, "else") or u.startsWithWord(t, "unless")) {
            p.err(col, u.fmt("put `{s}` on the same line as the closing brace: `}} {s} ...`", .{ if (t[0] == 'e') "else" else "unless", if (t[0] == 'e') "else" else "unless" }));
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "import") and !u.startsWith(u.trim(t[6..]), "=") and !u.startsWith(u.trim(t[6..]), ":")) {
            p.err(col, "`import` goes at the top level of a file, outside functions");
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "while")) {
            p.i += 1;
            if (parseWhile(p, t[5..], line, col)) |w| u.append(ast.Stmt, &list, .{ .@"while" = w });
            continue;
        }
        if (u.startsWithWord(t, "for")) {
            p.i += 1;
            if (parseFor(p, t[3..], line, col)) |f| u.append(ast.Stmt, &list, .{ .@"for" = f });
            continue;
        }
        if (u.eql(dropSemicolon(t), "break") or u.eql(dropSemicolon(t), "continue")) {
            p.i += 1;
            const j: ast.Jump = .{ .line = line, .col = col };
            u.append(ast.Stmt, &list, if (u.eql(dropSemicolon(t), "break")) .{ .@"break" = j } else .{ .@"continue" = j });
            continue;
        }
        if (u.eql(dropSemicolon(t), "return")) {
            p.i += 1;
            u.append(ast.Stmt, &list, .{ .ret = .{ .value = null, .line = line, .col = col } });
            continue;
        }
        if (u.startsWithWord(t, "if")) {
            p.i += 1;
            if (parseIfTail(p, t[2..], line, col)) |stmt| u.append(ast.Stmt, &list, .{ .@"if" = stmt });
            continue;
        }

        if (isHintLine(t)) {
            p.i += 1;
            if (parseHint(p, t, line, col)) |h| u.append(ast.Stmt, &list, .{ .hint = h });
            continue;
        }

        if (t[0] == '|') {
            var text = dropSemicolon(u.trim(t[1..]));
            var has_block = false;
            p.i += 1;
            if (opensLongProse(text)) {
                const lp = parseLongProse(p, text, line, col);
                text = lp.text;
                has_block = lp.has_block;
            } else if (text.len > 0 and text[text.len - 1] == '{') {
                text = u.trimRight(text[0 .. text.len - 1]);
                has_block = true;
                if (text.len == 0) {
                    parseProse(p, line, &list);
                    continue;
                }
            }
            const children = if (has_block) parseBlock(p, line, "the `|` block", .none) else &[_]ast.Stmt{};
            u.append(ast.Stmt, &list, .{ .intent = .{
                .text = text,
                .line = line,
                .col = col,
                .children = children,
                .has_block = has_block,
            } });
        } else if (u.startsWithWord(t, "explicit")) {
            if (parseExplicit(p, col)) |e| u.append(ast.Stmt, &list, .{ .explicit = e });
        } else if (t[0] == '~') {
            if (parseAttr(p, t, col)) |a| u.append(ast.Stmt, &list, .{ .attr = a });
            p.i += 1;
        } else if (u.startsWithWord(t, "match")) {
            if (parseMatch(p, t, line, col)) |m| u.append(ast.Stmt, &list, .{ .match = m });
        } else if (u.startsWithWord(t, "law")) {
            const text = dropSemicolon(u.trim(t[3..]));
            p.i += 1;
            if (text.len == 0) {
                p.diags.err("E001", line, col, "expected a property after `law`");
                continue;
            }
            var law_expr: ?ast.Expr = null;
            var given: ?ast.Expr = null;
            if (text[0] != '|') {
                const text_col = col + @as(u32, @intCast(std.mem.indexOf(u8, t, text).?));
                var claim_text = text;
                if (findTopWord(text, "given")) |g| {
                    claim_text = u.trimRight(text[0..g]);
                    const given_text = u.trim(text[g + "given".len ..]);
                    if (given_text.len == 0) {
                        p.diags.err("E001", line, text_col + @as(u32, @intCast(g)), "expected a condition after `given`");
                        continue;
                    }
                    given = parseWholeExpr(p, given_text, line, text_col + @as(u32, @intCast(g + 6))) orelse continue;
                }
                law_expr = parseWholeExpr(p, claim_text, line, text_col) orelse continue;
            }
            u.append(ast.Stmt, &list, .{ .law = .{ .text = text, .expr = law_expr, .given = given, .line = line, .col = col } });
        } else {
            if (parseSimple(p, t, line, col)) |s| u.append(ast.Stmt, &list, s);
            p.i += 1;
        }
    }
    p.diags.err("E001", open_line, 1, u.fmt("missing `}}` to close {s}", .{what}));
    return list.toOwnedSlice(u.gpa) catch u.oom();
}

/// A line that is a declaration, an assignment, a call, or a value to return:
///   name := value     Type name = value     name :: value
///   target = value    target += value       target++
///   call(args)        value
fn parseSimple(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Stmt {
    const s = dropSemicolon(t);
    if (s.len == 0) return null;
    if (s[0] == '<') {
        p.diags.err("E001", line, col, "`<` is not used any more: a value alone on a line returns it, and `return` alone returns nothing");
        return null;
    }
    if (u.startsWithWord(s, "var") and s.len > 3 and s[3] == ' ') {
        p.diags.err("E001", line, col, "`var` is not used any more: write `name := value` (yumc sees for itself whether it changes)");
        return null;
    }
    if (u.startsWithWord(s, "return")) {
        p.diags.err("E001", line, col, "`return` stands alone and returns nothing; to return a value, write the value alone on the line");
        return null;
    }
    // x++ and x--
    if (s.len > 2 and (u.endsWith(s, "++") or u.endsWith(s, "--"))) {
        const target = parseWholeExpr(p, u.trimRight(s[0 .. s.len - 2]), line, col) orelse return null;
        if (target.kind != .ident and target.kind != .field and target.kind != .index) {
            p.diags.err("E001", line, col, u.fmt("can't change `{s}`", .{target.text}));
            return null;
        }
        return .{ .assign = .{ .target = target, .op = if (s[s.len - 1] == '+') "+=" else "-=", .value = .{ .kind = .int, .text = "1" }, .line = line, .col = col } };
    }
    if (findTop(s, ":=")) |at| {
        const name = u.trim(s[0..at]);
        const vtext = u.trim(s[at + 2 ..]);
        if (!u.isIdent(name) or u.eql(name, "_") or vtext.len == 0) {
            p.diags.err("E001", line, col, "expected `name := value` (to give the type, write `Type name = value`)");
            return null;
        }
        const value = parseWholeExpr(p, vtext, line, col + @as(u32, @intCast(at + 2))) orelse return null;
        return .{ .bind = .{ .name = name, .ty = null, .value = value, .line = line, .col = col } };
    }
    if (findTop(s, "::")) |at| {
        const nt = splitTypeName(u.trim(s[0..at]));
        const vtext = u.trim(s[at + 2 ..]);
        if (nt == null or u.eql(nt.?.name, "_") or vtext.len == 0) {
            p.diags.err("E001", line, col, "expected `name :: value` or `Type name :: value`");
            return null;
        }
        const value = parseWholeExpr(p, vtext, line, col + @as(u32, @intCast(at + 2))) orelse return null;
        return .{ .bind = .{ .name = nt.?.name, .ty = nt.?.ty, .value = value, .line = line, .col = col, .is_const = true } };
    }
    if (findAssign(s)) |eq| {
        var op: []const u8 = "=";
        var lhs_end = eq;
        if (eq > 0 and std.mem.indexOfScalar(u8, "+-*/%", s[eq - 1]) != null) {
            op = s[eq - 1 .. eq + 1];
            lhs_end = eq - 1;
        }
        const lhs = u.trim(s[0..lhs_end]);
        const vtext = u.trim(s[eq + 1 ..]);
        const vcol = col + @as(u32, @intCast(eq + 1));
        if (lhs.len == 0 or vtext.len == 0) {
            p.diags.err("E001", line, col, "expected `target = value`");
            return null;
        }
        const plain = u.eql(op, "=");
        if (plain and u.eql(lhs, "_")) {
            const value = parseWholeExpr(p, vtext, line, vcol) orelse return null;
            return .{ .bind = .{ .name = "_", .ty = null, .value = value, .line = line, .col = col } };
        }
        // `Type name = value` declares a local with that type
        if (plain and !u.isIdent(lhs)) if (splitTypeName(lhs)) |nt| if (nt.ty) |ty| {
            const value = parseWholeExpr(p, vtext, line, vcol) orelse return null;
            return .{ .bind = .{ .name = nt.name, .ty = ty, .value = value, .line = line, .col = col } };
        };
        const target = parseWholeExpr(p, lhs, line, col) orelse return null;
        if (target.kind != .ident and target.kind != .field and target.kind != .index) {
            p.diags.err("E001", line, col, u.fmt("can't assign to `{s}`", .{lhs}));
            return null;
        }
        const value = parseWholeExpr(p, vtext, line, vcol) orelse return null;
        return .{ .assign = .{ .target = target, .op = op, .value = value, .line = line, .col = col } };
    }
    const e = parseWholeExpr(p, s, line, col) orelse return null;
    if (e.kind == .call) return .{ .call = e.call.?.* };
    // a value alone on a line is returned
    return .{ .ret = .{ .value = e, .line = line, .col = col } };
}

/// `§ text` (or `§ (` ... `)` over several lines): a note to the AI. The line has
/// been consumed.
fn parseHint(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Hint {
    var text = dropSemicolon(u.trim(t[hint_mark.len..]));
    if (opensLongProse(text)) {
        const lp = parseLongProse(p, text, line, col);
        if (lp.has_block) p.diags.err("E001", line, col, "a `§` hint has no block: it is a note, not a step");
        text = lp.text;
    }
    if (text.len == 0) {
        p.diags.err("E011", line, col, "empty `§` hint: write the note after it");
        return null;
    }
    return .{ .text = text, .line = line, .col = col, .text_col = col + 3 };
}

/// A condition: an expression, or `| prose` for the AI to turn into one.
fn parseCond(p: *Parser, text: []const u8, line: u32, col: u32, what: []const u8) ?ast.Cond {
    const t = dropSemicolon(u.trim(text));
    if (t.len == 0) {
        p.diags.err("E001", line, col, u.fmt("expected a condition after `{s}`", .{what}));
        return null;
    }
    if (t[0] == '|') {
        const prose = u.trim(t[1..]);
        if (prose.len == 0) {
            p.diags.err("E011", line, col, "empty `|` condition: say when this should happen");
            return null;
        }
        return .{ .prose = prose };
    }
    const e = parseWholeExpr(p, t, line, col + @as(u32, @intCast(what.len + 1))) orelse return null;
    return .{ .expr = e };
}

/// The rest of an `if` line after the keyword: `cond {`. The line itself has
/// already been consumed. Parses the blocks, any `else if` / `else` chain and
/// a closing `} unless cond`.
fn parseIfTail(p: *Parser, after_if: []const u8, line: u32, col: u32) ?ast.If {
    const rest = dropSemicolon(u.trim(after_if));
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, "an `if` line must end with `{`");
        return null;
    }
    var cond_text = rest[0 .. rest.len - 1];
    // `if name := maybe {`: the value of a `?T`, when it has one
    var bind: ?[]const u8 = null;
    if (std.mem.indexOf(u8, cond_text, ":=")) |at| {
        const name = u.trim(cond_text[0..at]);
        if (u.isIdent(name)) {
            bind = name;
            cond_text = cond_text[at + 2 ..];
            if (u.trim(cond_text).len > 0 and u.trim(cond_text)[0] == '|') {
                p.diags.err("E001", line, col, "`if name := ...` needs a `?T` value written as code, not prose");
                bind = null;
            }
        }
    }
    const cond = parseCond(p, cond_text, line, col, "if");

    const then = parseBlock(p, line, "the `if` block", .else_or_unless);
    var else_body: ?[]const ast.Stmt = null;
    var unless: ?ast.Cond = null;
    if (p.pending_else) |pe| {
        p.pending_else = null;
        const else_line = p.lineNo() - 1;
        const after_else = u.trim(pe["else".len..]);
        if (u.eql(after_else, "{")) {
            else_body = parseBlock(p, else_line, "the `else` block", .unless);
        } else if (u.startsWithWord(after_else, "if")) {
            if (parseIfTail(p, after_else[2..], else_line, col)) |nested| {
                var chained = nested;
                chained.chained = true;
                // an `unless` after the last branch covers the whole chain
                unless = chained.unless;
                chained.unless = null;
                const one = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
                one[0] = .{ .@"if" = chained };
                else_body = one;
            }
        } else {
            p.diags.err("E001", else_line, col, "expected `} else {` or `} else if condition {`");
        }
    }
    if (p.pending_unless) |pu| {
        p.pending_unless = null;
        unless = parseCond(p, pu, p.lineNo() - 1, col, "unless");
    }
    const c = cond orelse return null;
    return .{ .cond = c, .bind = if (c == .expr) bind else null, .then = then, .else_body = else_body, .unless = unless, .line = line, .col = col };
}

/// A `(` that is still open at the end of `text`: the start of one prose line
/// written over several lines.
fn opensLongProse(text: []const u8) bool {
    if (text.len == 0 or text[0] != '(') return false;
    var depth: usize = 0;
    for (text) |ch| {
        if (ch == '(') depth += 1 else if (ch == ')') depth -|= 1;
    }
    return depth > 0;
}

const LongProse = struct { text: []const u8, has_block: bool };

/// The rest of `| (` ... `)`: everything up to the matching `)`, joined into
/// one prose line. The first line has been consumed. `) {` opens a block.
fn parseLongProse(p: *Parser, first: []const u8, open_line: u32, col: u32) LongProse {
    var out: u.Str = .empty;
    var depth: usize = 1;
    var piece = first[1..]; // after the `(`
    while (true) {
        var end: ?usize = null;
        for (piece, 0..) |ch, k| {
            if (ch == '(') {
                depth += 1;
            } else if (ch == ')') {
                depth -= 1;
                if (depth == 0) {
                    end = k;
                    break;
                }
            }
        }
        const part = u.trim(if (end) |e| piece[0..e] else piece);
        if (part.len > 0) {
            if (out.items.len > 0) u.put(&out, " ");
            u.put(&out, part);
        }
        if (end) |e| {
            const after = dropSemicolon(u.trim(piece[e + 1 ..]));
            if (u.eql(after, "{")) return .{ .text = out.items, .has_block = true };
            if (after.len > 0) p.diags.err("E001", p.lineNo() - 1, col, "unexpected text after the closing `)` of a `| (` line");
            return .{ .text = out.items, .has_block = false };
        }
        if (p.i >= p.lines.len) break;
        piece = u.trim(stripComment(p.code[p.i]));
        p.i += 1;
    }
    p.diags.err("E001", open_line, col, "missing `)` to close the `| (` prose line");
    return .{ .text = out.items, .has_block = false };
}


/// `explicit [lang] { raw }`. The raw text may span lines; braces are counted,
/// skipping strings, character literals and `//` comments.
fn parseExplicit(p: *Parser, col: u32) ?ast.Explicit {
    const start_line = p.lineNo();
    const raw_line = p.code[p.i];
    const kw = std.mem.indexOf(u8, raw_line, "explicit").?;
    var k = kw + "explicit".len;
    while (k < raw_line.len and (raw_line[k] == ' ' or raw_line[k] == '\t')) k += 1;
    var lang: ?[]const u8 = null;
    const lang_start = k;
    while (k < raw_line.len and u.isIdentChar(raw_line[k])) k += 1;
    if (k > lang_start) lang = raw_line[lang_start..k];
    while (k < raw_line.len and (raw_line[k] == ' ' or raw_line[k] == '\t')) k += 1;
    if (k >= raw_line.len or raw_line[k] != '{') {
        p.err(col, "expected `{` after `explicit`");
        p.i += 1;
        return null;
    }

    var raw: u.Str = .empty;
    var depth: usize = 1;
    var li = p.i;
    var pos = k + 1;
    while (li < p.lines.len) : ({
        li += 1;
        pos = 0;
    }) {
        const line = p.lines[li];
        var seg_start = pos;
        var quote: u8 = 0;
        while (pos < line.len) : (pos += 1) {
            const ch = line[pos];
            if (quote != 0) {
                if (ch == '\\') {
                    pos += 1;
                } else if (ch == quote) {
                    quote = 0;
                }
                continue;
            }
            if (ch == '"' or ch == '\'') {
                quote = ch;
            } else if (ch == '/' and pos + 1 < line.len and line[pos + 1] == '/') {
                break; // rest of the line is a comment
            } else if (ch == '{') {
                depth += 1;
            } else if (ch == '}') {
                depth -= 1;
                if (depth == 0) {
                    u.put(&raw, line[seg_start..pos]);
                    const after = dropSemicolon(u.trim(line[pos + 1 ..]));
                    if (after.len > 0) {
                        p.diags.err("E001", p.base + @as(u32, @intCast(li + 1)), @intCast(pos + 2), "unexpected text after the closing `}` of `explicit`");
                    }
                    p.i = li + 1;
                    return .{ .lang = lang, .raw = raw.toOwnedSlice(u.gpa) catch u.oom(), .line = start_line, .col = col };
                }
            }
        }
        u.put(&raw, line[seg_start..]);
        u.put(&raw, "\n");
        seg_start = 0;
    }
    p.diags.err("E001", start_line, col, "missing `}` to close `explicit`");
    p.i = p.lines.len;
    return null;
}

/// Index of keyword `word` in `s`, outside strings and parentheses.
fn findTopWord(s: []const u8, word: []const u8) ?usize {
    var depth: usize = 0;
    var in_str = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        if (in_str) {
            if (ch == '\\') i += 1 else if (ch == '"') in_str = false;
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '(' => depth += 1,
            ')' => depth -|= 1,
            else => if (depth == 0 and u.startsWithWord(s[i..], word) and (i == 0 or !u.isIdentChar(s[i - 1]))) return i,
        }
    }
    return null;
}

// ---- expressions ------------------------------------------------------------

const ExprParser = struct {
    s: []const u8,
    pos: usize = 0,
    line: u32,
    col: u32,
    failed: ?[]const u8 = null,
    failed_code: []const u8 = "E001",

    fn skipSpace(e: *ExprParser) void {
        while (e.pos < e.s.len and (e.s[e.pos] == ' ' or e.s[e.pos] == '\t')) e.pos += 1;
    }

    fn fail(e: *ExprParser, msg: []const u8) ?ast.Expr {
        if (e.failed == null) e.failed = msg;
        return null;
    }

    // Precedence, lowest first: => (implies), or, and, comparison, ^, &, << >>,
    // + -, * / %, unary (not, -). `||`, `&&` and `!` are `or`, `and` and `not`.
    const cmp_level = 4;
    const levels = [_][]const []const u8{
        &.{"=>"},
        &.{"orelse"},
        &.{ "or", "||" },
        &.{ "and", "&&" },
        &.{ "==", "!=", "<=", ">=", "<", ">" },
        &.{"^"},
        &.{"&"},
        &.{ "<<", ">>" },
        &.{ "+", "-" },
        &.{ "*", "/", "%" },
    };

    fn expr(e: *ExprParser) ?ast.Expr {
        return e.binary(0);
    }

    fn matchOp(e: *ExprParser, level: usize) ?[]const u8 {
        const rest = e.s[e.pos..];
        for (levels[level]) |op| {
            if (!u.startsWith(rest, op)) continue;
            if (u.isIdentStart(op[0]) and rest.len > op.len and u.isIdentChar(rest[op.len])) continue;
            // `&` is not the start of `&&`
            if (u.eql(op, "&") and rest.len > 1 and rest[1] == '&') continue;
            return op;
        }
        return null;
    }

    const OpClass = enum { bit, arith, cmp, logic, orelse_, implies };

    fn opClass(op: []const u8) OpClass {
        if (u.eql(op, "&") or u.eql(op, "^") or u.eql(op, "<<") or u.eql(op, ">>")) return .bit;
        if (u.eql(op, "+") or u.eql(op, "-") or u.eql(op, "*") or u.eql(op, "/") or u.eql(op, "%")) return .arith;
        if (u.eql(op, "orelse")) return .orelse_;
        if (u.eql(op, "=>")) return .implies;
        if (u.eql(op, "and") or u.eql(op, "or")) return .logic;
        return .cmp;
    }

    /// Partial operator precedence, as in Zig: arithmetic (`* / %` over `+ -`),
    /// comparisons and `and` over `or` keep their usual order, but a few mixes
    /// have no order worth remembering, and need parentheses to say what is meant:
    /// bit operators (`& ^ << >>`) with a different operator other than `and` and `or`
    /// (`a & b == c`, `1 << n - 1`), and `orelse` with any other operator
    /// (`x orelse y == z`). The same operator repeated is fine (`a & b & c`).
    fn ambiguous(outer: []const u8, inner: ast.Expr) bool {
        if (inner.kind != .binary or inner.grouped or u.eql(outer, inner.op)) return false;
        const a = opClass(outer);
        const b = opClass(inner.op);
        if (a == .orelse_ or b == .orelse_) return true;
        if (a == .bit or b == .bit) {
            const other = if (a == .bit) b else a;
            return other == .bit or other == .arith or other == .cmp;
        }
        return false;
    }

    fn node(e: *ExprParser, kind: ast.ExprKind, op: []const u8, lhs: ast.Expr, rhs: ?ast.Expr, start: usize) ast.Expr {
        const l = u.gpa.create(ast.Expr) catch u.oom();
        l.* = lhs;
        var r: ?*ast.Expr = null;
        if (rhs) |rv| {
            r = u.gpa.create(ast.Expr) catch u.oom();
            r.?.* = rv;
        }
        return .{ .kind = kind, .text = u.trim(e.s[start..e.pos]), .op = op, .lhs = l, .rhs = r };
    }

    fn binary(e: *ExprParser, level: usize) ?ast.Expr {
        if (level == levels.len) return e.unary();
        e.skipSpace();
        const start = e.pos;
        var left = e.binary(level + 1) orelse return null;
        while (true) {
            e.skipSpace();
            const written = e.matchOp(level) orelse break;
            e.pos += written.len;
            const op = if (u.eql(written, "&&")) "and" else if (u.eql(written, "||")) "or" else written;
            const right = e.binary(level + 1) orelse return null;
            if (ambiguous(op, left) or ambiguous(op, right)) {
                const other = if (ambiguous(op, left)) left.op else right.op;
                e.failed_code = "E037";
                return e.fail(u.fmt("ambiguous operator precedence between `{s}` and `{s}`: use parentheses to say which goes first", .{ other, op }));
            }
            left = e.node(.binary, op, left, right, start);
            if (level == cmp_level) {
                e.skipSpace();
                if (e.matchOp(cmp_level) != null) return e.fail("comparisons can't be chained; combine them with `and`");
                break;
            }
        }
        return left;
    }

    fn unary(e: *ExprParser) ?ast.Expr {
        e.skipSpace();
        const start = e.pos;
        const rest = e.s[e.pos..];
        if (u.startsWithWord(rest, "not")) {
            e.pos += 3;
            const operand = e.unary() orelse return null;
            return e.node(.unary, "not", operand, null, start);
        }
        if (rest.len > 1 and rest[0] == '!' and rest[1] != '=') {
            e.pos += 1;
            const operand = e.unary() orelse return null;
            return e.node(.unary, "not", operand, null, start);
        }
        if (rest.len > 1 and rest[0] == '-' and !std.ascii.isDigit(rest[1])) {
            e.pos += 1;
            const operand = e.unary() orelse return null;
            return e.node(.unary, "-", operand, null, start);
        }
        return e.primary();
    }

    /// An atom followed by `.field`, `.variant(args)` postfixes.
    fn primary(e: *ExprParser) ?ast.Expr {
        e.skipSpace();
        const start = e.pos;
        var base = e.atom() orelse return null;
        while (e.pos < e.s.len) {
            if (e.s[e.pos] == '[') {
                e.pos += 1;
                const idx = e.expr() orelse return null;
                e.skipSpace();
                if (e.pos >= e.s.len or e.s[e.pos] != ']') return e.fail("missing `]`");
                e.pos += 1;
                const lhs = u.gpa.create(ast.Expr) catch u.oom();
                lhs.* = base;
                const rhs = u.gpa.create(ast.Expr) catch u.oom();
                rhs.* = idx;
                base = .{ .kind = .index, .text = e.s[start..e.pos], .lhs = lhs, .rhs = rhs };
                continue;
            }
            if (!(e.pos + 1 < e.s.len and e.s[e.pos] == '.' and u.isIdentStart(e.s[e.pos + 1]))) break;
            e.pos += 1;
            const fstart = e.pos;
            while (e.pos < e.s.len and u.isIdentChar(e.s[e.pos])) e.pos += 1;
            const name = e.s[fstart..e.pos];
            if (e.pos < e.s.len and e.s[e.pos] == '(') {
                // `Type.variant(args)`: a call whose name is the dotted path
                const args = e.argList() orelse return null;
                const call = u.gpa.create(ast.Call) catch u.oom();
                call.* = .{ .name = e.s[start..fstart + name.len], .args = args, .line = e.line, .col = e.col + @as(u32, @intCast(start)) };
                base = .{ .kind = .call, .text = e.s[start..e.pos], .call = call };
                continue;
            }
            const lhs = u.gpa.create(ast.Expr) catch u.oom();
            lhs.* = base;
            base = .{ .kind = .field, .text = e.s[start..e.pos], .op = name, .lhs = lhs };
        }
        return base;
    }

    /// `(a, b, ...)` starting at `(`.
    fn argList(e: *ExprParser) ?[]ast.Expr {
        e.pos += 1;
        var args: std.ArrayList(ast.Expr) = .empty;
        e.skipSpace();
        if (e.pos < e.s.len and e.s[e.pos] == ')') {
            e.pos += 1;
            return args.items;
        }
        while (true) {
            const a = e.expr() orelse return null;
            u.append(ast.Expr, &args, a);
            e.skipSpace();
            if (e.pos >= e.s.len) {
                _ = e.fail("missing `)` in call");
                return null;
            }
            if (e.s[e.pos] == ',') {
                e.pos += 1;
                continue;
            }
            if (e.s[e.pos] == ')') {
                e.pos += 1;
                return args.items;
            }
            _ = e.fail("expected `,` or `)` in call");
            return null;
        }
    }

    /// `Name{ a: 1, b: 2 }` starting at `{`.
    fn structLit(e: *ExprParser, name: []const u8, start: usize) ?ast.Expr {
        e.pos += 1;
        var fields: std.ArrayList(ast.FieldInit) = .empty;
        while (true) {
            e.skipSpace();
            if (e.pos >= e.s.len) return e.fail(u.fmt("missing `}}` in `{s}{{ ... }}`", .{name}));
            if (e.s[e.pos] == '}') {
                e.pos += 1;
                break;
            }
            const fstart = e.pos;
            while (e.pos < e.s.len and u.isIdentChar(e.s[e.pos])) e.pos += 1;
            const fname = e.s[fstart..e.pos];
            if (fname.len == 0) return e.fail(u.fmt("expected `field: value` in `{s}{{ ... }}`", .{name}));
            e.skipSpace();
            if (e.pos >= e.s.len or e.s[e.pos] != ':') return e.fail(u.fmt("expected `:` after `{s}`", .{fname}));
            e.pos += 1;
            const v = e.expr() orelse return null;
            u.append(ast.FieldInit, &fields, .{ .name = fname, .value = v });
            e.skipSpace();
            if (e.pos < e.s.len and e.s[e.pos] == ',') e.pos += 1;
        }
        return .{ .kind = .struct_lit, .text = e.s[start..e.pos], .op = name, .fields = fields.items };
    }

    fn atom(e: *ExprParser) ?ast.Expr {
        e.skipSpace();
        if (e.pos >= e.s.len) return e.fail("expected a value");
        const start = e.pos;
        const ch = e.s[e.pos];
        if (ch == '[') {
            e.pos += 1;
            var items: std.ArrayList(ast.Expr) = .empty;
            while (true) {
                e.skipSpace();
                if (e.pos >= e.s.len) return e.fail("missing `]`");
                if (e.s[e.pos] == ']') {
                    e.pos += 1;
                    break;
                }
                const it = e.expr() orelse return null;
                u.append(ast.Expr, &items, it);
                e.skipSpace();
                if (e.pos < e.s.len and e.s[e.pos] == ',') e.pos += 1;
            }
            return .{ .kind = .list, .text = e.s[start..e.pos], .items = items.items };
        }
        if (ch == '(') {
            e.pos += 1;
            var inner = e.expr() orelse return null;
            e.skipSpace();
            if (e.pos >= e.s.len or e.s[e.pos] != ')') return e.fail("missing `)`");
            e.pos += 1;
            inner.text = e.s[start..e.pos];
            inner.grouped = true;
            return inner;
        }
        if (ch == '"') {
            e.pos += 1;
            while (e.pos < e.s.len and e.s[e.pos] != '"') : (e.pos += 1) {
                if (e.s[e.pos] == '\\') e.pos += 1;
            }
            if (e.pos >= e.s.len) return e.fail("unterminated string");
            e.pos += 1;
            return .{ .kind = .string, .text = e.s[start..e.pos] };
        }
        if (std.ascii.isDigit(ch) or (ch == '-' and e.pos + 1 < e.s.len and std.ascii.isDigit(e.s[e.pos + 1]))) {
            e.pos += 1;
            var is_float = false;
            while (e.pos < e.s.len and (std.ascii.isDigit(e.s[e.pos]) or e.s[e.pos] == '.' or e.s[e.pos] == '_')) : (e.pos += 1) {
                if (e.s[e.pos] == '.') is_float = true;
            }
            return .{ .kind = if (is_float) .float else .int, .text = e.s[start..e.pos] };
        }
        if (u.isIdentStart(ch)) {
            while (e.pos < e.s.len and u.isIdentChar(e.s[e.pos])) e.pos += 1;
            const name = e.s[start..e.pos];
            const after_name = e.pos;
            if (e.pos < e.s.len and e.s[e.pos] == '{') return e.structLit(name, start);
            e.skipSpace();
            if (e.pos < e.s.len and e.s[e.pos] == '(') {
                e.pos += 1;
                var args: std.ArrayList(ast.Expr) = .empty;
                e.skipSpace();
                if (e.pos < e.s.len and e.s[e.pos] == ')') {
                    e.pos += 1;
                } else {
                    while (true) {
                        const a = e.expr() orelse return null;
                        u.append(ast.Expr, &args, a);
                        e.skipSpace();
                        if (e.pos >= e.s.len) return e.fail("missing `)` in call");
                        if (e.s[e.pos] == ',') {
                            e.pos += 1;
                            continue;
                        }
                        if (e.s[e.pos] == ')') {
                            e.pos += 1;
                            break;
                        }
                        return e.fail("expected `,` or `)` in call");
                    }
                }
                const call = u.gpa.create(ast.Call) catch u.oom();
                call.* = .{
                    .name = name,
                    .args = args.toOwnedSlice(u.gpa) catch u.oom(),
                    .line = e.line,
                    .col = e.col + @as(u32, @intCast(start)),
                };
                return .{ .kind = .call, .text = e.s[start..e.pos], .call = call };
            }
            e.pos = after_name;
            if (u.eql(name, "true") or u.eql(name, "false")) return .{ .kind = .boolean, .text = name };
            if (u.eql(name, "null")) return .{ .kind = .null_lit, .text = name };
            return .{ .kind = .ident, .text = name };
        }
        return e.fail(u.fmt("unexpected `{c}`", .{ch}));
    }
};

/// Where an assignment hides in text that must be an expression, or null.
/// Conditions and values only compare, so assigning inside one (`if x = 3`,
/// `if x := 3`, `while i += 1`, `if n++ > 2`) is an error: `==` compares.
fn findAssignmentIn(s: []const u8) ?usize {
    var in_str = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str) {
            if (c == '\\') i += 1 else if (c == '"') in_str = false;
            continue;
        }
        if (c == '"') {
            in_str = true;
            continue;
        }
        if (c == '`') {
            i = std.mem.indexOfScalarPos(u8, s, i + 1, '`') orelse s.len;
            continue;
        }
        const next: u8 = if (i + 1 < s.len) s[i + 1] else 0;
        const prev: u8 = if (i > 0) s[i - 1] else 0;
        // a lone `=` (not `==`, `<=`, `>=`, `!=`, `=>`)
        if (c == '=' and next != '=' and next != '>' and std.mem.indexOfScalar(u8, "=<>!:+-*/%&|^", prev) == null) return i;
        if ((c == ':' and (next == '=' or next == ':'))) return i;
        if (next == '=' and std.mem.indexOfScalar(u8, "+-*/%&^", c) != null) return i;
        if (c == '<' and next == '<' and i + 2 < s.len and s[i + 2] == '=') return i;
        if (c == '>' and next == '>' and i + 2 < s.len and s[i + 2] == '=') return i;
        // `n++` and `n--` (but not `a - -b`)
        if ((c == '+' or c == '-') and next == c) {
            var k = i + 2;
            while (k < s.len and s[k] == ' ') k += 1;
            const after: u8 = if (k < s.len) s[k] else 0;
            if (after == 0 or after == ')' or after == ',' or after == ']' or after == '{' or std.mem.indexOfScalar(u8, "<>=!&|^*/%", after) != null) return i;
        }
    }
    return null;
}

/// Parse `s` as one expression that must use up the whole string.
fn parseWholeExpr(p: *Parser, text: []const u8, line: u32, col: u32) ?ast.Expr {
    if (findAssignmentIn(text)) |at| {
        p.diags.err("E036", line, col + @as(u32, @intCast(at)), "can't assign here: a condition or value only compares. Use `==` to compare, and put an assignment on a line of its own");
        return null;
    }
    const s = text;
    var e: ExprParser = .{ .s = s, .line = line, .col = col };
    const result = e.expr();
    if (result) |r| {
        e.skipSpace();
        if (e.pos == s.len) return r;
        p.diags.err("E001", line, col + @as(u32, @intCast(e.pos)), u.fmt("unexpected `{s}` after the expression; for plain language use `|`", .{s[e.pos..]}));
        return null;
    }
    p.diags.err(e.failed_code, line, col + @as(u32, @intCast(e.pos)), e.failed orelse "bad expression");
    return null;
}

test "parse the syntax" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const src =
        \\int days | how long it took
        \\MAX :: 3;
        \\struct Rect { int w, int h = 2 }
        \\bool f(str text, n) {
        \\    explicit {
        \\        text = "{"; /* kept */
        \\    }
        \\    | print text // comment
        \\    § the text is short
        \\    count := n /* gone */ +
        \\        1;
        \\    count++;
        \\    for n {
        \\        days += count;
        \\    }
        \\    true;
        \\}
        \\main {
        \\    ~ style 3D // mood
        \\    | loop {
        \\        _ = f("x",
        \\              2);
        \\    }
        \\    | (
        \\        draw a flower
        \\        (a small one)
        \\    )
        \\    if days > MAX && !(days == 9) {
        \\        return;
        \\    } else {
        \\        [int] xs = [1, 2];
        \\    } unless | it is night
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parse("t.yum", src, &d);
    const T = std.testing;
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    try T.expectEqual(@as(usize, 2), file.fns.len);
    try T.expectEqualStrings("days", file.lets[0].name);
    try T.expectEqualStrings("how long it took", file.lets[0].desc.?);
    try T.expectEqualStrings("MAX", file.consts[0].name);
    try T.expectEqualStrings("int", file.types[0].fields[1].ty.?);
    const f = file.fns[0];
    try T.expectEqualStrings("bool", f.ret_type.?);
    try T.expect(f.params[1].inferred and !f.params[0].inferred);
    try T.expect(std.mem.indexOf(u8, f.body[0].explicit.raw, "text = \"{\"; /* kept */") != null);
    try T.expectEqualStrings("print text", f.body[1].intent.text);
    try T.expectEqualStrings("the text is short", f.body[2].hint.text);
    try T.expectEqualStrings("count", f.body[3].bind.name);
    try T.expect(std.mem.indexOf(u8, f.body[3].bind.value.text, "gone") == null);
    try T.expectEqualStrings("+=", f.body[4].assign.op);
    try T.expectEqualStrings("_", f.body[5].@"for".name);
    try T.expectEqualStrings("true", f.body[6].ret.value.?.text);
    const m = file.fns[1];
    try T.expect(m.ret_type == null);
    try T.expectEqualStrings("3D", m.body[0].attr.value);
    try T.expect(m.body[1].intent.children[0].bind.isDiscard());
    try T.expectEqual(@as(u32, 21), m.body[1].intent.children[0].bind.line);
    try T.expectEqualStrings("draw a flower (a small one)", m.body[2].intent.text);
    const cond = m.body[3].@"if";
    try T.expectEqualStrings("and", cond.cond.expr.op);
    try T.expect(cond.then[0].ret.value == null);
    try T.expectEqualStrings("[int]", cond.else_body.?[0].bind.ty.?);
    try T.expectEqualStrings("it is night", cond.unless.?.prose);

    // a statement without its `;` is an error that names the line
    var d2: ast.Diags = .{};
    _ = parse("t.yum", "main {\n    x := 1\n    y := 2;\n}\n", &d2);
    try T.expectEqual(@as(usize, 1), d2.list.items.len);
    try T.expectEqualStrings("E034", d2.list.items[0].code);
    try T.expectEqual(@as(u32, 2), d2.list.items[0].line);
}

/// Inside `| { ... }` every line is a `|` line without the bar. `text {`
/// opens a nested prose block, `(` ... `)` is one prose line written over
/// several lines; `~ key value` and `explicit {` still work. The lines become
/// ordinary intents in `list`, so the result is the same as writing `|` in
/// front of each line.
fn parseProse(p: *Parser, open_line: u32, list: *std.ArrayList(ast.Stmt)) void {
    while (p.i < p.lines.len) {
        const raw = p.code[p.i];
        const t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        const line = p.lineNo();
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.eql(t, "}") or u.eql(t, "};")) {
            p.i += 1;
            return;
        }
        if (t[0] == '~') {
            if (parseAttr(p, t, col)) |a| u.append(ast.Stmt, list, .{ .attr = a });
            p.i += 1;
            continue;
        }
        if (isHintLine(t)) {
            p.i += 1;
            if (parseHint(p, t, line, col)) |h| u.append(ast.Stmt, list, .{ .hint = h });
            continue;
        }
        if (u.startsWithWord(t, "explicit") and t[t.len - 1] == '{') {
            if (parseExplicit(p, col)) |e| u.append(ast.Stmt, list, .{ .explicit = e });
            continue;
        }
        var text = dropSemicolon(t);
        var text_col = col;
        if (text.len > 0 and text[0] == '|') {
            text = u.trim(text[1..]);
            text_col = col + 2;
        }
        var has_block = false;
        var long = false;
        p.i += 1;
        if (opensLongProse(text)) {
            const lp = parseLongProse(p, text, line, col);
            text = lp.text;
            has_block = lp.has_block;
            long = true;
        } else if (text.len > 0 and text[text.len - 1] == '{') {
            text = u.trimRight(text[0 .. text.len - 1]);
            has_block = true;
        }
        var children: std.ArrayList(ast.Stmt) = .empty;
        if (has_block) parseProse(p, line, &children);
        if (text.len == 0) {
            // a bare `{` inside prose: just a group
            for (children.items) |ch| u.append(ast.Stmt, list, ch);
            continue;
        }
        u.append(ast.Stmt, list, .{ .intent = .{
            .text = text,
            .line = line,
            .col = col,
            .text_col = if (long) col else text_col,
            .children = children.items,
            .has_block = has_block,
        } });
    }
    p.diags.err("E001", open_line, 1, "missing `}` to close the `| {` prose block");
}

// ---- declarations and assignments -------------------------------------------------

/// Index of `ch` outside strings, parentheses, brackets and braces.
fn findTopChar(s: []const u8, ch: u8) ?usize {
    var depth: usize = 0;
    var in_str = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str) {
            if (c == '\\') i += 1 else if (c == '"') in_str = false;
            continue;
        }
        if (c == ch and depth == 0) return i;
        switch (c) {
            '"' => in_str = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            '`' => {
                i = std.mem.indexOfScalarPos(u8, s, i + 1, '`') orelse s.len;
            },
            else => if (c == ch and depth == 0) return i,
        }
    }
    return null;
}

/// Index of a top-level assignment `=` (not `==`, `<=`, `>=`, `!=`, `=>`).
/// Compound operators (`+=`) return the index of their `=`.
fn findAssign(s: []const u8) ?usize {
    var from: usize = 0;
    while (from < s.len) {
        const rel = findTopChar(s[from..], '=') orelse return null;
        const i = from + rel;
        const next: u8 = if (i + 1 < s.len) s[i + 1] else 0;
        const prev: u8 = if (i > 0) s[i - 1] else 0;
        if (next == '=' or next == '>') {
            from = i + 2;
            continue;
        }
        if (prev == '=' or prev == '<' or prev == '>' or prev == '!' or prev == ':') {
            from = i + 1;
            continue;
        }
        return i;
    }
    return null;
}

/// Index of the `|` that starts a description (`int hp = 3 | text`), not the
/// `||` operator.
fn findBar(s: []const u8) ?usize {
    var from: usize = 0;
    while (from < s.len) {
        const rel = findTopChar(s[from..], '|') orelse return null;
        const i = from + rel;
        if (i + 1 < s.len and s[i + 1] == '|') {
            from = i + 2;
            continue;
        }
        return i;
    }
    return null;
}

/// Index of `needle` (`:=`, `::`) outside strings, parentheses, brackets and braces.
fn findTop(s: []const u8, needle: []const u8) ?usize {
    var depth: usize = 0;
    var in_str = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (in_str) {
            if (c == '\\') i += 1 else if (c == '"') in_str = false;
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => if (depth == 0 and u.startsWith(s[i..], needle)) return i,
        }
    }
    return null;
}

/// Split one line of a type body into items at top-level commas.
fn splitItems(s: []const u8, out: *std.ArrayList([]const u8)) void {
    var rest = s;
    while (true) {
        const comma = findTopChar(rest, ',') orelse {
            const t = u.trim(rest);
            if (t.len > 0) u.append([]const u8, out, t);
            return;
        };
        const t = u.trim(rest[0..comma]);
        if (t.len > 0) u.append([]const u8, out, t);
        rest = rest[comma + 1 ..];
    }
}

/// `struct Name { ... }`, `enum Name { a, b }`, `union Name { ... }`, on one
/// line or several. Items are separated by commas or new lines:
///   struct field    Type name [= default] [| description]
///   enum value      name [| description]
///   union variant   name  or  Type name   [| description]
fn parseTypeDecl(p: *Parser, t: []const u8, col: u32) ?ast.TypeDecl {
    const line = p.lineNo();
    const kind: ast.TypeKind = if (u.startsWithWord(t, "struct")) .@"struct" else if (u.startsWithWord(t, "enum")) .@"enum" else .@"union";
    const kw = @tagName(kind);
    var s = u.trim(t[kw.len..]);
    var n: usize = 0;
    while (n < s.len and u.isIdentChar(s[n])) n += 1;
    const name = s[0..n];
    s = u.trim(s[n..]);
    if (name.len == 0 or s.len == 0 or s[0] != '{') {
        p.err(col, u.fmt("expected `{s} Name {{`", .{kw}));
        p.i += 1;
        return null;
    }
    // gather (line, text) items until the closing brace
    const Item = struct { line: u32, col: u32, text: []const u8 };
    var items: std.ArrayList(Item) = .empty;
    var body = s[1..];
    var closed = false;
    while (true) {
        const close = findTopChar(body, '}');
        const part = if (close) |c| body[0..c] else body;
        var parts: std.ArrayList([]const u8) = .empty;
        splitItems(part, &parts);
        for (parts.items) |it| u.append(Item, &items, .{ .line = p.lineNo(), .col = col, .text = it });
        p.i += 1;
        if (close != null) {
            closed = true;
            break;
        }
        if (p.i >= p.lines.len) break;
        body = u.trim(stripComment(p.code[p.i]));
    }
    if (!closed) {
        p.diags.err("E001", line, col, u.fmt("missing `}}` to close `{s} {s}`", .{ kw, name }));
        return null;
    }
    var fields: std.ArrayList(ast.Field) = .empty;
    for (items.items) |it| {
        var text = it.text;
        var f: ast.Field = .{ .name = "", .line = it.line, .col = it.col };
        if (findBar(text)) |bar| {
            f.desc = u.trim(text[bar + 1 ..]);
            text = u.trim(text[0..bar]);
        }
        if (findAssign(text)) |eq| {
            if (kind != .@"struct") {
                p.diags.err("E001", it.line, it.col, "only struct fields can have default values");
                continue;
            }
            f.default = parseWholeExpr(p, u.trim(text[eq + 1 ..]), it.line, it.col) orelse continue;
            text = u.trim(text[0..eq]);
        }
        if (std.mem.indexOfScalar(u8, text, ':') != null) {
            p.diags.err("E001", it.line, it.col, u.fmt("`{s}`: the type comes first, as in `int hp`", .{text}));
            continue;
        }
        const nt = splitTypeName(text) orelse {
            p.diags.err("E001", it.line, it.col, u.fmt("expected {s}, got `{s}`", .{ if (kind == .@"enum") "a name" else "`Type name`", text }));
            continue;
        };
        f.name = nt.name;
        f.ty = nt.ty;
        if (kind == .@"enum" and nt.ty != null) {
            p.diags.err("E001", it.line, it.col, u.fmt("enum values have no type: write just `{s}`", .{f.name}));
            continue;
        }
        if (kind == .@"struct" and nt.ty == null) {
            p.diags.err("E001", it.line, it.col, u.fmt("struct field `{s}` needs a type: `Type {s}`", .{ f.name, f.name }));
            continue;
        }
        u.append(ast.Field, &fields, f);
    }
    return .{ .kind = kind, .name = name, .fields = fields.items, .line = line, .col = col };
}

/// `match value {` ... cases ... `}`; the `match` line is current.
fn parseMatch(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Match {
    const rest = dropSemicolon(u.trim(t[5..]));
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.err(col, "expected `match value {`");
        p.i += 1;
        return null;
    }
    const vtext = u.trimRight(rest[0 .. rest.len - 1]);
    p.i += 1;
    const value = parseWholeExpr(p, vtext, line, col + 6) orelse return null;
    var cases: std.ArrayList(ast.Case) = .empty;
    while (p.i < p.lines.len) {
        const raw = p.code[p.i];
        const ct = u.trim(stripComment(raw));
        const ccol = firstCol(raw);
        const cline = p.lineNo();
        if (ct.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.eql(ct, "}")) {
            p.i += 1;
            return .{ .value = value, .cases = cases.items, .line = line, .col = col };
        }
        if (ct[ct.len - 1] != '{') {
            p.diags.err("E001", cline, ccol, "expected a case: `variant {`, `variant(name) {` or `else {`");
            p.i += 1;
            continue;
        }
        const head = u.trimRight(ct[0 .. ct.len - 1]);
        var name = head;
        var bind: ?[]const u8 = null;
        if (std.mem.indexOfScalar(u8, head, '(')) |open| {
            name = u.trim(head[0..open]);
            const close = std.mem.lastIndexOfScalar(u8, head, ')') orelse open;
            bind = u.trim(head[open + 1 .. @max(close, open + 1)]);
            if (!u.isIdent(bind.?)) {
                p.diags.err("E001", cline, ccol, u.fmt("expected a name in `{s}(name)`", .{name}));
                bind = null;
            }
        }
        if (!u.isIdent(name)) {
            p.diags.err("E001", cline, ccol, u.fmt("expected a variant name, got `{s}`", .{name}));
        }
        p.i += 1;
        const body = parseBlock(p, cline, u.fmt("the `{s}` case", .{name}), .none);
        u.append(ast.Case, &cases, .{ .name = name, .bind = bind, .body = body, .line = cline, .col = ccol });
    }
    p.diags.err("E001", line, col, "missing `}` to close the `match`");
    return null;
}

/// `type Name | description`: a type the AI defines (a library handle, say).
fn parseOpaque(p: *Parser, t: []const u8, col: u32) ?ast.TypeDecl {
    var s = dropSemicolon(u.trim(t[4..]));
    var desc: ?[]const u8 = null;
    if (findTopChar(s, '|')) |bar| {
        desc = u.trim(s[bar + 1 ..]);
        s = u.trim(s[0..bar]);
    }
    if (!u.isIdent(s)) {
        p.err(col, "expected `type Name | what it is`");
        return null;
    }
    return .{ .kind = .@"opaque", .name = s, .fields = &.{}, .desc = desc, .line = p.lineNo(), .col = col };
}

/// The rest of a `while` line: `cond {`. The line has been consumed.
fn parseWhile(p: *Parser, after: []const u8, line: u32, col: u32) ?ast.While {
    const rest = dropSemicolon(u.trim(after));
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, "a `while` line must end with `{`");
        return null;
    }
    var cond_text = u.trimRight(rest[0 .. rest.len - 1]);
    var bind: ?[]const u8 = null;
    if (std.mem.indexOf(u8, cond_text, ":=")) |at| {
        const name = u.trim(cond_text[0..at]);
        const value = u.trim(cond_text[at + 2 ..]);
        if (u.isIdent(name) and value.len > 0 and value[0] != '|') {
            bind = name;
            cond_text = value;
        }
    }
    var cond: ?ast.Cond = null;
    if (cond_text.len == 0) {
        // `while {` is `while true {`: loop until `break` or `return`
        cond = .{ .expr = .{ .kind = .boolean, .text = "true" } };
    } else if (cond_text[0] == '|') {
        const prose = u.trim(cond_text[1..]);
        if (prose.len == 0) p.diags.err("E011", line, col, "empty `|` condition: say how long to loop") else cond = .{ .prose = prose };
    } else if (parseWholeExpr(p, cond_text, line, col + 6)) |e| cond = .{ .expr = e };
    const body = parseBlock(p, line, "the `while` block", .none);
    return .{ .cond = cond orelse return null, .bind = bind, .body = body, .line = line, .col = col };
}

/// Index of a top-level `..` (a range), outside strings and brackets.
fn findRange(s: []const u8) ?usize {
    var from: usize = 0;
    while (from < s.len) {
        const rel = findTopChar(s[from..], '.') orelse return null;
        const i = from + rel;
        if (i + 1 < s.len and s[i + 1] == '.') return i;
        from = i + 1;
    }
    return null;
}

/// The rest of a `for` line: `n {` (repeat n times), `x in list {`,
/// `i in n {` (0..n) or `i in lo..hi {`.
fn parseFor(p: *Parser, after: []const u8, line: u32, col: u32) ?ast.For {
    const rest = dropSemicolon(u.trim(after));
    const bad = "expected `for n {`, `for name in list {` or `for i in 0..10 {`";
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, bad);
        return null;
    }
    const head = u.trimRight(rest[0 .. rest.len - 1]);
    var n: usize = 0;
    while (n < head.len and u.isIdentChar(head[n])) n += 1;
    const after_name = u.trim(head[n..]);
    var name: []const u8 = "_";
    var iter_text = head;
    var iter_col = col + 4;
    var counted = true; // `for n {`
    if (n > 0 and u.startsWithWord(after_name, "in")) {
        name = head[0..n];
        iter_text = u.trim(after_name[2..]);
        iter_col = col + @as(u32, @intCast(4 + n + 4));
        counted = false;
    }
    if (iter_text.len == 0) {
        p.diags.err("E001", line, col, bad);
        _ = parseBlock(p, line, "the `for` block", .none);
        return null;
    }
    var iter: ?ast.Expr = null;
    var end: ?ast.Expr = null;
    if (findRange(iter_text)) |dots| {
        iter = parseWholeExpr(p, u.trim(iter_text[0..dots]), line, iter_col);
        end = parseWholeExpr(p, u.trim(iter_text[dots + 2 ..]), line, iter_col);
        if (end == null) iter = null;
    } else if (counted) {
        // `for n {` is `for _ in 0..n {`
        end = parseWholeExpr(p, iter_text, line, iter_col);
        if (end != null) iter = .{ .kind = .int, .text = "0" };
    } else iter = parseWholeExpr(p, iter_text, line, iter_col);
    const body = parseBlock(p, line, "the `for` block", .none);
    return .{ .name = name, .iter = iter orelse return null, .range_end = end, .body = body, .line = line, .col = col };
}

/// `import "path/file.yum"` or `import name` (the file `name.yum` next to this one).
fn parseImport(p: *Parser, t: []const u8, col: u32) ?ast.Import {
    const rest = dropSemicolon(u.trim(t["import".len..]));
    const bad = "expected `import abc.yum`, `import \"lib/abc.yum\"` or `import abc`";
    if (rest.len == 0) {
        p.err(col, bad);
        return null;
    }
    if (rest[0] == '"') {
        if (rest.len < 3 or rest[rest.len - 1] != '"' or std.mem.indexOfScalar(u8, rest[1 .. rest.len - 1], '"') != null) {
            p.err(col, bad);
            return null;
        }
        const path = rest[1 .. rest.len - 1];
        if (!u.endsWith(path, ".yum")) {
            p.err(col, u.fmt("`{s}` is not a .yum file; only Yum files can be imported (use `deps` in .yumconfig for libraries)", .{path}));
            return null;
        }
        return .{ .path = path, .line = p.lineNo(), .col = col };
    }
    // `import abc.yum` (a path without quotes) or `import abc` (the same as `abc.yum`)
    for (rest) |ch| if (!u.isIdentChar(ch) and ch != '.' and ch != '/' and ch != '-') {
        p.err(col, bad);
        return null;
    };
    if (u.endsWith(rest, ".yum")) return .{ .path = rest, .line = p.lineNo(), .col = col };
    if (std.mem.indexOfScalar(u8, rest, '.') != null) {
        p.err(col, u.fmt("`{s}` is not a .yum file; only Yum files can be imported (use `deps` in .yumconfig for libraries)", .{rest}));
        return null;
    }
    return .{ .path = u.fmt("{s}.yum", .{rest}), .line = p.lineNo(), .col = col };
}

test "no assignment in conditions, ambiguous precedence, import paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const file = parse("t.yum", "import abc.yum\nimport \"lib/x.yum\"\nimport mathx\nmain {\n    xs := [1];\n    if xs.len == 1 && \"a = b\" == \"a = b\" {\n        print(xs.len);\n    }\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    try T.expectEqualStrings("abc.yum", file.imports[0].path);
    try T.expectEqualStrings("lib/x.yum", file.imports[1].path);
    try T.expectEqualStrings("mathx.yum", file.imports[2].path);

    // assigning where a value is expected is an error, and `=` is not a comparison
    for ([_][]const u8{ "if x = 3 {", "if n += 1 {", "while n++ > 2 {", "if n == 3 and n *= 2 {", "if n == 1 && n :: 2 {" }) |head| {
        var d2: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("main {{\n    n := 1;\n    {s}\n        print(n);\n    }}\n}}\n", .{head}), &d2);
        try T.expectEqual(@as(usize, 1), d2.list.items.len);
        try T.expectEqualStrings("E036", d2.list.items[0].code);
    }
    // a negative number after `-` is not `--`
    var d3: ast.Diags = .{};
    _ = parse("t.yum", "main {\n    n := 1;\n    if n - -1 == 2 {\n        print(n);\n    }\n}\n", &d3);
    try T.expectEqual(@as(usize, 0), d3.list.items.len);

    // partial precedence: these mixes need parentheses
    for ([_][]const u8{ "a & b == c", "1 << n - 1", "a ^ b + c", "x orelse y == z", "x orelse y + 1", "a orelse b and c", "a << 1 & m", "-a & b == 0" }) |bad| {
        var d4: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("main {{\n    n := {s};\n}}\n", .{bad}), &d4);
        try T.expectEqual(@as(usize, 1), d4.list.items.len);
        try T.expectEqualStrings("E037", d4.list.items[0].code);
    }
    // ... and these don't
    for ([_][]const u8{ "(a & b) == c", "a & (b == c)", "(1 << n) - 1", "a & b & c", "a + b * c - d % e", "a < b && c or d", "x orelse y orelse z", "(x orelse y) == z", "x orelse (y + 1)", "a & b", "a << 2" }) |good| {
        var d5: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("main {{\n    n := {s};\n}}\n", .{good}), &d5);
        try T.expectEqual(@as(usize, 0), d5.list.items.len);
    }
}

test "optional types and orelse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const check = @import("check.zig");
    const emit = @import("emit.zig");

    var d: ast.Diags = .{};
    const file = parse("t.yum", "?int find([int] xs, int want) {\n    for i in 0..xs.len {\n        if xs[i] == want {\n            i;\n        }\n    }\n    null;\n}\n\nmain {\n    xs := [4, 8];\n    ?int none = null;\n    print(find(xs, 8) orelse -1);\n    if none == null {\n        print(none orelse find(xs, 4) orelse 0);\n    }\n}\n", &d);
    check.resolve(file, .{}, &d);
    check.check(file, .{}, &d);
    for (d.list.items) |it| std.debug.print("{s} {s}\n", .{ it.code, it.msg });
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    const c = emit.compileFn(file, file.fns[1], &.{});
    try T.expect(std.mem.indexOf(u8, c.skeleton, "var none: ?i64 = null;") != null or std.mem.indexOf(u8, c.skeleton, "const none: ?i64 = null;") != null);
    try T.expect(std.mem.indexOf(u8, c.skeleton, "(none orelse (find(xs, 4) orelse 0))") != null or std.mem.indexOf(u8, c.skeleton, "((none orelse find(xs, 4)) orelse 0)") != null);

    // misuse
    const bad = [_]struct { src: []const u8, code: []const u8 }{
        .{ .src = "n orelse 1", .code = "E038" },
        .{ .src = "x + 1", .code = "E014" },
        .{ .src = "x == 3", .code = "E014" },
        .{ .src = "x orelse 1 == 2", .code = "E037" },
        .{ .src = "maybe() orelse \"a\"", .code = "E014" },
    };
    for (bad) |b| {
        var d2: ast.Diags = .{};
        const f2 = parse("t.yum", u.fmt("?int maybe() {{\n    null;\n}}\n\nmain {{\n    ?int x = maybe();\n    n := 1;\n    print({s});\n}}\n", .{b.src}), &d2);
        check.resolve(f2, .{}, &d2);
        check.check(f2, .{}, &d2);
        var found = false;
        for (d2.list.items) |it| if (u.eql(it.code, b.code)) {
            found = true;
        };
        try T.expect(found);
    }
}

test "if name := maybe" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    var d: ast.Diags = .{};
    const file = parse("t.yum", "main {\n    if n := to_int(\"4\") {\n        print(n);\n    } else if \":=\" == \"x\" {\n        print(1);\n    }\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    const first = file.fns[0].body[0].@"if";
    try T.expectEqualStrings("n", first.bind.?);
    try T.expectEqualStrings("to_int", first.cond.expr.call.?.name);
    // a `:=` inside a string is not a binding
    try T.expect(first.else_body.?[0].@"if".bind == null);
}
