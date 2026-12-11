//! Line-oriented recursive-descent parser for Yum (SPEC.md sections 2-5).
//! Statements end at the end of a line, so the parser walks lines and only
//! drops to character level for expressions and `explicit` blocks.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const members = @import("members.zig");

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
    /// A block whose `}` sat further left than its opening line, so the `}`
    /// probably belongs to an outer block: named when that outer block turns
    /// out to have no `}`.
    suspect: ?Suspect = null,
    /// How many `match` cases are open: in one, `name {` is the next case,
    /// not a function.
    match_depth: u32 = 0,

    const Suspect = struct { open_line: u32, col: u32, what: []const u8, close_line: u32 };

    fn lineNo(p: *Parser) u32 {
        return p.base + @as(u32, @intCast(p.i + 1));
    }

    fn err(p: *Parser, col: u32, msg: []const u8) void {
        p.diags.err("E001", p.lineNo(), col, msg);
    }

    /// The code of line number `line`, without its comment.
    fn codeAt(p: *Parser, line: u32) []const u8 {
        const k = line - p.base - 1;
        return if (k < p.code.len) stripComment(p.code[k]) else "";
    }

    /// Column of the last `{` on line number `line`: the one a block opens with.
    fn braceCol(p: *Parser, line: u32) u32 {
        const s = p.codeAt(line);
        return if (std.mem.lastIndexOfScalar(u8, s, '{')) |b| @intCast(b + 1) else firstCol(s);
    }

    /// Remember a block closed by a `}` further left than the line that opened it.
    fn closedAt(p: *Parser, open_line: u32, what: []const u8, close_line: u32) void {
        if (p.suspect != null) return;
        if (firstCol(p.codeAt(close_line)) < firstCol(p.codeAt(open_line)))
            p.suspect = .{ .open_line = open_line, .col = p.braceCol(open_line), .what = what, .close_line = close_line };
    }

    /// E049: the `{` on `open_line` never gets its `}`. `stop` is the line
    /// where the block can't go on (null at the end of the file).
    fn unclosed(p: *Parser, open_line: u32, what: []const u8, stop: ?Stop) void {
        var notes: [2]ast.Note = undefined;
        var n: usize = 0;
        if (p.suspect) |s| if (s.open_line > open_line) {
            notes[n] = .{ .line = s.open_line, .col = s.col, .msg = u.fmt(
                "maybe it is {s} here that is missing its `}}`: the `}}` on line {d} that closes it is indented less than it, as if it closed an outer block",
                .{ s.what, s.close_line - p.base },
            ) };
            n += 1;
            p.suspect = null;
        };
        const guessed = n > 0;
        if (stop) |st| {
            const msg = if (guessed)
                u.fmt("{s} is still open here, where {s} starts", .{ what, st.kind })
            else
                u.fmt("add the `}}` before this line, which starts {s}", .{st.kind});
            notes[n] = .{ .line = st.line, .col = st.col, .msg = msg };
            n += 1;
        }
        const msg = if (stop != null)
            u.fmt("{s} is missing its closing `}}`", .{what})
        else
            u.fmt("{s} is missing its closing `}}`: the file ends while it is still open", .{what});
        p.diags.errNotes("E049", open_line, p.braceCol(open_line), msg, notes[0..n]);
    }
};

/// Where an unclosed block was cut short: the line, and what starts there.
const Stop = struct { line: u32, col: u32, kind: []const u8 };

/// What a line starts when it can only be at the top level of a file (a
/// function, `struct`, ...), or null. Inside a block or a type body such a
/// line means the block before it was never closed. With `typed_only`, a
/// function counts only with a return type (`int f() {`), not as `name {`.
fn topLevelStart(t: []const u8, typed_only: bool) ?[]const u8 {
    if (u.startsWithWord(t, "priv")) return topLevelStart(u.trim(t["priv".len..]), typed_only) orelse "a `priv` declaration";
    if (u.startsWithWord(t, "struct")) return "a `struct`";
    if (u.startsWithWord(t, "enum")) return "an `enum`";
    if (u.startsWithWord(t, "union")) return "a `union`";
    if (isClassHead(t)) return "a `class`";
    if (u.startsWithWord(t, "extern")) return "an `extern` declaration";
    // `[ReturnType] name[(params)] {`
    if (t.len < 2 or t[t.len - 1] != '{') return null;
    if (isKeywordLine(t, &.{ "if", "else", "unless", "while", "for", "match", "explicit", "law", "return", "defer" })) return null;
    const head = u.trimRight(t[0 .. t.len - 1]);
    if (head.len == 0 or findAssign(head) != null or findTop(head, ":=") != null or findTop(head, "::") != null) return null;
    var sig = head;
    if (head[head.len - 1] == ')') sig = u.trimRight(head[0 .. std.mem.indexOfScalar(u8, head, '(') orelse return null]);
    const nt = splitTypeName(sig) orelse return null;
    if (typed_only and nt.ty == null) return null;
    return "a function";
}

/// A line that can't be a field, value or variant of a `struct`, `enum` or
/// `union`, so the type before it is missing its `}`.
fn leavesTypeBody(t: []const u8) bool {
    return t.len > 0 and (t[t.len - 1] == '{' or topLevelStart(t, false) != null);
}

/// `class Name {` (or `class Name { int a, int b }` on one line). Only then
/// is `class` a keyword: a struct field or a local may be called `class`.
fn isClassHead(t: []const u8) bool {
    if (!u.startsWithWord(t, "class")) return false;
    const rest = u.trim(t["class".len..]);
    var n: usize = 0;
    while (n < rest.len and u.isIdentChar(rest[n])) n += 1;
    if (n == 0 or !u.isIdentStart(rest[0])) return false;
    const after = u.trim(rest[n..]);
    return after.len > 0 and after[0] == '{';
}

/// The lines of `code` that are fields of a `class` body (not its methods):
/// like the fields of a struct, they end with their line, without `;`.
fn classFieldLines(code: []const []const u8) []bool {
    const out = u.gpa.alloc(bool, code.len) catch u.oom();
    @memset(out, false);
    var li: usize = 0;
    while (li < code.len) : (li += 1) {
        const t = u.trim(stripComment(code[li]));
        if (!isClassHead(dropPriv(t))) continue;
        var depth: i32 = balanceOf(t).brace;
        while (depth > 0 and li + 1 < code.len) {
            li += 1;
            const s = u.trim(stripComment(code[li]));
            if (s.len == 0) continue;
            if (depth == 1) {
                // a type or a class starting here: this class was never closed (parseClass says so)
                // (`priv int secret` and `priv LIMIT :: 3` are members of the class)
                if (s[0] != '}' and s[s.len - 1] != '{' and topLevelStart(dropPriv(s), false) != null) {
                    li -= 1;
                    break;
                }
                if (s[0] != '}' and s[s.len - 1] != '{') {
                    out[li] = true;
                    continue;
                }
            }
            depth += balanceOf(s).brace;
        }
    }
    return out;
}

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

/// The code of a line with its `'single quoted'` strings written as "double
/// quoted" ones, and the quote a string is still open with at the end of the
/// line (0 if none). A `'` opens a string only where a value can start (not
/// in `don't`); `//` comments and prose after `|` are copied as they are.
fn quoteLine(line: []const u8) struct { text: []const u8, open: u8 } {
    var out: u.Str = .empty;
    var quote: u8 = 0;
    var k: usize = 0;
    while (k < line.len) : (k += 1) {
        const ch = line[k];
        switch (quote) {
            0 => {
                if ((ch == '/' and k + 1 < line.len and line[k + 1] == '/' and (k == 0 or line[k - 1] == ' ' or line[k - 1] == '\t')) or ch == '|') {
                    u.put(&out, line[k..]);
                    break;
                }
                if (ch == '"') {
                    quote = '"';
                } else if (ch == '\'' and (k == 0 or !u.isIdentChar(line[k - 1]))) {
                    quote = '\'';
                    u.put(&out, "\"");
                    continue;
                }
                u.put(&out, line[k .. k + 1]);
            },
            '"' => {
                if (ch == '\\' and k + 1 < line.len) {
                    u.put(&out, line[k .. k + 2]);
                    k += 1;
                    continue;
                }
                if (ch == '"') quote = 0;
                u.put(&out, line[k .. k + 1]);
            },
            else => {
                if (ch == '\\' and k + 1 < line.len) {
                    // `\'` is a plain `'` in a "string"
                    u.put(&out, if (line[k + 1] == '\'') "'" else line[k .. k + 2]);
                    k += 1;
                } else if (ch == '"') {
                    u.put(&out, "\\\"");
                } else if (ch == '\'') {
                    quote = 0;
                    u.put(&out, "\"");
                } else u.put(&out, line[k .. k + 1]);
            },
        }
    }
    return .{ .text = out.items, .open = quote };
}

/// Strings in code, before anything else reads it: `'text'` is "text", and
/// a string left open at the end of a line goes on over the next lines (each
/// line break is a `\n` in it). The lines it takes are joined onto its first
/// line and left empty, so line numbers stay right. Prose, attributes and
/// `explicit` code are left alone.
fn normalizeStrings(lines: []const []const u8) [][]const u8 {
    const out = u.gpa.alloc([]const u8, lines.len) catch u.oom();
    var prose_depth: usize = 0;
    var li: usize = 0;
    while (li < lines.len) : (li += 1) {
        const line = lines[li];
        out[li] = line;
        const t = u.trim(line);
        if (explicitOpen(line)) |open| {
            const end = explicitEnd(lines, li, open) orelse RawEnd{ .line = lines.len - 1, .pos = 0 };
            while (li <= end.line) : (li += 1) out[li] = lines[li];
            li -= 1;
            continue;
        }
        if (prose_depth > 0) {
            if (u.eql(t, "}") or u.eql(t, "};")) {
                prose_depth -= 1;
            } else if (t.len > 0 and t[t.len - 1] == '{') prose_depth += 1;
            continue;
        }
        if (t.len == 0 or t[0] == '~' or t[0] == '@' or isHintLine(t)) continue;
        if (t[0] == '|') {
            const rest = u.trim(t[1..]);
            if (u.eql(rest, "{")) {
                prose_depth = 1;
            } else if (opensLongProse(rest)) {
                var depth = balanceOf(rest).paren;
                while (depth > 0 and li + 1 < lines.len) {
                    li += 1;
                    out[li] = lines[li];
                    depth += balanceOf(u.trim(stripComment(lines[li]))).paren;
                }
            }
            continue;
        }
        const first = li;
        var q = quoteLine(line);
        if (q.open != 0) {
            // a string over several lines: up to the line that closes it (none: left as it is)
            var acc: []const u8 = line;
            var j = li + 1;
            while (j < lines.len) : (j += 1) {
                acc = u.fmt("{s}\\n{s}", .{ acc, lines[j] });
                const qq = quoteLine(acc);
                if (qq.open == 0) {
                    q = qq;
                    for (lines[li + 1 .. j + 1], li + 1..) |_, k| out[k] = "";
                    li = j;
                    break;
                }
            }
        }
        out[first] = q.text;
    }
    return out;
}

/// The code of these lines as the parser reads it, for showing to the AI:
/// no `//` or `/* */` comments (they are never sent to it), strings as
/// "double quoted" ones. Line numbers stay the same: a string over several
/// lines is on its first line, as `\n`, and the lines it took are empty.
pub fn codeView(lines: []const []const u8) [][]const u8 {
    const out = normalizeStrings(blankBlockComments(lines));
    for (out) |*l| l.* = u.trimRight(stripComment(l.*));
    return out;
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
    return b.paren == 0 and b.brace == 1 and !opensValue(s);
}

/// `me := Hero{`, `h.pos = {`, `<- Hero{`: the `{` at the end opens a struct
/// literal or a record that goes on over the next lines, not a block.
fn opensValue(s: []const u8) bool {
    if (u.startsWith(s, "<-")) return true;
    if (s[0] == '}' or s[0] == '|' or isKeywordLine(s, &.{ "if", "while", "for", "match", "defer", "else" })) return false;
    var depth: i32 = 0;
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
            '(', '[' => depth += 1,
            ')', ']' => depth -= 1,
            '=' => {
                if (depth != 0) continue;
                // `==`, `!=`, `<=`, `>=` and `=>` compare; the rest assign or bind
                const next_eq = k + 1 < s.len and (s[k + 1] == '=' or s[k + 1] == '>');
                const prev_cmp = k > 0 and (s[k - 1] == '=' or s[k - 1] == '!' or s[k - 1] == '<' or s[k - 1] == '>');
                if (!next_eq and !prev_cmp) return true;
            },
            ':' => if (depth == 0 and k + 1 < s.len and s[k + 1] == ':') return true,
            else => {},
        }
    }
    return false;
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
    if (isSilentImport(t)) return true;
    // any `import` line (old forms like `import abc: abc.yum` and a `priv import`
    // included) ends with its line
    const d = dropPriv(t);
    if (u.startsWithWord(d, "import")) {
        const r = u.trim(d["import".len..]);
        return r.len == 0 or !(r[0] == '=' or u.startsWith(r, ":=") or u.startsWith(r, "::"));
    }
    if (!u.startsWithWord(t, "type")) return false;
    const rest = u.trim(t["type".len..]);
    if (rest.len == 0) return true;
    if (!(u.isIdentStart(rest[0]) or rest[0] == '"')) return false;
    return std.mem.indexOfAny(u8, rest, "=(:;") == null;
}

/// `silent import abc.yum`: an older way to write `import abc.yum`.
fn isSilentImport(t: []const u8) bool {
    return u.startsWithWord(t, "silent") and u.startsWithWord(u.trim(t["silent".len..]), "import");
}

/// A `:` that starts a declaration's body, not `::` or `:=`.
fn isLoneColon(s: []const u8) bool {
    return s.len > 0 and s[0] == ':' and !(s.len > 1 and (s[1] == ':' or s[1] == '='));
}

/// `import NAME PATH` (`import cave cave.yum`, used as `cave.depth`) or
/// `import PATH` (the names are used as they are). The path is the rest of
/// the line; a path of a nameless import that has spaces is quoted
/// (`import "my lib/abc.yum"`). Null if `t` is neither, or is written the old
/// way (`import abc: abc.yum`, `import: abc.yum`).
const ImportHead = struct { name: ?[]const u8, path: []const u8 };
fn importHead(t: []const u8) ?ImportHead {
    if (!u.startsWithWord(t, "import")) return null;
    const rest = u.trim(t["import".len..]);
    if (rest.len == 0 or rest[0] == ':' or rest[0] == '=') return null;
    if (rest[0] == '"') return .{ .name = null, .path = rest };
    var k: usize = 0;
    while (k < rest.len and u.isIdentChar(rest[k])) k += 1;
    const after = u.trim(rest[k..]);
    // `import abc.yum`, `import lib/abc.yum`: one path, no name
    if (k < rest.len and rest[k] != ' ' and rest[k] != '\t') {
        if (std.mem.indexOfAny(u8, rest, " \t") != null) return null;
        return .{ .name = null, .path = rest };
    }
    if (!u.isIdentStart(rest[0]) or after.len == 0 or after[0] == ':') return null;
    return .{ .name = rest[0..k], .path = after };
}

/// The line without a leading `priv`.
fn dropPriv(t: []const u8) []const u8 {
    return if (u.startsWithWord(t, "priv")) u.trim(t["priv".len..]) else t;
}

/// Is `t` the start of a new statement (so the unfinished one before it is
/// missing its `;`) rather than a continuation of the same statement?
fn startsNewStatement(buf: []const u8, t: []const u8) bool {
    if (buf.len == 0 or t.len == 0) return false;
    const b = balanceOf(buf);
    if (b.paren != 0 or b.brace != 0) return false;
    if (u.startsWith(t, "<-")) return true;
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
    if (t[0] == '}' or t[0] == '|' or t[0] == '@' or t[0] == '~' or isHintLine(t)) return true;
    return isKeywordLine(dropPriv(t), &.{ "struct", "enum", "union", "explicit" }) or isClassHead(dropPriv(t)) or isDeclLine(t);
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
    var buf_last: usize = 0;
    var buf_indent: []const u8 = "";
    var prose_depth: usize = 0;
    const class_field = classFieldLines(code);

    var li: usize = 0;
    while (li < code.len) : (li += 1) {
        const raw = code[li];
        const t = u.trim(stripComment(raw));
        out[li] = "";

        if (gathering) {
            if (t.len == 0) continue;
            // a `}` closes a literal the statement opened (`me := Hero{` ... `};`)
            const closes_value = t[0] == '}' and balanceOf(buf.items).brace > 0;
            if (closes_value or (!isBoundary(t) and !startsNewStatement(buf.items, t))) {
                u.put(&buf, " ");
                u.put(&buf, t);
                buf_last = li;
                if (isComplete(buf.items)) {
                    out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
                    gathering = false;
                }
                continue;
            }
            // the statement before this line never got its `;`
            missingSemicolon(code, diags, base, buf_line, buf_last);
            out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
            gathering = false;
        }

        if (t.len == 0) {
            out[li] = raw;
            continue;
        }
        // the head and the fields of a `class` end with their line, as a struct's do
        if (class_field[li] or isClassHead(dropPriv(t))) {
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
        if (t[0] == '|' or t[0] == '@' or isHintLine(t)) {
            out[li] = raw;
            const rest = u.trim(if (t[0] == '|' or t[0] == '@') t[1..] else t[hint_mark.len..]);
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
        if (t[0] == '~' or t[0] == '}' or isDeclLine(t) or isKeywordLine(t, &.{ "else", "unless" }) or
            (u.startsWithWord(t, "law") and u.startsWith(u.trim(t[3..]), "|")))
        {
            out[li] = raw;
            continue;
        }
        if (isKeywordLine(dropPriv(t), &.{ "struct", "enum", "union" })) {
            // the body is read line by line, up to the closing brace
            out[li] = raw;
            var depth = balanceOf(t).brace;
            while (depth > 0 and li + 1 < code.len) {
                // a function or type starts: this body was never closed (parseTypeDecl says so)
                if (leavesTypeBody(u.trim(stripComment(code[li + 1])))) break;
                li += 1;
                out[li] = code[li];
                depth += balanceOf(u.trim(stripComment(code[li]))).brace;
            }
            continue;
        }
        // a description (`int x = 3 | text`) ends the statement, and so do `<-`, `X` and `U`
        if (findBar(t) != null or isHeader(t) or isBareJump(t) or isOneLineIf(t)) {
            out[li] = raw;
            continue;
        }
        // an ordinary statement: gather lines up to its `;`
        buf = .empty;
        u.put(&buf, t);
        buf_line = li;
        buf_last = li;
        buf_indent = raw[0 .. firstCol(raw) - 1];
        if (isComplete(buf.items)) {
            out[li] = raw;
        } else gathering = true;
    }
    if (gathering) {
        missingSemicolon(code, diags, base, buf_line, buf_last);
        out[buf_line] = u.fmt("{s}{s}", .{ buf_indent, buf.items });
    }
    return out;
}

/// E034, with the caret just after the statement's last character, where
/// the `;` goes. The statement runs from line index `first` to `last`.
fn missingSemicolon(code: []const []const u8, diags: *ast.Diags, base: u32, first: usize, last: usize) void {
    const end = u.trimRight(stripComment(code[last]));
    const line = base + @as(u32, @intCast(last + 1));
    const col: u32 = @intCast(end.len + 1);
    const msg = "missing `;` at the end of this statement";
    if (first == last) return diags.err("E034", line, col, msg);
    const start: ast.Note = .{ .line = base + @as(u32, @intCast(first + 1)), .col = firstCol(code[first]), .msg = "the statement starts here" };
    diags.errNotes("E034", line, col, msg, &.{start});
}

pub fn parse(path: []const u8, source: []const u8, diags: *ast.Diags) ast.File {
    return parseAt(path, source, 0, diags);
}

/// Parse one file of a project whose lines are numbered from `base + 1`.
pub fn parseAt(path: []const u8, source: []const u8, base: u32, diags: *ast.Diags) ast.File {
    const all_lines = u.splitLines(source);
    ast.records = .empty;
    var p: Parser = .{ .lines = all_lines, .code = joinStatements(normalizeStrings(blankBlockComments(all_lines)), diags, base), .diags = diags, .base = base };
    var imports: std.ArrayList(ast.Import) = .empty;
    var fns: std.ArrayList(ast.Fn) = .empty;
    var lets: std.ArrayList(ast.Let) = .empty;
    var attrs: std.ArrayList(ast.Attr) = .empty;
    var types: std.ArrayList(ast.TypeDecl) = .empty;
    var consts: std.ArrayList(ast.Const) = .empty;
    var fills: std.ArrayList(ast.Intent) = .empty;

    // declarations from this index on came from a `priv` line
    var priv_from: ?[4]usize = null;
    while (p.i < p.lines.len) {
        if (priv_from) |m| {
            markPriv(fns.items[m[0]..], lets.items[m[1]..], types.items[m[2]..], consts.items[m[3]..]);
            priv_from = null;
        }
        const raw = p.code[p.i];
        var t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "priv")) {
            // `priv int helper() {`, `priv LIMIT :: 10;`: only this file may use it
            t = u.trim(t["priv".len..]);
            if (t.len == 0 or u.startsWithWord(t, "import") or u.startsWithWord(t, "priv") or t[0] == '~' or u.startsWithWord(t, "main")) {
                p.err(col, "`priv` goes before a function, type, constant or global, as in `priv int helper() {`");
                p.i += 1;
                continue;
            }
            priv_from = .{ fns.items.len, lets.items.len, types.items.len, consts.items.len };
        }
        if (u.startsWithWord(t, "import")) {
            if (parseImport(&p, t, col)) |im| u.append(ast.Import, &imports, im);
            p.i += 1;
            continue;
        }
        if (isSilentImport(t)) {
            const old_path = u.trim(u.trim(t["silent".len..])["import".len..]);
            p.err(col, u.fmt("write a silent import as `import {s}`", .{old_path}));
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
        if (isClassHead(t)) {
            if (parseClass(&p, t, col, &fns, &consts)) |td| u.append(ast.TypeDecl, &types, td);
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
        if (t[0] == '@') {
            // declarations (functions, types, ...) for the AI to write as Yum code
            const line = p.lineNo();
            p.i += 1;
            if (parseFill(&p, t, line, col)) |f| u.append(ast.Intent, &fills, f);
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

    if (priv_from) |m| markPriv(fns.items[m[0]..], lets.items[m[1]..], types.items[m[2]..], consts.items[m[3]..]);

    // inside a method, `hp` is `self.hp` and `LIMIT` the class's constant (members.zig)
    // the records the code made (`{ 23, name: "x" }`) are types of this file
    for (ast.records.items) |r| u.append(ast.TypeDecl, &types, r);
    ast.records = .empty;
    members.desugar(fns.items, types.items, consts.items, diags);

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
        .fills = fills.items,
    };
}

/// Mark the declarations of a `priv` line.
fn markPriv(fs: []ast.Fn, ls: []ast.Let, ts: []ast.TypeDecl, ks: []ast.Const) void {
    for (fs) |*x| x.is_priv = true;
    for (ls) |*x| x.is_priv = true;
    for (ts) |*x| x.is_priv = true;
    for (ks) |*x| x.is_priv = true;
}

/// Keywords of the syntax before v0.2, with what to write now.
fn oldTopLevel(t: []const u8) ?[]const u8 {
    if (u.startsWithWord(t, "fn")) return "`fn` is not used any more: write `ReturnType name(Type param) {`, or `name(Type param) {` when nothing is returned";
    if (u.startsWithWord(t, "let")) return "`let` is not used any more: write `Type name = value`";
    if (u.startsWithWord(t, "const")) return "`const` is not used any more: write `NAME :: value`";
    return null;
}

const TypeName = struct { ty: ?[]const u8, name: []const u8 };

/// A type as it is written: a name, `shapes.Point` (a type from the file
/// imported as `shapes`), `?`, `[T]` or `!T`.
fn isTypeText(t: []const u8) bool {
    var s = t;
    if (s.len > 0 and s[0] == '!') s = s[1..];
    // `*T`: a pointer to a T
    if (s.len > 1 and s[0] == '*') return isTypeText(s[1..]);
    // `?T`: a value that may be `null`
    if (s.len > 1 and s[0] == '?') return isTypeText(s[1..]);
    if (s.len >= 2 and s[0] == '[' and s[s.len - 1] == ']') return isTypeText(u.trim(s[1 .. s.len - 1]));
    if (std.mem.indexOfScalar(u8, s, '.')) |dot| return u.isIdent(s[0..dot]) and u.isIdent(s[dot + 1 ..]);
    return u.isIdent(s) or u.eql(s, "?");
}

/// `name` or `Type name`. Null if `s` is neither (`a.b`, `xs[i]`, ...).
fn splitTypeName(s: []const u8) ?TypeName {
    var k = s.len;
    while (k > 0 and u.isIdentChar(s[k - 1])) k -= 1;
    const name = s[k..];
    if (!u.isIdent(name)) return null;
    var ty = u.trim(s[0..k]);
    if (ty.len == 0) return .{ .ty = null, .name = name };
    const before = s[k - 1];
    if (before != ' ' and before != '\t' and before != ']' and before != '*') return null;
    // `int *hp` and `int* hp` are the pointer type `*int`
    var stars: usize = 0;
    while (ty.len > 0 and ty[ty.len - 1] == '*') : (stars += 1) ty = u.trimRight(ty[0 .. ty.len - 1]);
    if (ty.len == 0) return null;
    for (0..stars) |_| ty = u.fmt("*{s}", .{ty});
    if (!isTypeText(ty)) return null;
    return .{ .ty = ty, .name = name };
}

/// `[ReturnType] name(Type a, b) {` ... `}`. A function without parameters
/// may leave out the `()`, as in `main {`.
fn parseFn(p: *Parser, t: []const u8, col: u32) ?ast.Fn {
    const line = p.lineNo();
    const head = u.trimRight(t[0 .. t.len - 1]);
    p.i += 1;
    p.suspect = null;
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
            const prm = parseParam(p, ps, line, col) orelse continue;
            if (prm.default == null and params.items.len > 0 and params.items[params.items.len - 1].default != null) {
                p.diags.err("E001", line, col, u.fmt("parameter `{s}` has no default, but one before it does: the parameters with defaults go last, so a call can leave them out", .{prm.name}));
            }
            u.append(ast.Param, &params, prm);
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
    const body = parseBlock(p, line, u.fmt("the function `{s}`", .{name}), .none);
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

/// One parameter of a function:
///   `int x`        the function's own copy, which it may change
///   `int x::`      a constant: the function can't change it
///   `int x := 2`   may change, and a call may leave it out (then it is 2)
///   `int x :: 2`   a constant, and a call may leave it out
/// Without a type (`x`, `x::`, `x := 2`) the type comes from the default,
/// or else from the calls.
fn parseParam(p: *Parser, text: []const u8, line: u32, col: u32) ?ast.Param {
    var s = u.trim(text);
    var is_const = false;
    var default: ?ast.Expr = null;
    if (findTop(s, "::")) |at| {
        is_const = true;
        const v = u.trim(s[at + 2 ..]);
        if (v.len > 0) default = parseWholeExpr(p, v, line, col) orelse return null;
        s = u.trimRight(s[0..at]);
    } else if (findTop(s, ":=")) |at| {
        const v = u.trim(s[at + 2 ..]);
        if (v.len == 0) {
            p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: a value goes after `:=`, as in `{s} 2` (or drop the `:=`)", .{ text, text }));
            return null;
        }
        default = parseWholeExpr(p, v, line, col) orelse return null;
        s = u.trimRight(s[0..at]);
    } else if (findAssign(s)) |eq| {
        const name = u.trim(s[0..eq]);
        const v = u.trim(s[eq + 1 ..]);
        p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: a default is written `{s} := {s}` (may change) or `{s} :: {s}` (constant)", .{ text, name, v, name, v }));
        return null;
    }
    if (std.mem.indexOfScalar(u8, s, ':') != null) {
        p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: the type comes first, as in `int count`", .{text}));
        return null;
    }
    const nt = splitTypeName(s) orelse {
        p.diags.err("E001", line, col, u.fmt("bad parameter `{s}`: expected `Type name`, or just `name` to take the type from the calls", .{text}));
        return null;
    };
    const untyped = nt.ty == null or u.eql(nt.ty.?, "?");
    return .{
        .name = nt.name,
        .ty = if (untyped) "?" else nt.ty.?,
        .inferred = untyped,
        .line = line,
        .col = col,
        .is_const = is_const,
        .default = default,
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
    // an `@` line right above code takes that code (ast.Intent.this_end): where it is in `list`
    var this_at: ?usize = null;
    defer if (this_at) |k| takeThis(p, &list, k);
    while (p.i < p.lines.len) {
        const raw = p.code[p.i];
        const t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        const line = p.lineNo();
        if (this_at) |k| if (u.trim(p.lines[p.i]).len == 0 or endsThis(t)) {
            takeThis(p, &list, k);
            this_at = null;
        };
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.eql(t, "}") or u.eql(t, "};")) {
            p.i += 1;
            p.closedAt(open_line, what, line);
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
                p.closedAt(open_line, what, line);
                return list.toOwnedSlice(u.gpa) catch u.oom();
            }
            if (u.startsWithWord(after, "unless")) {
                p.i += 1;
                if (tail != .none) {
                    p.pending_unless = u.trim(after["unless".len..]);
                } else {
                    p.diags.err("E001", line, col, "`unless` goes after the last block of an `if`: `} unless condition`");
                }
                p.closedAt(open_line, what, line);
                return list.toOwnedSlice(u.gpa) catch u.oom();
            }
        }
        if (u.startsWithWord(t, "else") or u.startsWithWord(t, "unless")) {
            p.err(col, u.fmt("`{s}` goes on the line of the closing brace (`}} {s} ...`), or under a one-line `if` (`if hp <= 0 X`)", .{ if (t[0] == 'e') "else" else "unless", if (t[0] == 'e') "else" else "unless" }));
            p.i += 1;
            continue;
        }
        if (importHead(t) != null or (u.startsWithWord(t, "import") and !u.startsWith(u.trim(t[6..]), "=") and !u.startsWith(u.trim(t[6..]), ":"))) {
            p.err(col, "`import` goes at the top level of a file, outside functions");
            p.i += 1;
            continue;
        }
        if (isDeferLine(t)) {
            p.i += 1;
            if (parseDefer(p, t, line, col)) |d| u.append(ast.Stmt, &list, .{ .@"defer" = d });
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
        if (u.eql(t, "X") or u.eql(t, "U")) {
            // `X` leaves the loop, `U` starts its next round
            p.i += 1;
            const j: ast.Jump = .{ .line = line, .col = col };
            u.append(ast.Stmt, &list, if (t[0] == 'X') .{ .@"break" = j } else .{ .@"continue" = j });
            continue;
        }
        if (u.eql(t, "X;") or u.eql(t, "U;")) {
            p.i += 1;
            p.diags.err("E001", line, col, u.fmt("`{c}` stands alone on its line, without `;`", .{t[0]}));
            continue;
        }
        if (u.startsWith(t, "<-")) {
            // `<-` returns nothing, `<- value;` returns the value
            p.i += 1;
            const rest = u.trim(t[2..]);
            if (rest.len == 0) {
                u.append(ast.Stmt, &list, .{ .ret = .{ .value = null, .line = line, .col = col } });
            } else if (u.eql(rest, ";")) {
                p.diags.err("E001", line, col, "`<-` alone returns nothing and takes no `;`; to return a value, write `<- value;`");
            } else {
                const vcol = col + @as(u32, @intCast(std.mem.indexOf(u8, t, rest).?));
                if (parseWholeExpr(p, dropSemicolon(rest), line, vcol)) |v| {
                    u.append(ast.Stmt, &list, .{ .ret = .{ .value = v, .line = line, .col = col } });
                }
            }
            continue;
        }
        if (oldJump(dropSemicolon(t))) |hint| {
            p.i += 1;
            p.diags.err("E001", line, col, hint);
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

        if (t[0] == '@') {
            p.i += 1;
            if (parseFill(p, t, line, col)) |f| {
                u.append(ast.Stmt, &list, .{ .intent = f });
                // code on the very next line is what it is about
                if (p.i < p.lines.len and u.trim(p.lines[p.i]).len > 0 and !endsThis(u.trim(stripComment(p.code[p.i])))) this_at = list.items.len - 1;
            }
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
        } else if (topLevelStart(t, p.match_depth > 0)) |kind| {
            // a new function or type: this block (and any around it) was never closed
            p.unclosed(open_line, what, .{ .line = line, .col = col, .kind = kind });
            return list.toOwnedSlice(u.gpa) catch u.oom();
        } else {
            if (parseSimple(p, t, line, col)) |s| u.append(ast.Stmt, &list, s);
            p.i += 1;
        }
    }
    p.unclosed(open_line, what, null);
    return list.toOwnedSlice(u.gpa) catch u.oom();
}

/// `defer ...`, and not a name `defer` (`defer := 3;`).
fn isDeferLine(t: []const u8) bool {
    if (!u.startsWithWord(t, "defer")) return false;
    const rest = u.trim(t["defer".len..]);
    return rest.len == 0 or !(std.mem.indexOfScalar(u8, ":=+-*/%.[(", rest[0]) != null);
}

/// `defer free node;`, `defer | close the log`, or `defer {` ... `}`: code that
/// runs when the block ends. The `defer` line has been consumed.
fn parseDefer(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Defer {
    const rest = u.trim(t["defer".len..]);
    const rcol = col + @as(u32, @intCast(t.len - rest.len));
    if (rest.len == 0) {
        p.diags.err("E001", line, col, "say what to do when the block ends: `defer free node;`, or `defer { ... }`");
        return null;
    }
    if (u.eql(rest, "{")) {
        const body = parseBlock(p, line, "the `defer` block", .none);
        return .{ .body = body, .line = line, .col = col };
    }
    if (u.startsWith(rest, "<-") or isBareJump(dropSemicolon(rest))) {
        p.diags.err("E050", line, rcol, "a `defer` runs while its block is being left, so it can't leave anything itself (`<-`, `X`, `U`)");
        return null;
    }
    const body = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
    if (rest[0] == '|') {
        body[0] = .{ .intent = .{ .text = dropSemicolon(u.trim(rest[1..])), .line = line, .col = rcol, .children = &.{}, .has_block = false } };
        return .{ .body = body, .line = line, .col = col };
    }
    if (rest[rest.len - 1] == '{') {
        p.diags.err("E001", line, rcol, "a `defer` with a block of its own is written `defer {`, with the statements inside");
        _ = parseBlock(p, line, "the block", .none);
        return null;
    }
    body[0] = parseSimple(p, rest, line, rcol) orelse return null;
    return .{ .body = body, .line = line, .col = col };
}

/// A line that is a declaration, an assignment or a call:
///   name := value     Type name = value     name :: value
///   target = value    target += value       target++
///   call(args)        free object           destroy object
fn parseSimple(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Stmt {
    const s = dropSemicolon(t);
    if (s.len == 0) return null;
    // `free node;` frees the object, `destroy node;` it and every object it reaches:
    // calls of the builtins `free(node)` and `destroy(node)`
    for ([_][]const u8{ "free", "destroy" }) |kw| if (u.startsWithWord(s, kw)) {
        const rest = u.trim(s[kw.len..]);
        if (rest.len > 0 and (u.isIdentStart(rest[0]) or std.ascii.isDigit(rest[0]) or rest[0] == '"') and findAssign(rest) == null and findTop(rest, ":=") == null) {
            const at = col + @as(u32, @intCast(s.len - rest.len));
            const args = u.gpa.alloc(ast.Expr, 1) catch u.oom();
            args[0] = parseWholeExpr(p, rest, line, at) orelse return null;
            return .{ .call = .{ .name = kw, .args = args, .line = line, .col = col } };
        }
    };
    if (s[0] == '<') {
        p.diags.err("E001", line, col, "`<` is not used any more: return a value with `<- value;`, or return nothing with `<-`");
        return null;
    }
    if (u.startsWithWord(s, "var") and s.len > 3 and s[3] == ' ') {
        p.diags.err("E001", line, col, "`var` is not used any more: write `name := value` (yumc sees for itself whether it changes)");
        return null;
    }
    if (u.startsWithWord(s, "return")) {
        p.diags.err("E001", line, col, u.fmt("`return` is not used any more: write `<- {s};` to return a value, or `<-` to return nothing", .{u.trim(s["return".len..])}));
        return null;
    }
    // x++ and x--
    if (s.len > 2 and (u.endsWith(s, "++") or u.endsWith(s, "--"))) {
        const target = parseWholeExpr(p, u.trimRight(s[0 .. s.len - 2]), line, col) orelse return null;
        if (target.kind != .ident and target.kind != .field and target.kind != .index and !ast.isDeref(target)) {
            p.diags.err("E001", line, col, u.fmt("can't change `{s}`", .{target.text}));
            return null;
        }
        return .{ .assign = .{ .target = target, .op = if (s[s.len - 1] == '+') "+=" else "-=", .value = .{ .kind = .int, .text = "1" }, .line = line, .col = col } };
    }
    // `_ = value`, `_ := value` and `_ :: value` all discard the value
    for ([_][]const u8{ ":=", "::" }) |op| if (findTop(s, op)) |at| if (u.eql(u.trim(s[0..at]), "_")) {
        const vtext = u.trim(s[at + 2 ..]);
        if (vtext.len == 0) {
            p.diags.err("E001", line, col, u.fmt("expected a value after `_ {s}`", .{op}));
            return null;
        }
        const value = parseWholeExpr(p, vtext, line, col + @as(u32, @intCast(at + 2))) orelse return null;
        return .{ .bind = .{ .name = "_", .ty = null, .value = value, .line = line, .col = col } };
    };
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
        // `str = value`: a type where the name goes
        if (plain and isBuiltinType(lhs)) {
            p.diags.err("E001", line, col, u.fmt("`{s}` is a type, not a variable: to declare a local write `{s} name = {s};`, or assign to one with `name = {s};`", .{ lhs, lhs, vtext, vtext }));
            return null;
        }
        const target = parseWholeExpr(p, lhs, line, col) orelse return null;
        if (target.kind != .ident and target.kind != .field and target.kind != .index and !ast.isDeref(target)) {
            p.diags.err("E001", line, col, u.fmt("can't assign to `{s}`", .{lhs}));
            return null;
        }
        const value = parseWholeExpr(p, vtext, line, vcol) orelse return null;
        return .{ .assign = .{ .target = target, .op = op, .value = value, .line = line, .col = col } };
    }
    // `Type name;`: a local that starts at the type's zero value
    if (!u.isIdent(s)) if (splitTypeName(s)) |nt| if (nt.ty) |ty| if (!u.eql(nt.name, "_") and !u.eql(ty, "?") and (ast.pointee(ty) == null or isBuiltinType(std.mem.trimStart(u8, ty, "*")))) {
        return .{ .bind = .{ .name = nt.name, .ty = ty, .value = .{ .kind = .null_lit, .text = "" }, .line = line, .col = col, .zero = true } };
    };
    const e = parseWholeExpr(p, s, line, col) orelse return null;
    if (e.kind == .call) return .{ .call = e.call.?.* };
    // a value alone on a line: on the last line of a function it is returned (the checker sees where it is)
    return .{ .ret = .{ .value = e, .line = line, .col = col, .implicit = true } };
}

/// The hint for `break`, `continue` and `return` alone on a line, which are
/// written `X`, `U` and `<-` now.
fn oldJump(s: []const u8) ?[]const u8 {
    if (u.eql(s, "break")) return "`break` is not used any more: write `X` alone on the line to leave the loop";
    if (u.eql(s, "continue")) return "`continue` is not used any more: write `U` alone on the line to start the loop's next round";
    if (u.eql(s, "return")) return "`return` is not used any more: write `<-` to return nothing, or `<- value;` to return a value";
    return null;
}

/// `<-`, `X` and `U` alone on a line: whole statements without a `;`.
fn isBareJump(t: []const u8) bool {
    return u.eql(t, "<-") or u.eql(t, "X") or u.eql(t, "U");
}

const JumpKind = enum { x, u, ret };

/// `X`, `U`, `<-` or `<- value` at the start of `s`, and its length: up to an
/// `else` or `unless` after it, or to the end. Null if `s` doesn't start with one.
fn leadingJump(s: []const u8) ?struct { kind: JumpKind, len: usize } {
    if (s.len == 0) return null;
    if (s[0] == 'X' or s[0] == 'U') {
        if (s.len > 1 and !(s[1] == ' ' or s[1] == '\t' or s[1] == ';')) return null;
        return .{ .kind = if (s[0] == 'X') .x else .u, .len = 1 };
    }
    if (!u.startsWith(s, "<-")) return null;
    // the value: prose (`|`) runs to the end of the line
    var in_str = false;
    var k: usize = 2;
    while (k < s.len) : (k += 1) {
        const ch = s[k];
        if (in_str) {
            if (ch == '\\') k += 1 else if (ch == '"') in_str = false;
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '|' => {
                if (k + 1 < s.len and s[k + 1] == '|') k += 1 else break;
            },
            ' ', '\t', ';' => if (startsTail(s[k + 1 ..]) or (ch == ';' and u.trim(s[k + 1 ..]).len == 0)) return .{ .kind = .ret, .len = k },
            else => {},
        }
    }
    return .{ .kind = .ret, .len = s.len };
}

/// `else ...` or `unless ...` (after spaces): what may follow a one-line jump.
fn startsTail(s: []const u8) bool {
    const t = u.trim(s);
    return u.startsWithWord(t, "else") or u.startsWithWord(t, "unless");
}

/// What follows a one-line jump, without its `;`: "", or `else ...` / `unless ...`.
fn jumpTail(s: []const u8) []const u8 {
    const t = u.trim(s);
    return if (t.len > 0 and t[0] == ';') u.trim(t[1..]) else t;
}

const OneLineJump = struct { kind: JumpKind, at: usize, end: usize };

/// In the text after `if`: a one-line body, the jump after the condition
/// (`hp <= 0 X`, `done <- total`, `hp <= 0 X else U`). `at` is the space
/// before the jump, `end` where an `else` or `unless` after it starts. Null
/// for an `if` with a block. A `<-` must have a space before it, and the
/// condition can't be empty.
fn oneLineJump(rest: []const u8) ?OneLineJump {
    // `if x <-1 {` is a block; `if a X else {` has a one-line first branch
    const block = rest.len > 0 and rest[rest.len - 1] == '{';
    var in_str = false;
    var k: usize = 1;
    while (k < rest.len) : (k += 1) {
        const ch = rest[k];
        if (in_str) {
            if (ch == '\\') k += 1 else if (ch == '"') in_str = false;
            continue;
        }
        if (ch == '"') {
            in_str = true;
            continue;
        }
        if (ch != 'X' and ch != 'U' and ch != '<') continue;
        if (rest[k - 1] != ' ' and rest[k - 1] != '\t') continue;
        const j = leadingJump(rest[k..]) orelse continue;
        const tail = jumpTail(rest[k + j.len ..]);
        if (if (block) !u.startsWithWord(tail, "else") else !(tail.len == 0 or startsTail(tail))) continue;
        if (u.trim(rest[0 .. k - 1]).len == 0) return null;
        return .{ .kind = j.kind, .at = k - 1, .end = k + j.len };
    }
    return null;
}

/// `if hp <= 0 X`: an `if` whose body is a jump on the same line.
fn isOneLineIf(t: []const u8) bool {
    if (!u.startsWithWord(t, "if")) return false;
    const rest = u.trim(t[2..]);
    const j = oneLineJump(rest) orelse return false;
    // `if done <- total;` ends with its `;`, like any `<- value;`
    if (j.kind == .ret and u.trim(rest[j.at + 3 .. j.end]).len > 0 and jumpTail(rest[j.end..]).len == 0) return rest[rest.len - 1] == ';';
    return true;
}

/// The one statement of a one-line body: `X`, `U`, `<-` or `<- value` (`s`).
fn jumpBody(p: *Parser, s: []const u8, kind: JumpKind, line: u32, col: u32) ?[]const ast.Stmt {
    const body = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
    const jump: ast.Jump = .{ .line = line, .col = col };
    switch (kind) {
        .x => body[0] = .{ .@"break" = jump },
        .u => body[0] = .{ .@"continue" = jump },
        .ret => {
            var value: ?ast.Expr = null;
            const vtext = dropSemicolon(u.trim(s[2..]));
            if (vtext.len > 0) value = parseWholeExpr(p, vtext, line, col + 3) orelse return null;
            body[0] = .{ .ret = .{ .value = value, .line = line, .col = col } };
        },
    }
    return body;
}

/// The next line, when it starts with one of `words`: it goes on the `if`
/// above it (`else U` under `if hp <= 0 X`). The line is consumed.
fn takeNextLine(p: *Parser, comptime words: []const []const u8) ?struct { text: []const u8, line: u32, col: u32 } {
    var k = p.i;
    while (k < p.code.len and u.trim(stripComment(p.code[k])).len == 0) k += 1;
    if (k >= p.code.len) return null;
    const t = u.trim(stripComment(p.code[k]));
    if (!isKeywordLine(t, words)) return null;
    p.i = k + 1;
    return .{ .text = t, .line = p.base + @as(u32, @intCast(k + 1)), .col = firstCol(p.code[k]) };
}

/// What follows a one-line branch (`tail`, or else the next line): `else`
/// and its branch, then `unless cond`. Fills `out`.
fn parseJumpTail(p: *Parser, tail: []const u8, line: u32, col: u32, out: *ast.If) void {
    var t = tail;
    var l = line;
    var c = col;
    if (t.len == 0) {
        const next = takeNextLine(p, &.{ "else", "unless" }) orelse return;
        t = next.text;
        l = next.line;
        c = next.col;
    }
    if (u.startsWithWord(t, "else")) {
        parseElse(p, u.trim(t["else".len..]), l, c, out);
        return;
    }
    if (u.startsWithWord(t, "unless")) {
        out.unless = parseCond(p, dropSemicolon(u.trim(t["unless".len..])), l, c, "unless");
        return;
    }
    p.diags.err("E001", l, c, u.fmt("expected `else` or `unless` after the jump, found `{s}`", .{t}));
}

/// After `else`: `{` and a block, `if ...` (an `else if` chain), or a jump
/// (`else U`, `else <- 0;`), which may be followed by `unless cond`. Fills
/// `out.else_body` and `out.unless`.
fn parseElse(p: *Parser, after_else: []const u8, line: u32, col: u32, out: *ast.If) void {
    if (u.eql(after_else, "{")) {
        out.else_body = parseBlock(p, line, "the `else` block", .unless);
        if (p.pending_unless) |pu| {
            p.pending_unless = null;
            out.unless = parseCond(p, pu, p.lineNo() - 1, col, "unless");
        }
        return;
    }
    if (u.startsWithWord(after_else, "if")) {
        if (parseIfTail(p, after_else[2..], line, col)) |nested| {
            var chained = nested;
            chained.chained = true;
            // an `unless` after the last branch covers the whole chain
            out.unless = chained.unless;
            chained.unless = null;
            const one = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
            one[0] = .{ .@"if" = chained };
            out.else_body = one;
        }
        return;
    }
    if (leadingJump(after_else)) |j| {
        out.else_body = jumpBody(p, after_else[0..j.len], j.kind, line, col);
        const rest = jumpTail(after_else[j.len..]);
        const next = if (rest.len > 0) null else takeNextLine(p, &.{"unless"});
        const ut = if (next) |n| n.text else rest;
        if (ut.len == 0) return;
        if (u.startsWithWord(ut, "unless")) {
            out.unless = parseCond(p, dropSemicolon(u.trim(ut["unless".len..])), if (next) |n| n.line else line, if (next) |n| n.col else col, "unless");
        } else {
            p.diags.err("E001", line, col, u.fmt("expected `unless` or the end of the line after `else`'s jump, found `{s}`", .{ut}));
        }
        return;
    }
    p.diags.err("E001", line, col, "expected `else {`, `else if condition ...`, or a jump: `else X`, `else U`, `else <- value;`");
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

/// A line that ends the code an `@` line takes: the end of the block, or a
/// line for the AI or a mood.
fn endsThis(t: []const u8) bool {
    return t.len > 0 and (t[0] == '}' or t[0] == '~' or t[0] == '|' or t[0] == '@' or isHintLine(t));
}

/// The statements after the `@` line at `list[k]` become what it takes.
fn takeThis(p: *Parser, list: *std.ArrayList(ast.Stmt), k: usize) void {
    if (list.items.len <= k + 1) return;
    var it = &list.items[k].intent;
    it.children = u.gpa.dupe(ast.Stmt, list.items[k + 1 ..]) catch u.oom();
    list.shrinkRetainingCapacity(k + 1);
    // the last line with something on it, before where the parser is now
    var last = if (p.i > 0) p.i - 1 else 0;
    while (last > 0 and u.trim(p.lines[last]).len == 0) last -= 1;
    it.this_end = p.base + @as(u32, @intCast(last)) + 1;
}

/// `@ text` (or `@ (` ... `)` over several lines): prose the AI writes as Yum
/// code, which yumc then compiles itself (SPEC.md 5.1d). The line has been
/// consumed.
fn parseFill(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Intent {
    var text = dropSemicolon(u.trim(t[1..]));
    var has_block = false;
    if (opensLongProse(text)) {
        const lp = parseLongProse(p, text, line, col);
        text = lp.text;
        has_block = lp.has_block;
    } else if (text.len > 0 and text[text.len - 1] == '{') {
        text = u.trimRight(text[0 .. text.len - 1]);
        has_block = true;
    }
    if (has_block) {
        p.diags.err("E001", line, col, "an `@` line has no block: the AI writes all of its code, so say everything in the text (`| text {` takes a block)");
        _ = parseBlock(p, line, "the block", .none);
        return null;
    }
    if (text.len == 0) {
        p.diags.err("E011", line, col, "empty `@` line: say what Yum code should be written");
        return null;
    }
    return .{ .text = text, .line = line, .col = col, .children = &.{}, .has_block = false, .fill = true };
}

/// A condition: an expression, or `| prose` for the AI to turn into one.
fn parseCond(p: *Parser, text: []const u8, line: u32, col: u32, what: []const u8) ?ast.Cond {
    const t = dropSemicolon(u.trim(text));
    if (t.len == 0) {
        p.diags.err("E001", line, col, u.fmt("expected a condition after `{s}`", .{what}));
        return null;
    }
    if (t[0] == '|') {
        var prose = u.trim(t[1..]);
        // `if | the door is open | {`: a closing `|` only ends the text
        if (prose.len > 0 and prose[prose.len - 1] == '|' and !u.endsWith(prose, "||")) prose = u.trim(prose[0 .. prose.len - 1]);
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
    if (oneLineJump(rest)) |j| {
        // `if cond X`, `if cond U`, `if cond <-`, `if cond <- value;`: the jump is the whole body
        const cond = parseCond(p, rest[0..j.at], line, col, "if") orelse return null;
        const jcol = col + @as(u32, @intCast(2 + (std.mem.indexOf(u8, after_if, rest) orelse 0) + j.at + 1));
        const body = jumpBody(p, rest[j.at + 1 .. j.end], j.kind, line, jcol) orelse return null;
        var out: ast.If = .{ .cond = cond, .then = body, .else_body = null, .line = line, .col = col };
        parseJumpTail(p, jumpTail(rest[j.end..]), line, col, &out);
        return out;
    }
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, "an `if` line ends with `{`, or with `X`, `U` or `<-` alone (`if hp <= 0 X`)");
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
    var out: ast.If = .{ .cond = undefined, .then = then, .else_body = null, .line = line, .col = col };
    if (p.pending_else) |pe| {
        p.pending_else = null;
        parseElse(p, u.trim(pe["else".len..]), p.lineNo() - 1, col, &out);
    }
    var unless = out.unless;
    const else_body = out.else_body;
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
    /// How many bytes the operator `matchOp` found takes (`≤` is 3, `<=` is 2).
    op_len: usize = 0,

    fn skipSpace(e: *ExprParser) void {
        while (e.pos < e.s.len and (e.s[e.pos] == ' ' or e.s[e.pos] == '\t')) e.pos += 1;
    }

    fn fail(e: *ExprParser, msg: []const u8) ?ast.Expr {
        if (e.failed == null) e.failed = msg;
        return null;
    }

    // Precedence, lowest first: => (implies), or, and, comparison, xor, &, << >>,
    // + -, * / %, unary (not, -, &, *), then ^ (power). `||`, `&&` and `!` are `or`, `and` and `not`.
    const cmp_level = 4;
    const levels = [_][]const []const u8{
        &.{"=>"},
        &.{"orelse"},
        &.{ "or", "||" },
        &.{ "and", "&&" },
        &.{ "==", "!=", "<=", ">=", "<", ">" },
        &.{"xor"},
        &.{"&"},
        &.{ "<<", ">>" },
        &.{ "+", "-" },
        &.{ "*", "/", "%" },
    };

    /// A value, or values written next to each other, which are joined into
    /// one string: `name " has " hp " hp"` is `name + " has " + str(hp) + " hp"`.
    fn expr(e: *ExprParser) ?ast.Expr {
        const start = e.pos;
        const first = e.binary(0) orelse return null;
        const after_first = e.pos;
        var parts: std.ArrayList(ast.Expr) = .empty;
        u.append(ast.Expr, &parts, first);
        while (true) {
            const save = e.pos;
            e.skipSpace();
            if (e.pos >= e.s.len or !startsJoined(e.s[e.pos..])) {
                e.pos = save;
                break;
            }
            const failed = e.failed;
            const code = e.failed_code;
            const part = e.binary(0) orelse {
                e.pos = save;
                e.failed = failed;
                e.failed_code = code;
                break;
            };
            u.append(ast.Expr, &parts, part);
        }
        if (parts.items.len == 1) {
            e.pos = after_first;
            return first;
        }
        var acc = asText(parts.items[0]);
        for (parts.items[1..]) |part| {
            const l = u.gpa.create(ast.Expr) catch u.oom();
            l.* = acc;
            const r = u.gpa.create(ast.Expr) catch u.oom();
            r.* = asText(part);
            acc = .{ .kind = .binary, .op = "+", .lhs = l, .rhs = r, .text = u.fmt("{s} + {s}", .{ l.text, r.text }) };
        }
        // messages and the AI see it as it was written
        acc.text = u.trim(e.s[start..e.pos]);
        acc.grouped = true;
        return acc;
    }

    /// Could a joined value start here? (Not a word that goes on a line after a value.)
    fn startsJoined(rest: []const u8) bool {
        const ch = rest[0];
        if (ch == '"' or ch == '(' or std.ascii.isDigit(ch)) return true;
        if (!u.isIdentStart(ch)) return false;
        for ([_][]const u8{ "and", "or", "xor", "orelse", "in", "else", "unless", "given", "not" }) |w| {
            if (u.startsWithWord(rest, w)) return false;
        }
        return true;
    }

    /// A part of a joined string, as text: a string as it is, anything else through `str(...)`.
    fn asText(v: ast.Expr) ast.Expr {
        if (v.kind == .string) return v;
        const args = u.gpa.alloc(ast.Expr, 1) catch u.oom();
        args[0] = v;
        const call = u.gpa.create(ast.Call) catch u.oom();
        call.* = .{ .name = "str", .args = args, .line = 0, .col = 0 };
        return .{ .kind = .call, .text = u.fmt("str({s})", .{v.text}), .call = call };
    }

    fn matchOp(e: *ExprParser, level: usize) ?[]const u8 {
        const rest = e.s[e.pos..];
        for (levels[level]) |op| {
            if (!u.startsWith(rest, op)) continue;
            if (u.isIdentStart(op[0]) and rest.len > op.len and u.isIdentChar(rest[op.len])) continue;
            // `&` is not the start of `&&`
            if (u.eql(op, "&") and rest.len > 1 and rest[1] == '&') continue;
            e.op_len = op.len;
            return op;
        }
        for (math_ops) |m| {
            if (!u.startsWith(rest, m.text)) continue;
            for (levels[level]) |op| if (u.eql(op, m.op)) {
                e.op_len = m.text.len;
                return op;
            };
        }
        return null;
    }

    /// The math spellings of operators.
    const math_ops = [_]struct { text: []const u8, op: []const u8 }{
        .{ .text = "≤", .op = "<=" }, .{ .text = "≥", .op = ">=" }, .{ .text = "≠", .op = "!=" },
        .{ .text = "×", .op = "*" },  .{ .text = "·", .op = "*" },  .{ .text = "÷", .op = "/" },
    };

    /// Superscript digits: `x²` is `x^2`, `x⁻¹` is `x^-1`.
    const superscripts = [_]struct { text: []const u8, ch: u8 }{
        .{ .text = "⁰", .ch = '0' }, .{ .text = "¹", .ch = '1' }, .{ .text = "²", .ch = '2' }, .{ .text = "³", .ch = '3' },
        .{ .text = "⁴", .ch = '4' }, .{ .text = "⁵", .ch = '5' }, .{ .text = "⁶", .ch = '6' }, .{ .text = "⁷", .ch = '7' },
        .{ .text = "⁸", .ch = '8' }, .{ .text = "⁹", .ch = '9' }, .{ .text = "⁻", .ch = '-' },
    };

    /// A superscript number at `pos` (`²`, `¹⁰`, `⁻¹`) as plain text, or null.
    fn superscript(e: *ExprParser) ?[]const u8 {
        var out: u.Str = .empty;
        scan: while (e.pos < e.s.len) {
            for (superscripts) |sup| if (u.startsWith(e.s[e.pos..], sup.text)) {
                if (sup.ch == '-' and out.items.len > 0) break :scan;
                u.append(u8, &out, sup.ch);
                e.pos += sup.text.len;
                continue :scan;
            };
            break;
        }
        return if (out.items.len > 0) out.items else null;
    }

    /// `sqrt(x)` for `√x`, `factorial(n)` for `n!`: a builtin call written as math.
    fn callNode(e: *ExprParser, name: []const u8, arg: ast.Expr, start: usize) ast.Expr {
        const args = u.gpa.alloc(ast.Expr, 1) catch u.oom();
        args[0] = arg;
        const call = u.gpa.create(ast.Call) catch u.oom();
        call.* = .{ .name = name, .args = args, .line = e.line, .col = e.col + @as(u32, @intCast(start)) };
        return .{ .kind = .call, .text = u.trim(e.s[start..e.pos]), .call = call };
    }

    const OpClass = enum { bit, arith, cmp, logic, orelse_, implies };

    fn opClass(op: []const u8) OpClass {
        if (u.eql(op, "&") or u.eql(op, "xor") or u.eql(op, "<<") or u.eql(op, ">>")) return .bit;
        if (u.eql(op, "+") or u.eql(op, "-") or u.eql(op, "*") or u.eql(op, "/") or u.eql(op, "%") or u.eql(op, "^")) return .arith;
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

    /// 1 for `<` and `<=`, -1 for `>` and `>=`, 0 for `==` and `!=`.
    fn direction(op: []const u8) i8 {
        if (op[0] == '<') return 1;
        if (op[0] == '>') return -1;
        return 0;
    }

    fn hasCallIn(x: ast.Expr) bool {
        if (x.kind == .call) return true;
        if (x.lhs) |l| if (hasCallIn(l.*)) return true;
        if (x.rhs) |r| if (hasCallIn(r.*)) return true;
        for (x.items) |it| if (hasCallIn(it)) return true;
        for (x.fields) |fi| if (hasCallIn(fi.value)) return true;
        return false;
    }

    fn binary(e: *ExprParser, level: usize) ?ast.Expr {
        if (level == levels.len) return e.unary();
        e.skipSpace();
        const start = e.pos;
        var left = e.binary(level + 1) orelse return null;
        while (true) {
            e.skipSpace();
            const written = e.matchOp(level) orelse break;
            e.pos += e.op_len;
            const op = if (u.eql(written, "&&")) "and" else if (u.eql(written, "||")) "or" else written;
            e.skipSpace();
            const right_start = e.pos;
            const right = e.binary(level + 1) orelse return null;
            if (ambiguous(op, left) or ambiguous(op, right)) {
                const other = if (ambiguous(op, left)) left.op else right.op;
                e.failed_code = "E037";
                return e.fail(u.fmt("ambiguous operator precedence between `{s}` and `{s}`: use parentheses to say which goes first", .{ other, op }));
            }
            left = e.node(.binary, op, left, right, start);
            if (level == cmp_level) {
                // `0 <= x < 10` is `0 <= x and x < 10`, as in math
                var middle = right;
                var middle_start = right_start;
                while (true) {
                    e.skipSpace();
                    const w2 = e.matchOp(cmp_level) orelse break;
                    if (direction(op) == 0 or direction(w2) == 0) {
                        return e.fail(u.fmt("`{s}` and `{s}` can't be chained (only `<`, `<=` or `>`, `>=` can, as in `0 <= x < 10`): combine them with `and`", .{ op, w2 }));
                    }
                    if (direction(op) == 0 or direction(op) != direction(w2)) {
                        return e.fail(u.fmt("a chain of comparisons goes one way, as in `0 <= x < 10` or `a > b >= c`; `{s}` and `{s}` don't: combine them with `and`", .{ op, w2 }));
                    }
                    if (hasCallIn(middle)) {
                        return e.fail(u.fmt("`{s}` would run twice in this chain of comparisons: put it in a local first", .{middle.text}));
                    }
                    e.pos += e.op_len;
                    e.skipSpace();
                    const next_start = e.pos;
                    const next = e.binary(level + 1) orelse return null;
                    var cmp = e.node(.binary, w2, middle, next, middle_start);
                    cmp.grouped = true;
                    left.grouped = true;
                    left = e.node(.binary, "and", left, cmp, start);
                    left.grouped = true;
                    middle = next;
                    middle_start = next_start;
                }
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
        // `√x`: the square root, `√(x + 1)`
        if (u.startsWith(rest, "√")) {
            e.pos += "√".len;
            const operand = e.unary() orelse return null;
            return e.callNode("sqrt", operand, start);
        }
        // `&x`: a pointer to x; `*p`: what the pointer p points at
        if (rest.len > 1 and (rest[0] == '&' or rest[0] == '*') and rest[1] != '&' and rest[1] != '=') {
            e.pos += 1;
            const operand = e.unary() orelse return null;
            return e.node(.unary, if (rest[0] == '&') "&" else "*", operand, null, start);
        }
        return e.power();
    }

    /// `x^2`, `x²`, `2^-1`, `a^b^c` (which is `a^(b^c)`): a power binds tighter
    /// than `* / %` and than a `-` before it, so `-x^2` is `-(x^2)`, as in math.
    /// `n!` (a factorial, right after the value) binds tighter still.
    fn power(e: *ExprParser) ?ast.Expr {
        e.skipSpace();
        const start = e.pos;
        var base = e.primary() orelse return null;
        while (e.pos < e.s.len and e.s[e.pos] == '!' and !(e.pos + 1 < e.s.len and e.s[e.pos + 1] == '=')) {
            e.pos += 1;
            base = e.callNode("factorial", base, start);
        }
        if (e.superscript()) |digits| {
            if (u.eql(digits, "-")) return e.fail("`⁻` needs superscript digits after it: `x⁻¹`");
            return e.node(.binary, "^", base, .{ .kind = .int, .text = digits }, start);
        }
        const save = e.pos;
        e.skipSpace();
        if (e.pos < e.s.len and e.s[e.pos] == '^' and !(e.pos + 1 < e.s.len and e.s[e.pos + 1] == '=')) {
            e.pos += 1;
            const exp = e.unary() orelse return null;
            return e.node(.binary, "^", base, exp, start);
        }
        e.pos = save;
        return base;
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
                // `Type.variant(args)`, `abc.triangle(5)`, `hero.heal(5)`: a call whose
                // name is the dotted path; what comes before `.name` is kept too
                const args = e.argList() orelse return null;
                const recv = u.gpa.create(ast.Expr) catch u.oom();
                recv.* = base;
                const call = u.gpa.create(ast.Call) catch u.oom();
                call.* = .{ .name = e.s[start..fstart + name.len], .args = args, .line = e.line, .col = e.col + @as(u32, @intCast(start)), .recv = recv };
                base = .{ .kind = .call, .text = e.s[start..e.pos], .call = call };
                continue;
            }
            if (base.kind == .ident and e.pos < e.s.len and e.s[e.pos] == '{') {
                // `shapes.Point{x: 1}`: a struct from the file imported as `shapes`
                base = e.structLit(e.s[start..e.pos], start) orelse return null;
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
                // a trailing comma: `f(a, b,)`
                e.skipSpace();
                if (e.pos < e.s.len and e.s[e.pos] == ')') {
                    e.pos += 1;
                    return args.items;
                }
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

    /// `{ 23, name: "x" }` starting at `{`: values by place and by name, in
    /// any mix. Its type is a new struct (TypeDecl.anon).
    fn record(e: *ExprParser, start: usize) ?ast.Expr {
        e.pos += 1;
        var fields: std.ArrayList(ast.FieldInit) = .empty;
        var decl: std.ArrayList(ast.Field) = .empty;
        while (true) {
            e.skipSpace();
            if (e.pos >= e.s.len) return e.fail("missing `}` in `{ ... }`");
            if (e.s[e.pos] == '}') {
                e.pos += 1;
                break;
            }
            const fstart = e.pos;
            while (e.pos < e.s.len and u.isIdentChar(e.s[e.pos])) e.pos += 1;
            var fname = e.s[fstart..e.pos];
            e.skipSpace();
            const named = fname.len > 0 and u.isIdentStart(fname[0]) and e.pos < e.s.len and e.s[e.pos] == ':' and
                !(e.pos + 1 < e.s.len and e.s[e.pos + 1] == ':');
            if (named) {
                e.pos += 1;
                for (decl.items) |d| if (u.eql(d.name, fname)) return e.fail(u.fmt("field `{s}` is given twice", .{fname}));
            } else {
                e.pos = fstart;
                fname = u.fmt("_{d}", .{fields.items.len});
            }
            const v = e.expr() orelse return null;
            u.append(ast.FieldInit, &fields, .{ .name = fname, .value = v });
            u.append(ast.Field, &decl, .{ .name = fname, .line = e.line, .col = e.col + @as(u32, @intCast(fstart)) });
            e.skipSpace();
            if (e.pos < e.s.len and e.s[e.pos] == ',') e.pos += 1;
        }
        if (fields.items.len == 0) return e.fail("a record `{ ... }` needs at least one value");
        ast.record_count += 1;
        const name = u.fmt("Record{d}", .{ast.record_count});
        u.append(ast.TypeDecl, &ast.records, .{ .kind = .@"struct", .name = name, .fields = decl.items, .line = e.line, .col = e.col + @as(u32, @intCast(start)), .anon = true });
        return .{ .kind = .struct_lit, .text = e.s[start..e.pos], .op = name, .fields = fields.items };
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
            // `field: value`, or a value alone: the field in that place (`Hello{ "hi" }`)
            const fstart = e.pos;
            while (e.pos < e.s.len and u.isIdentChar(e.s[e.pos])) e.pos += 1;
            var fname = e.s[fstart..e.pos];
            e.skipSpace();
            const named = fname.len > 0 and u.isIdentStart(fname[0]) and e.pos < e.s.len and e.s[e.pos] == ':' and
                !(e.pos + 1 < e.s.len and e.s[e.pos + 1] == ':');
            if (named) {
                e.pos += 1;
            } else {
                e.pos = fstart;
                fname = "";
            }
            if (fields.items.len > 0 and (fields.items[0].name.len == 0) != (fname.len == 0))
                return e.fail(u.fmt("`{s}{{ ... }}` gives some fields by name and some by place; do one or the other", .{name}));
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
        // `{ 23, name: "x" }`: a record, a struct without a name
        if (ch == '{') return e.record(start);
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
        // `π` and `τ` are `pi` and `tau`
        if (u.startsWith(e.s[e.pos..], "π") or u.startsWith(e.s[e.pos..], "τ")) {
            const is_pi = u.startsWith(e.s[e.pos..], "π");
            e.pos += "π".len;
            return .{ .kind = .ident, .text = if (is_pi) "pi" else "tau" };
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

/// The code of a `$( ... )` in prose, as one expression (SPEC.md 5.1e).
/// Errors go to `diags`.
pub fn parseCode(text: []const u8, line: u32, col: u32, diags: *ast.Diags) ?ast.Expr {
    var p: Parser = .{ .lines = &.{}, .code = &.{}, .diags = diags, .base = 0 };
    return parseWholeExpr(&p, text, line, col);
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
        \\    <- true;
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
        \\        <-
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
    // the caret goes where the `;` belongs
    try T.expectEqual(@as(u32, 11), d2.list.items[0].col);
}

test "pointers: `int *p`, `&x`, `*p`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const f = parse("t.yum", "bump(int *n, int* m, *int k) {\n    *n += 1;\n    *m = *k;\n}\nint area(int w, int h) {\n    w * h;\n}\nmain {\n    x := 1;\n    int *p = &x;\n    bump(p, &x, &x);\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    for (f.fns[0].params) |prm| try T.expectEqualStrings("*int", prm.ty);
    try T.expect(ast.isDeref(f.fns[0].body[0].assign.target));
    try T.expect(ast.isDeref(f.fns[0].body[1].assign.value));
    // `w * h;` is still a value, not a pointer named `h`
    try T.expect(f.fns[1].body[0] != .bind);
    try T.expectEqualStrings("*int", f.fns[2].body[1].bind.ty.?);
    try T.expect(ast.isAddress(f.fns[2].body[1].bind.value));
}

test "math: `^`, `xor`, chained comparisons, one-line `if`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d2: ast.Diags = .{};
    const g = parse("t.yum", "main {\n    x := 2;\n    a := -x^2;\n    b := 4*x^2^3;\n    c := 0 <= x < 10 <= 11;\n    d := 6 xor 3;\n    while true {\n        if x > 1 X\n        if x < 0 U\n        if x == 5 <-\n    }\n}\nint h(int x) {\n    if x > 3 <- x * 2;\n    <- 0;\n}\n", &d2);
    try T.expectEqual(@as(usize, 0), d2.list.items.len);
    const body = g.fns[0].body;
    // `-x^2` is `-(x^2)`
    try T.expectEqualStrings("-", body[1].bind.value.op);
    try T.expectEqualStrings("^", body[1].bind.value.lhs.?.op);
    // `4*x^2^3` is `4 * (x^(2^3))`
    const b = body[2].bind.value;
    try T.expectEqualStrings("*", b.op);
    try T.expectEqualStrings("^", b.rhs.?.op);
    try T.expectEqualStrings("^", b.rhs.?.rhs.?.op);
    // `0 <= x < 10 <= 11` is `(0 <= x and x < 10) and 10 <= 11`
    const c = body[3].bind.value;
    try T.expectEqualStrings("and", c.op);
    try T.expectEqualStrings("<=", c.rhs.?.op);
    try T.expectEqualStrings("and", c.lhs.?.op);
    try T.expectEqualStrings("xor", body[4].bind.value.op);
    const loop = body[5].@"while".body;
    try T.expect(loop[0].@"if".then[0] == .@"break");
    try T.expect(loop[1].@"if".then[0] == .@"continue");
    try T.expect(loop[2].@"if".then[0] == .ret);
    try T.expect(g.fns[1].body[0].@"if".then[0].ret.value != null);
    // the old forms and the mixes that don't chain
    for ([_][]const u8{ "0 < x > 1", "0 == x == 0", "0 < x >= 1" }) |bad| {
        var d3: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("main {{\n    x := 1;\n    y := {s};\n}}\n", .{bad}), &d3);
        try T.expect(d3.list.items.len > 0);
    }
}

test "math notation: `≤ × ÷`, `√x`, `x²`, `n!`, `π`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const f = parse("t.yum", "main {\n    x := 2;\n    a := 0 ≤ x ≠ 5;\n    b := 4 × x ÷ 2 · 3;\n    c := √x²;\n    e := -x⁻¹⁰;\n    g := 2^3!;\n    h := π * τ;\n    k := x != 3;\n}\n", &d);
    try T.expectEqual(@as(usize, 1), d.list.items.len); // `≤` and `≠` don't chain
    var d2: ast.Diags = .{};
    const g = parse("t.yum", "main {\n    x := 2;\n    a := 0 ≤ x < 5;\n    b := 4 × x ÷ 2 · 3;\n    c := √x²;\n    e := -x⁻¹⁰;\n    g := 2^3!;\n    h := π * τ;\n    k := x != 3;\n}\n", &d2);
    _ = f;
    const body = g.fns[0].body;
    try T.expectEqual(@as(usize, 0), d2.list.items.len);
    try T.expectEqualStrings("and", body[1].bind.value.op);
    // `4 × x ÷ 2 · 3` is `((4 * x) / 2) * 3`
    const b = body[2].bind.value;
    try T.expectEqualStrings("*", b.op);
    try T.expectEqualStrings("/", b.lhs.?.op);
    try T.expectEqualStrings("*", b.lhs.?.lhs.?.op);
    // `√x²` is `sqrt(x^2)`
    const c = body[3].bind.value;
    try T.expectEqualStrings("sqrt", c.call.?.name);
    try T.expectEqualStrings("^", c.call.?.args[0].op);
    try T.expectEqualStrings("2", c.call.?.args[0].rhs.?.text);
    // `-x⁻¹⁰` is `-(x^-10)`
    const e = body[4].bind.value;
    try T.expectEqualStrings("-", e.op);
    try T.expectEqualStrings("-10", e.lhs.?.rhs.?.text);
    // `2^3!` is `2^(3!)`
    const gv = body[5].bind.value;
    try T.expectEqualStrings("^", gv.op);
    try T.expectEqualStrings("factorial", gv.rhs.?.call.?.name);
    const h = body[6].bind.value;
    try T.expectEqualStrings("pi", h.lhs.?.text);
    try T.expectEqualStrings("tau", h.rhs.?.text);
    try T.expectEqualStrings("!=", body[7].bind.value.op);
}

test "a prose condition: a closing `|`, and the names it may set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const f = parse("t.yum", "main {\n    str name;\n    str drink;\n    if | setup $name or exit | {\n        <-\n    }\n    if | tea || coffee {\n        <-\n    }\n    print(name, drink);\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    const body = f.fns[0].body;
    try T.expectEqualStrings("setup $name or exit", body[2].@"if".cond.prose);
    try T.expectEqualStrings("tea || coffee", body[3].@"if".cond.prose);
    // the condition may fill in `name`, so it can't be a constant; `drink` is only read
    try T.expectEqual(ast.Mut.prose, ast.mutabilityOf(f, body[2..], "name", "str"));
    try T.expectEqual(ast.Mut.never, ast.mutabilityOf(f, body[2..], "drink", "str"));
}

test "one-line `if` with `else` and `unless`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const f = parse("t.yum", "int s(int n) {\n    if n > 0 <- 1; else if n < 0 <- -1; else <- 0;\n}\nmain {\n    x := 1;\n    while true {\n        if x > 1 X else U\n        if x > 2 X\n        else if x > 3 U\n        else {\n            x++;\n        }\n        if x > 4 X unless x == 9\n        if x > 5 U\n        unless | it is late\n    }\n    if x > 3 {\n        x++;\n    } else <- ;\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    const s = f.fns[0].body[0].@"if";
    try T.expect(s.then[0].ret.value != null);
    const s2 = s.else_body.?[0].@"if";
    try T.expect(s2.chained);
    try T.expect(s2.else_body.?[0].ret.value != null);
    const loop = f.fns[1].body[1].@"while".body;
    try T.expectEqual(@as(usize, 4), loop.len);
    try T.expect(loop[0].@"if".then[0] == .@"break");
    try T.expect(loop[0].@"if".else_body.?[0] == .@"continue");
    try T.expectEqual(@as(usize, 1), loop[1].@"if".else_body.?[0].@"if".else_body.?.len);
    try T.expect(loop[2].@"if".unless != null);
    try T.expect(loop[3].@"if".unless.? == .prose);
    try T.expect(f.fns[1].body[2].@"if".else_body.?[0] == .ret);
}

test "a struct literal over several lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    // `me := C{` opens a value, not a block: the statement runs to its `};`
    var d: ast.Diags = .{};
    const f = parse("t.yum", "struct C {\n    str name\n    int age\n}\nmain {\n    me := C{\n        \"a\",\n        23,\n    };\n    C you = C{\n        name: \"b\",\n    };\n    print(me.age you.age);\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    try T.expectEqual(@as(usize, 1), f.fns.len);

    // block headers are still headers
    try T.expect(isHeader("if a == b {"));
    try T.expect(isHeader("while a <= b {"));
    try T.expect(isHeader("int f(int by := 10) {"));
    try T.expect(isHeader("main {"));
    try T.expect(!isHeader("me := C{"));
    try T.expect(!isHeader("h.pos = {"));
    try T.expect(!isHeader("<- C{"));
}

test "a `{` without its `}` is reported at the `{`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    // a struct cut short by a function: one error at the struct, and `main` still parses
    var d: ast.Diags = .{};
    const f = parse("t.yum", "struct Character {\n    int hp\n\nmain {\n    print(1);\n}\n", &d);
    try T.expectEqual(@as(usize, 1), d.list.items.len);
    try T.expectEqualStrings("E049", d.list.items[0].code);
    try T.expectEqual(@as(u32, 1), d.list.items[0].line);
    try T.expectEqual(@as(u32, 18), d.list.items[0].col);
    try T.expectEqual(@as(u32, 4), d.list.items[0].notes[0].line);
    try T.expectEqual(@as(usize, 1), f.fns.len);
    try T.expectEqualStrings("main", f.fns[0].name);
    try T.expectEqual(@as(usize, 1), f.types[0].fields.len);

    // a function cut short by the next one
    var d2: ast.Diags = .{};
    const f2 = parse("t.yum", "main {\n    x := 1;\n\nint foo() {\n    <- 3;\n}\n", &d2);
    try T.expectEqual(@as(usize, 1), d2.list.items.len);
    try T.expectEqualStrings("E049", d2.list.items[0].code);
    try T.expectEqual(@as(u32, 1), d2.list.items[0].line);
    try T.expectEqual(@as(usize, 2), f2.fns.len);

    // the `}` of `main` closed the `if` instead: a note names the `if`
    var d3: ast.Diags = .{};
    _ = parse("t.yum", "main {\n    if 1 > 0 {\n        print(1);\n\n}\n\nint foo() {\n    <- 3;\n}\n", &d3);
    try T.expectEqual(@as(usize, 1), d3.list.items.len);
    try T.expectEqualStrings("E049", d3.list.items[0].code);
    try T.expectEqual(@as(u32, 2), d3.list.items[0].notes[0].line);

    // match cases look like `name {`, and are not mistaken for functions
    var d4: ast.Diags = .{};
    _ = parse("t.yum", "enum C { a, b }\n\nmain {\n    c := C.a;\n    match c {\n        a {\n            print(1);\n        }\n        b {\n            print(2);\n        }\n    }\n}\n", &d4);
    try T.expectEqual(@as(usize, 0), d4.list.items.len);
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

/// `str first, last` on one line of a struct or class: a field written
/// without a type has the type of the field before it.
fn carryTypes(parts: [][]const u8) void {
    var ty: ?[]const u8 = null;
    for (parts) |*it| {
        var head = it.*;
        if (findBar(head)) |bar| head = u.trim(head[0..bar]);
        if (findAssign(head)) |eq| head = u.trim(head[0..eq]);
        if (u.isIdent(head)) {
            if (ty) |t| it.* = u.fmt("{s} {s}", .{ t, it.* });
            continue;
        }
        if (splitTypeName(head)) |nt| ty = nt.ty;
    }
}

/// Split one line of a type body into items at top-level commas.
fn splitItems(s: []const u8, out: *std.ArrayList([]const u8)) void {
    var rest = s;
    while (true) {
        // a `|` description runs to the end of the line, commas and all
        const bar = findTopChar(rest, '|') orelse rest.len;
        const comma = findTopChar(rest[0..bar], ',') orelse {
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
    const what = u.fmt("`{s} {s}`", .{ kw, name });
    while (true) {
        const close = findTopChar(body, '}');
        const part = if (close) |c| body[0..c] else body;
        var parts: std.ArrayList([]const u8) = .empty;
        splitItems(part, &parts);
        if (kind == .@"struct") carryTypes(parts.items);
        const item_col = if (p.lineNo() == line) col else firstCol(p.code[p.i]);
        for (parts.items) |it| u.append(Item, &items, .{ .line = p.lineNo(), .col = item_col, .text = it });
        p.i += 1;
        if (close != null) break;
        if (p.i >= p.lines.len) {
            p.unclosed(line, what, null);
            break;
        }
        body = u.trim(stripComment(p.code[p.i]));
        if (leavesTypeBody(body)) {
            // `main {` or `struct Other {`: no field looks like that, so the `}` was forgotten
            const starts = topLevelStart(body, false) orelse "a block";
            p.unclosed(line, what, .{ .line = p.lineNo(), .col = firstCol(p.code[p.i]), .kind = starts });
            break;
        }
    }
    var fields: std.ArrayList(ast.Field) = .empty;
    for (items.items) |it| {
        if (parseField(p, kind, it.text, it.line, it.col)) |f| u.append(ast.Field, &fields, f);
    }
    return .{ .kind = kind, .name = name, .fields = fields.items, .line = line, .col = col };
}

/// One item of a type body:
///   struct or class field   Type name [= default] [| description]
///   enum value              name [| description]
///   union variant           name  or  Type name   [| description]
fn parseField(p: *Parser, kind: ast.TypeKind, item: []const u8, line: u32, col: u32) ?ast.Field {
    var text = item;
    const has_fields = kind == .@"struct" or kind == .class;
    var f: ast.Field = .{ .name = "", .line = line, .col = col };
    if (findBar(text)) |bar| {
        f.desc = u.trim(text[bar + 1 ..]);
        text = u.trim(text[0..bar]);
    }
    if (findAssign(text)) |eq| {
        if (!has_fields) {
            p.diags.err("E001", line, col, "only struct and class fields can have default values");
            return null;
        }
        f.default = parseWholeExpr(p, u.trim(text[eq + 1 ..]), line, col) orelse return null;
        text = u.trim(text[0..eq]);
    }
    if (std.mem.indexOfScalar(u8, text, ':') != null) {
        p.diags.err("E001", line, col, u.fmt("`{s}`: the type comes first, as in `int hp`", .{text}));
        return null;
    }
    const nt = splitTypeName(text) orelse {
        p.diags.err("E001", line, col, u.fmt("expected {s}, got `{s}`", .{ if (kind == .@"enum") "a name" else "`Type name`", text }));
        return null;
    };
    f.name = nt.name;
    f.ty = nt.ty;
    if (kind == .@"enum" and nt.ty != null) {
        p.diags.err("E001", line, col, u.fmt("enum values have no type: write just `{s}`", .{f.name}));
        return null;
    }
    if (has_fields and nt.ty == null) {
        p.diags.err("E001", line, col, u.fmt("{s} field `{s}` needs a type: `Type {s}`", .{ @tagName(kind), f.name, f.name }));
        return null;
    }
    return f;
}

/// `class Name {` ... `}`: fields, written as in a struct (one per line, or
/// separated by commas), and methods, written as functions. A method gets the
/// object as its first parameter, `self`, and becomes the function
/// `Name_method` in `fns`. There is no constructor: an object is made with
/// `Name{ field: value }`, like a struct.
fn parseClass(p: *Parser, t: []const u8, col: u32, fns: *std.ArrayList(ast.Fn), consts: *std.ArrayList(ast.Const)) ?ast.TypeDecl {
    const line = p.lineNo();
    var s = u.trim(t["class".len..]);
    var n: usize = 0;
    while (n < s.len and u.isIdentChar(s[n])) n += 1;
    const name = s[0..n];
    s = u.trim(s[n..]);
    if (name.len == 0 or s.len == 0 or s[0] != '{') {
        p.err(col, "expected `class Name {`");
        p.i += 1;
        return null;
    }
    const what = u.fmt("`class {s}`", .{name});
    var fields: std.ArrayList(ast.Field) = .empty;
    var parts: std.ArrayList([]const u8) = .empty;
    // fields on the line of the head: `class Point { int x, int y }`
    const head_rest = u.trim(s[1..]);
    const one_line = findTopChar(head_rest, '}');
    splitItems(if (one_line) |c| head_rest[0..c] else head_rest, &parts);
    carryTypes(parts.items);
    for (parts.items) |it| if (parseField(p, .class, it, line, col)) |f| u.append(ast.Field, &fields, f);
    p.i += 1;
    if (one_line == null) while (true) {
        if (p.i >= p.lines.len) {
            p.unclosed(line, what, null);
            break;
        }
        const raw = p.code[p.i];
        const b = u.trim(stripComment(raw));
        const bcol = firstCol(raw);
        if (b.len == 0) {
            p.i += 1;
            continue;
        }
        if (b[0] == '}') {
            p.i += 1;
            p.closedAt(line, what, p.lineNo() - 1);
            break;
        }
        // `priv` before a member: only the class's own methods may use it. A
        // `priv` line at the class's own column comes after the class.
        const is_priv = u.startsWithWord(b, "priv");
        if (is_priv and bcol <= col) {
            p.unclosed(line, what, .{ .line = p.lineNo(), .col = bcol, .kind = topLevelStart(b, false) orelse "a `priv` declaration" });
            break;
        }
        const m = dropPriv(b);
        if (is_priv and m.len == 0) {
            p.err(bcol, "`priv` goes before a field, constant or method, as in `priv int secret`");
            p.i += 1;
            continue;
        }
        if (m[m.len - 1] == '{') {
            const starts = topLevelStart(m, false);
            // a method is indented inside the class: a function at the class's own column comes after it
            if (starts != null and (!u.eql(starts.?, "a function") or bcol <= col)) {
                p.unclosed(line, what, .{ .line = p.lineNo(), .col = bcol, .kind = starts.? });
                break;
            }
            // a method
            const mline = p.lineNo();
            var f = parseFn(p, m, bcol) orelse continue;
            f.is_priv = is_priv;
            for (f.params) |prm| if (u.eql(prm.name, "self")) {
                p.diags.err("E007", mline, bcol, u.fmt("`self` is always the first parameter of a method (the `{s}` it is called on); leave it out", .{name}));
            };
            const params = u.gpa.alloc(ast.Param, f.params.len + 1) catch u.oom();
            params[0] = .{ .name = "self", .ty = name, .line = mline, .col = bcol, .is_const = true };
            @memcpy(params[1..], f.params);
            f.params = params;
            f.method = f.name;
            f.name = u.fmt("{s}_{s}", .{ name, f.name });
            u.append(ast.Fn, fns, f);
            continue;
        }
        if (topLevelStart(m, false)) |starts| {
            p.unclosed(line, what, .{ .line = p.lineNo(), .col = bcol, .kind = starts });
            break;
        }
        // `LIMIT :: 3`, `int LIMIT :: 3`: a constant of the class, shared by
        // all its objects. It becomes the constant `Name_LIMIT`.
        const head = if (findBar(m)) |bar| m[0..bar] else m;
        if (findTop(head, "::")) |at| {
            if (parseConst(p, m, bcol, at)) |k| {
                var kc = k;
                kc.member = k.name;
                kc.name = u.fmt("{s}_{s}", .{ name, k.name });
                kc.owner = name;
                kc.is_priv = is_priv;
                u.append(ast.Const, consts, kc);
            }
            p.i += 1;
            continue;
        }
        parts = .empty;
        splitItems(m, &parts);
        carryTypes(parts.items);
        for (parts.items) |it| if (parseField(p, .class, it, p.lineNo(), bcol)) |f| {
            var fp = f;
            fp.is_priv = is_priv;
            u.append(ast.Field, &fields, fp);
        };
        p.i += 1;
    };
    return .{ .kind = .class, .name = name, .fields = fields.items, .line = line, .col = col };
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
            p.closedAt(line, "the `match`", cline);
            return .{ .value = value, .cases = cases.items, .line = line, .col = col };
        }
        // `variant {` looks like `name {`, so only `int f() {`, `struct`, ... end a `match`
        if (topLevelStart(ct, true)) |kind| {
            p.unclosed(line, "the `match`", .{ .line = cline, .col = ccol, .kind = kind });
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
        p.match_depth += 1;
        const body = parseBlock(p, cline, u.fmt("the `{s}` case", .{name}), .none);
        p.match_depth -= 1;
        u.append(ast.Case, &cases, .{ .name = name, .bind = bind, .body = body, .line = cline, .col = ccol });
    }
    p.unclosed(line, "the `match`", null);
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
        // `while {` is `while true {`: loop until `X` or `<-`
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
    var index: ?[]const u8 = null;
    if (n > 0 and u.startsWithWord(after_name, "in")) {
        name = head[0..n];
        iter_text = u.trim(after_name[2..]);
        iter_col = col + @as(u32, @intCast(4 + n + 4));
        counted = false;
    } else if (n > 0 and after_name.len > 0 and after_name[0] == ',') {
        // `for i, item in list`: the index, then the item
        const second = u.trim(after_name[1..]);
        var m: usize = 0;
        while (m < second.len and u.isIdentChar(second[m])) m += 1;
        const after_item = u.trim(second[m..]);
        if (m > 0 and u.startsWithWord(after_item, "in")) {
            index = head[0..n];
            name = second[0..m];
            iter_text = u.trim(after_item[2..]);
            iter_col = col + @as(u32, @intCast(head.len - iter_text.len + 4));
            counted = false;
        }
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
    if (index != null and end != null) {
        p.diags.err("E001", line, col, u.fmt("`for {s}, {s} in` goes over a list; over a range the number itself is the index: `for {s} in ...`", .{ index.?, name, name }));
        return null;
    }
    return .{ .name = name, .index = index, .iter = iter orelse return null, .range_end = end, .body = body, .line = line, .col = col };
}

/// `import NAME PATH` (`import cave cave.yum`, used as `cave.depth`) or
/// `import PATH` (the names are used as they are). The path is relative to
/// this file.
fn parseImport(p: *Parser, t: []const u8, col: u32) ?ast.Import {
    const head = importHead(dropSemicolon(t)) orelse {
        // `import abc: abc.yum`, `import: abc.yum`, `import abc`: written another way
        const rest = dropSemicolon(u.trim(t["import".len..]));
        var name: ?[]const u8 = null;
        var path = rest;
        const colon: []const u8 = if (std.mem.indexOfScalar(u8, rest, ':') != null) " (no `:`)" else "";
        if (path.len > 0 and path[0] == ':') {
            path = u.trim(path[1..]);
        } else {
            var k: usize = 0;
            while (k < path.len and u.isIdentChar(path[k])) k += 1;
            const after = u.trim(path[k..]);
            if (k > 0 and after.len > 0 and after[0] == ':') {
                name = path[0..k];
                path = u.trim(after[1..]);
            }
        }
        path = std.mem.trim(u8, path, "\"");
        if (path.len > 0 and !u.endsWith(path, ".yum")) path = u.fmt("{s}.yum", .{path});
        const quoted = if (std.mem.indexOfAny(u8, path, " \t") != null) u.fmt("\"{s}\"", .{path}) else path;
        if (path.len == 0) {
            p.err(col, "expected `import NAME PATH`, as in `import cave cave.yum`, or `import PATH` to use the names as they are");
        } else if (name) |n| {
            p.err(col, u.fmt("write `import {s} {s}`{s} and use the file's names as `{s}.something`", .{ n, path, colon, n }));
        } else p.err(col, u.fmt("write `import {s}`{s} to use the file's names as they are, or `import NAME {s}` to use them as `NAME.something`", .{ quoted, colon, path }));
        return null;
    };
    var raw = head.path;
    // a quoted path: spaces in a nameless import
    if (raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"') raw = raw[1 .. raw.len - 1];
    const path = parseImportPath(p, raw, col) orelse return null;
    return .{ .name = head.name orelse "", .silent = head.name == null, .path = path, .line = p.lineNo(), .col = col };
}

/// The path of an import: the rest of the line, as it is (spaces included),
/// ending in `.yum`.
fn parseImportPath(p: *Parser, rest: []const u8, col: u32) ?[]const u8 {
    if (rest.len == 0) {
        p.err(col, "expected the path of a .yum file, as in `import cave cave.yum`");
        return null;
    }
    if (rest[0] == '"') {
        p.err(col, u.fmt("quotes go around the whole path: `\"{s}\"`", .{std.mem.trim(u8, rest, "\"")}));
        return null;
    }
    if (!u.endsWith(rest, ".yum")) {
        if (std.mem.indexOfScalar(u8, std.fs.path.basename(rest), '.') == null) {
            p.err(col, u.fmt("write the whole file name: `{s}.yum`", .{rest}));
        } else p.err(col, u.fmt("`{s}` is not a .yum file; only Yum files can be imported (use `deps` in .yumconfig for libraries)", .{rest}));
        return null;
    }
    return rest;
}

test "no assignment in conditions, ambiguous precedence, import paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;

    var d: ast.Diags = .{};
    const file = parse("t.yum", "import abc abc.yum\nimport x  lib/x.yum\nimport pics my pictures/pics.yum\nimport ../m.yum\nimport \"my lib/q.yum\"\npriv LIMIT :: 3;\npriv int helper() {\n    <- 1;\n}\nint open() {\n    <- 2;\n}\npriv struct P { int x }\nmain {\n    xs := [1];\n    if xs.len == 1 && \"a = b\" == \"a = b\" {\n        print(xs.len);\n    }\n}\n", &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    try T.expectEqualStrings("abc.yum", file.imports[0].path);
    try T.expectEqualStrings("lib/x.yum", file.imports[1].path);
    try T.expectEqualStrings("my pictures/pics.yum", file.imports[2].path);
    try T.expectEqualStrings("../m.yum", file.imports[3].path);
    try T.expectEqualStrings("abc", file.imports[0].name);
    try T.expectEqualStrings("x", file.imports[1].name);
    try T.expectEqualStrings("pics", file.imports[2].name);
    try T.expect(file.imports[3].silent and !file.imports[0].silent);
    try T.expectEqualStrings("my lib/q.yum", file.imports[4].path);
    // `priv` marks only the declaration on its line
    try T.expect(file.consts[0].is_priv);
    try T.expect(file.fns[0].is_priv and !file.fns[1].is_priv and !file.fns[2].is_priv);
    try T.expect(file.types[0].is_priv);

    // `import NAME PATH` or `import PATH`, the path ending in .yum; the old `:` forms get a hint
    for ([_][]const u8{ "import abc: abc.yum", "import: lib/x.yum", "import abc", "import m mathx", "import abc abc.txt", "import", "silent import abc.yum", "priv import: x.yum", "import \"lib/x.yum" }) |line| {
        var d2: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("{s}\nmain {{\n    print(1);\n}}\n", .{line}), &d2);
        try T.expectEqual(@as(usize, 1), d2.list.items.len);
    }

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
    for ([_][]const u8{ "a & b == c", "1 << n - 1", "a xor b + c", "x orelse y == z", "x orelse y + 1", "a orelse b and c", "a << 1 & m", "-a & b == 0" }) |bad| {
        var d4: ast.Diags = .{};
        _ = parse("t.yum", u.fmt("main {{\n    n := {s};\n}}\n", .{bad}), &d4);
        try T.expectEqual(@as(usize, 1), d4.list.items.len);
        try T.expectEqualStrings("E037", d4.list.items[0].code);
    }
    // ... and these don't
    for ([_][]const u8{ "(a & b) == c", "a & (b == c)", "(1 << n) - 1", "a & b & c", "a + b * c - d % e", "a < b && c or d", "x orelse y orelse z", "(x orelse y) == z", "x orelse (y + 1)", "a & b", "a << 2", "a ^ b + c", "a xor b xor c" }) |good| {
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
    const file = parse("t.yum", "?int find([int] xs, int want) {\n    for i in 0..xs.len {\n        if xs[i] == want {\n            <- i;\n        }\n    }\n    <- null;\n}\n\nmain {\n    xs := [4, 8];\n    ?int none = null;\n    print(find(xs, 8) orelse -1);\n    if none == null {\n        print(none orelse find(xs, 4) orelse 0);\n    }\n}\n", &d);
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

/// `int`, `str`, `u8`, ...: a type yumc knows by itself.
fn isBuiltinType(s: []const u8) bool {
    for ([_][]const u8{ "str", "int", "float", "bool" }) |t| if (u.eql(s, t)) return true;
    for (ast.sized_ints) |t| if (u.eql(s, t)) return true;
    return false;
}
