//! Line-oriented recursive-descent parser for Yum (SPEC.md sections 2-5).
//! Statements end at the end of a line, so the parser walks lines and only
//! drops to character level for expressions and `explicit` blocks.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const Parser = struct {
    lines: [][]const u8,
    i: usize = 0,
    diags: *ast.Diags,
    /// Set when a block ended on `} else ...`: the text after `}`.
    pending_else: ?[]const u8 = null,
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

pub fn parse(path: []const u8, source: []const u8, diags: *ast.Diags) ast.File {
    return parseAt(path, source, 0, diags);
}

/// Parse one file of a project whose lines are numbered from `base + 1`.
pub fn parseAt(path: []const u8, source: []const u8, base: u32, diags: *ast.Diags) ast.File {
    var p: Parser = .{ .lines = u.splitLines(source), .diags = diags, .base = base };
    var imports: std.ArrayList(ast.Import) = .empty;
    var fns: std.ArrayList(ast.Fn) = .empty;
    var lets: std.ArrayList(ast.Let) = .empty;
    var attrs: std.ArrayList(ast.Attr) = .empty;
    var types: std.ArrayList(ast.TypeDecl) = .empty;
    var consts: std.ArrayList(ast.Const) = .empty;

    while (p.i < p.lines.len) {
        const raw = p.lines[p.i];
        const t = u.trim(stripComment(raw));
        const col = firstCol(raw);
        if (t.len == 0) {
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "fn")) {
            if (parseFn(&p, t, col)) |f| u.append(ast.Fn, &fns, f);
            continue;
        }
        if (u.startsWithWord(t, "import")) {
            if (parseImport(&p, t, col)) |im| u.append(ast.Import, &imports, im);
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "let")) {
            if (parseLet(&p, t, col)) |l| u.append(ast.Let, &lets, l);
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "const")) {
            if (parseConst(&p, t, col)) |k| u.append(ast.Const, &consts, k);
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
        p.err(col, "expected `fn`, `import`, `let`, `const`, `struct`, `enum`, `union`, `type` or `~` at the top level");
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

/// `fn name(a: T, b: T) -> R {` ... `}`
fn parseFn(p: *Parser, t: []const u8, col: u32) ?ast.Fn {
    const line = p.lineNo();
    var s = u.trim(t[2..]);
    var n: usize = 0;
    while (n < s.len and u.isIdentChar(s[n])) n += 1;
    const name = s[0..n];
    if (!u.isIdent(name)) {
        p.err(col, "expected a function name after `fn`");
        p.i += 1;
        return null;
    }
    s = u.trim(s[n..]);
    if (s.len == 0 or s[0] != '(') {
        p.err(col, u.fmt("expected `(` after `fn {s}`", .{name}));
        p.i += 1;
        return null;
    }
    const close = std.mem.indexOfScalar(u8, s, ')') orelse {
        p.err(col, "missing `)` in the function header");
        p.i += 1;
        return null;
    };

    var params: std.ArrayList(ast.Param) = .empty;
    const inner = u.trim(s[1..close]);
    if (inner.len > 0) {
        var it = std.mem.splitScalar(u8, inner, ',');
        while (it.next()) |part| {
            const ps = u.trim(part);
            const colon = std.mem.indexOfScalar(u8, ps, ':');
            if (colon == null or !u.isIdent(u.trim(ps[0..colon.?])) or u.trim(ps[colon.? + 1 ..]).len == 0) {
                p.err(col, u.fmt("bad parameter `{s}`: expected `name: type`", .{ps}));
                continue;
            }
            u.append(ast.Param, &params, .{
                .name = u.trim(ps[0..colon.?]),
                .ty = u.trim(ps[colon.? + 1 ..]),
                .line = line,
                .col = col,
            });
        }
    }

    var rest = u.trim(s[close + 1 ..]);
    var ret_type: ?[]const u8 = null;
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.err(col, "function header must end with `{`");
        p.i += 1;
        return null;
    }
    rest = u.trim(rest[0 .. rest.len - 1]);
    if (u.startsWith(rest, "->")) {
        const ty = u.trim(rest[2..]);
        if (ty.len == 0) p.err(col, "expected a type after `->`") else ret_type = ty;
    } else if (rest.len > 0) {
        p.err(col, u.fmt("unexpected `{s}` in the function header", .{rest}));
    }

    p.i += 1;
    const body = parseBlock(p, line, u.fmt("fn {s}", .{name}), false);
    return .{
        .name = name,
        .params = params.toOwnedSlice(u.gpa) catch u.oom(),
        .ret_type = ret_type,
        .body = body,
        .line = line,
        .col = col,
        .end_line = p.base + @as(u32, @intCast(p.i)),
    };
}

/// `let name: Type [= value] [| description]`: a global variable.
fn parseLet(p: *Parser, t: []const u8, col: u32) ?ast.Let {
    var s = u.trim(t[3..]);
    var desc: ?[]const u8 = null;
    if (findTopChar(s, '|')) |bar| {
        desc = u.trim(s[bar + 1 ..]);
        s = u.trim(s[0..bar]);
    }
    s = dropSemicolon(s);
    var value: ?ast.Expr = null;
    if (findAssign(s)) |eq| {
        const vtext = u.trim(s[eq + 1 ..]);
        const vcol = col + 4 + @as(u32, @intCast(eq + 1));
        value = parseWholeExpr(p, vtext, p.lineNo(), vcol) orelse return null;
        s = u.trim(s[0..eq]);
    }
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse {
        p.err(col, "expected `let name: Type`: globals always have a type");
        return null;
    };
    const name = u.trim(s[0..colon]);
    const ty = u.trim(s[colon + 1 ..]);
    if (!u.isIdent(name) or ty.len == 0) {
        p.err(col, "expected `let name: Type`");
        return null;
    }
    return .{ .name = name, .ty = ty, .desc = desc, .value = value, .line = p.lineNo(), .col = col };
}

/// `const NAME: Type = value`
fn parseConst(p: *Parser, t: []const u8, col: u32) ?ast.Const {
    const s = dropSemicolon(u.trim(t[5..]));
    const eq = findAssign(s) orelse {
        p.err(col, "expected `const NAME: Type = value`");
        return null;
    };
    const head = u.trim(s[0..eq]);
    const colon = std.mem.indexOfScalar(u8, head, ':') orelse {
        p.err(col, "expected `const NAME: Type = value`: constants always have a type");
        return null;
    };
    const name = u.trim(head[0..colon]);
    const ty = u.trim(head[colon + 1 ..]);
    if (!u.isIdent(name) or ty.len == 0) {
        p.err(col, "expected `const NAME: Type = value`");
        return null;
    }
    const vcol = col + 6 + @as(u32, @intCast(eq + 1));
    const value = parseWholeExpr(p, u.trim(s[eq + 1 ..]), p.lineNo(), vcol) orelse return null;
    return .{ .name = name, .ty = ty, .value = value, .line = p.lineNo(), .col = col };
}

/// `~ key: value`
fn parseAttr(p: *Parser, t: []const u8, col: u32) ?ast.Attr {
    const s = dropSemicolon(u.trim(t[1..]));
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse {
        p.err(col, "expected `~ key: value`");
        return null;
    };
    const key = u.trim(s[0..colon]);
    if (!u.isIdent(key)) {
        p.err(col, "attribute key must be a single word, as in `~ style: dark`");
        return null;
    }
    return .{ .key = key, .value = u.trim(s[colon + 1 ..]), .line = p.lineNo(), .col = col };
}

/// Parse statements until the matching `}` line, which is consumed.
fn parseBlock(p: *Parser, open_line: u32, what: []const u8, allow_else: bool) []ast.Stmt {
    var list: std.ArrayList(ast.Stmt) = .empty;
    while (p.i < p.lines.len) {
        const raw = p.lines[p.i];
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
        if (t[0] == '}' and u.startsWithWord(u.trim(t[1..]), "else")) {
            p.i += 1;
            if (allow_else) {
                p.pending_else = u.trim(t[1..]);
            } else {
                p.diags.err("E001", line, col, "`else` without a matching `if`");
            }
            return list.toOwnedSlice(u.gpa) catch u.oom();
        }
        if (u.startsWithWord(t, "else")) {
            p.err(col, "put `else` on the same line as the closing brace: `} else {`");
            p.i += 1;
            continue;
        }
        if (u.startsWithWord(t, "import") and !u.startsWith(u.trim(t[6..]), "=")) {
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
        if (u.startsWithWord(t, "if")) {
            p.i += 1;
            if (parseIfTail(p, t[2..], line, col)) |stmt| u.append(ast.Stmt, &list, .{ .@"if" = stmt });
            continue;
        }

        if (t[0] == '|') {
            var text = dropSemicolon(u.trim(t[1..]));
            var has_block = false;
            if (text.len > 0 and text[text.len - 1] == '{') {
                text = u.trimRight(text[0 .. text.len - 1]);
                has_block = true;
            }
            p.i += 1;
            if (has_block and text.len == 0) {
                parseProse(p, line, &list);
                continue;
            }
            const children = if (has_block) parseBlock(p, line, "the `|` block", false) else &[_]ast.Stmt{};
            u.append(ast.Stmt, &list, .{ .intent = .{
                .text = text,
                .line = line,
                .col = col,
                .children = children,
                .has_block = has_block,
            } });
        } else if (u.startsWithWord(t, "explicit")) {
            if (parseExplicit(p, col)) |e| u.append(ast.Stmt, &list, .{ .explicit = e });
        } else if (t[0] == '<') {
            const rest = dropSemicolon(u.trim(t[1..]));
            var value: ?ast.Expr = null;
            if (rest.len > 0) {
                value = parseWholeExpr(p, rest, line, col + 2) orelse {
                    p.i += 1;
                    continue;
                };
            }
            u.append(ast.Stmt, &list, .{ .ret = .{ .value = value, .line = line, .col = col } });
            p.i += 1;
        } else if (t[0] == '~') {
            if (parseAttr(p, t, col)) |a| u.append(ast.Stmt, &list, .{ .attr = a });
            p.i += 1;
        } else if (u.startsWithWord(t, "var")) {
            if (parseVar(p, t, line, col)) |b| u.append(ast.Stmt, &list, .{ .bind = b });
            p.i += 1;
        } else if (u.startsWithWord(t, "match")) {
            if (parseMatch(p, t, line, col)) |m| u.append(ast.Stmt, &list, .{ .match = m });
        } else if (parseAssign(p, t, line, col)) |maybe| {
            if (maybe) |a| u.append(ast.Stmt, &list, .{ .assign = a });
            p.i += 1;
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
        } else if (bindTarget(t)) |bt| {
            const rest = dropSemicolon(u.trim(t[bt.value_at..]));
            const value_col = col + @as(u32, @intCast(bt.value_at));
            if (rest.len == 0) {
                p.err(col, u.fmt("expected a value after `{s} =`", .{bt.name}));
            } else if (parseWholeExpr(p, rest, line, value_col)) |e| {
                u.append(ast.Stmt, &list, .{ .bind = .{ .name = bt.name, .ty = bt.ty, .value = e, .line = line, .col = col } });
            }
            p.i += 1;
        } else if (u.isIdentStart(t[0])) {
            if (parseWholeExpr(p, dropSemicolon(t), line, col)) |e| {
                if (e.kind == .call) {
                    u.append(ast.Stmt, &list, .{ .call = e.call.?.* });
                } else {
                    p.err(col, u.fmt("`{s}` is not a statement; did you mean `| {s}`?", .{ t, t }));
                }
            }
            p.i += 1;
        } else {
            p.err(col, "expected a statement: `| intent`, `if`, `explicit {`, `<`, a binding, a call, `~ key: value` or `law`");
            p.i += 1;
        }
    }
    p.diags.err("E001", open_line, 1, u.fmt("missing `}}` to close {s}", .{what}));
    return list.toOwnedSlice(u.gpa) catch u.oom();
}

/// The rest of an `if` line after the keyword: `cond {`. The line itself has
/// already been consumed. Parses the blocks and any `else if` / `else` chain.
fn parseIfTail(p: *Parser, after_if: []const u8, line: u32, col: u32) ?ast.If {
    const rest = dropSemicolon(u.trim(after_if));
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, "an `if` line must end with `{`");
        return null;
    }
    const cond_text = u.trimRight(rest[0 .. rest.len - 1]);
    var cond: ?ast.Cond = null;
    if (cond_text.len == 0) {
        p.diags.err("E001", line, col, "expected a condition after `if`");
    } else if (cond_text[0] == '|') {
        const prose = u.trim(cond_text[1..]);
        if (prose.len == 0) p.diags.err("E011", line, col, "empty `|` condition: say when this should happen") else cond = .{ .prose = prose };
    } else {
        if (parseWholeExpr(p, cond_text, line, col + 3)) |e| cond = .{ .expr = e };
    }

    const then = parseBlock(p, line, "the `if` block", true);
    var else_body: ?[]const ast.Stmt = null;
    if (p.pending_else) |pe| {
        p.pending_else = null;
        const else_line = p.lineNo() - 1;
        const after_else = u.trim(pe["else".len..]);
        if (u.eql(after_else, "{")) {
            else_body = parseBlock(p, else_line, "the `else` block", false);
        } else if (u.startsWithWord(after_else, "if")) {
            if (parseIfTail(p, after_else[2..], else_line, col)) |nested| {
                var chained = nested;
                chained.chained = true;
                const one = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
                one[0] = .{ .@"if" = chained };
                else_body = one;
            }
        } else {
            p.diags.err("E001", else_line, col, "expected `} else {` or `} else if condition {`");
        }
    }
    const c = cond orelse return null;
    return .{ .cond = c, .then = then, .else_body = else_body, .line = line, .col = col };
}

/// `explicit [lang] { raw }`. The raw text may span lines; braces are counted,
/// skipping strings, character literals and `//` comments.
fn parseExplicit(p: *Parser, col: u32) ?ast.Explicit {
    const start_line = p.lineNo();
    const raw_line = p.lines[p.i];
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

const BindTarget = struct { name: []const u8, ty: ?[]const u8, value_at: usize };

/// Recognise the left side of `name = ...`, `name: T = ...` or `_ = ...`.
fn bindTarget(t: []const u8) ?BindTarget {
    if (t.len == 0 or !u.isIdentStart(t[0])) return null;
    var k: usize = 0;
    while (k < t.len and u.isIdentChar(t[k])) k += 1;
    const name = t[0..k];
    while (k < t.len and t[k] == ' ') k += 1;
    var ty: ?[]const u8 = null;
    if (k < t.len and t[k] == ':') {
        const eq = std.mem.indexOfScalarPos(u8, t, k, '=') orelse return null;
        ty = u.trim(t[k + 1 .. eq]);
        if (ty.?.len == 0) return null;
        k = eq;
    }
    if (k >= t.len or t[k] != '=') return null;
    if (k + 1 < t.len and t[k + 1] == '=') return null; // `==` is not a binding
    return .{ .name = name, .ty = ty, .value_at = k + 1 };
}

// ---- expressions ------------------------------------------------------------

const ExprParser = struct {
    s: []const u8,
    pos: usize = 0,
    line: u32,
    col: u32,
    failed: ?[]const u8 = null,

    fn skipSpace(e: *ExprParser) void {
        while (e.pos < e.s.len and (e.s[e.pos] == ' ' or e.s[e.pos] == '\t')) e.pos += 1;
    }

    fn fail(e: *ExprParser, msg: []const u8) ?ast.Expr {
        if (e.failed == null) e.failed = msg;
        return null;
    }

    // Precedence, lowest first: => (implies), or, and, comparison, + -, * / %, unary (not, -).
    const cmp_level = 3;
    const levels = [_][]const []const u8{
        &.{"=>"},
        &.{"or"},
        &.{"and"},
        &.{ "==", "!=", "<=", ">=", "<", ">" },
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
            return op;
        }
        return null;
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
            const op = e.matchOp(level) orelse break;
            e.pos += op.len;
            const right = e.binary(level + 1) orelse return null;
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
            return .{ .kind = .ident, .text = name };
        }
        return e.fail(u.fmt("unexpected `{c}`", .{ch}));
    }
};

/// Parse `s` as one expression that must use up the whole string.
fn parseWholeExpr(p: *Parser, s: []const u8, line: u32, col: u32) ?ast.Expr {
    var e: ExprParser = .{ .s = s, .line = line, .col = col };
    const result = e.expr();
    if (result) |r| {
        e.skipSpace();
        if (e.pos == s.len) return r;
        p.diags.err("E001", line, col + @as(u32, @intCast(e.pos)), u.fmt("unexpected `{s}` after the expression; for plain language use `|`", .{s[e.pos..]}));
        return null;
    }
    p.diags.err("E001", line, col + @as(u32, @intCast(e.pos)), e.failed orelse "bad expression");
    return null;
}

test "parse idea-style file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const src =
        \\fn f(text: str) -> bool {
        \\    explicit {
        \\        text = "{";
        \\    }
        \\    | print text // comment
        \\    < true
        \\}
        \\fn main() {
        \\    ~ style: 3D // mood
        \\    | loop {
        \\        f("x");
        \\    }
        \\    <
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parse("t.yum", src, &d);
    try std.testing.expectEqual(@as(usize, 0), d.list.items.len);
    try std.testing.expectEqual(@as(usize, 2), file.fns.len);
    try std.testing.expectEqualStrings("print text", file.fns[0].body[1].intent.text);
    try std.testing.expect(std.mem.indexOf(u8, file.fns[0].body[0].explicit.raw, "text = \"{\";") != null);
    try std.testing.expectEqualStrings("3D", file.fns[1].body[0].attr.value);
    try std.testing.expectEqualStrings("f", file.fns[1].body[1].intent.children[0].call.name);
}

/// Inside `| { ... }` every line is a `|` line without the bar. `text {`
/// opens a nested prose block; `~ key: value` and `explicit {` still work.
/// The lines become ordinary intents in `list`, so the result is the same as
/// writing `|` in front of each line.
fn parseProse(p: *Parser, open_line: u32, list: *std.ArrayList(ast.Stmt)) void {
    while (p.i < p.lines.len) {
        const raw = p.lines[p.i];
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
        if (u.startsWithWord(t, "explicit") and t[t.len - 1] == '{') {
            if (parseExplicit(p, col)) |e| u.append(ast.Stmt, list, .{ .explicit = e });
            continue;
        }
        var text = dropSemicolon(t);
        var text_col = col;
        if (text[0] == '|') {
            text = u.trim(text[1..]);
            text_col = col + 2;
        }
        var has_block = false;
        if (text.len > 0 and text[text.len - 1] == '{') {
            text = u.trimRight(text[0 .. text.len - 1]);
            has_block = true;
        }
        p.i += 1;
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
            .text_col = text_col,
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
        if (prev == '=' or prev == '<' or prev == '>' or prev == '!') {
            from = i + 1;
            continue;
        }
        return i;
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
/// line or several. Items are separated by commas or new lines.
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
    var items: std.ArrayList(struct { line: u32, col: u32, text: []const u8 }) = .empty;
    var body = s[1..];
    var closed = false;
    while (true) {
        const close = findTopChar(body, '}');
        const part = if (close) |c| body[0..c] else body;
        var parts: std.ArrayList([]const u8) = .empty;
        splitItems(part, &parts);
        for (parts.items) |it| u.append(@TypeOf(items.items[0]), &items, .{ .line = p.lineNo(), .col = col, .text = it });
        p.i += 1;
        if (close != null) {
            closed = true;
            break;
        }
        if (p.i >= p.lines.len) break;
        body = u.trim(stripComment(p.lines[p.i]));
    }
    if (!closed) {
        p.diags.err("E001", line, col, u.fmt("missing `}}` to close `{s} {s}`", .{ kw, name }));
        return null;
    }
    var fields: std.ArrayList(ast.Field) = .empty;
    for (items.items) |it| {
        var text = it.text;
        var f: ast.Field = .{ .name = "", .line = it.line, .col = it.col };
        if (findTopChar(text, '|')) |bar| {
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
        if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
            f.name = u.trim(text[0..colon]);
            f.ty = u.trim(text[colon + 1 ..]);
            if (kind == .@"enum") {
                p.diags.err("E001", it.line, it.col, u.fmt("enum values have no type: write just `{s}`", .{f.name}));
                continue;
            }
        } else {
            f.name = text;
            if (kind == .@"struct") {
                p.diags.err("E001", it.line, it.col, u.fmt("struct field `{s}` needs a type: `{s}: Type`", .{ text, text }));
                continue;
            }
        }
        if (!u.isIdent(f.name)) {
            p.diags.err("E001", it.line, it.col, u.fmt("expected a name, got `{s}`", .{f.name}));
            continue;
        }
        u.append(ast.Field, &fields, f);
    }
    return .{ .kind = kind, .name = name, .fields = fields.items, .line = line, .col = col };
}

/// `var name[: T] = value`
fn parseVar(p: *Parser, t: []const u8, line: u32, col: u32) ?ast.Bind {
    const s = dropSemicolon(u.trim(t[3..]));
    const eq = findAssign(s) orelse {
        p.err(col, "expected `var name = value`: a variable always starts with a value");
        return null;
    };
    const head = u.trim(s[0..eq]);
    var name = head;
    var ty: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, head, ':')) |colon| {
        name = u.trim(head[0..colon]);
        ty = u.trim(head[colon + 1 ..]);
    }
    if (!u.isIdent(name)) {
        p.err(col, "expected `var name = value`");
        return null;
    }
    const vcol = col + 4 + @as(u32, @intCast(eq + 1));
    const value = parseWholeExpr(p, u.trim(s[eq + 1 ..]), line, vcol) orelse return null;
    return .{ .name = name, .ty = ty, .value = value, .line = line, .col = col, .mutable = true };
}

/// `a.b = v` or `x += v` (plain `x = v` is a binding, decided by the checker).
fn parseAssign(p: *Parser, t: []const u8, line: u32, col: u32) ??ast.Assign {
    const s = dropSemicolon(t);
    const eq = findAssign(s) orelse return null;
    var op: []const u8 = "=";
    var lhs_end = eq;
    if (eq > 0 and std.mem.indexOfScalar(u8, "+-*/%", s[eq - 1]) != null) {
        op = s[eq - 1 .. eq + 1];
        lhs_end = eq - 1;
    }
    const lhs = u.trim(s[0..lhs_end]);
    if (findTopChar(lhs, ':') != null) return null; // `name: T = v` is a typed binding
    const is_path = std.mem.indexOfScalar(u8, lhs, '.') != null or std.mem.indexOfScalar(u8, lhs, '[') != null;
    if (u.eql(op, "=") and !is_path) return null;
    if (lhs.len == 0 or !u.isIdentStart(lhs[0])) return null;
    const target = parseWholeExpr(p, lhs, line, col) orelse return @as(?ast.Assign, null);
    if (target.kind != .ident and target.kind != .field and target.kind != .index) {
        p.err(col, u.fmt("can't assign to `{s}`", .{lhs}));
        return @as(?ast.Assign, null);
    }
    const vcol = col + @as(u32, @intCast(eq + 1));
    const value = parseWholeExpr(p, u.trim(s[eq + 1 ..]), line, vcol) orelse return @as(?ast.Assign, null);
    return @as(?ast.Assign, .{ .target = target, .op = op, .value = value, .line = line, .col = col });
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
        const raw = p.lines[p.i];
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
        const body = parseBlock(p, cline, u.fmt("the `{s}` case", .{name}), false);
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
    const cond_text = u.trimRight(rest[0 .. rest.len - 1]);
    var cond: ?ast.Cond = null;
    if (cond_text.len == 0) {
        p.diags.err("E001", line, col, "expected a condition after `while` (use `while true {` to loop until `break`)");
    } else if (cond_text[0] == '|') {
        const prose = u.trim(cond_text[1..]);
        if (prose.len == 0) p.diags.err("E011", line, col, "empty `|` condition: say how long to loop") else cond = .{ .prose = prose };
    } else if (parseWholeExpr(p, cond_text, line, col + 6)) |e| cond = .{ .expr = e };
    const body = parseBlock(p, line, "the `while` block", false);
    return .{ .cond = cond orelse return null, .body = body, .line = line, .col = col };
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

/// The rest of a `for` line: `x in list {` or `i in lo..hi {`.
fn parseFor(p: *Parser, after: []const u8, line: u32, col: u32) ?ast.For {
    const rest = dropSemicolon(u.trim(after));
    const bad = "expected `for name in list {` or `for i in 0..10 {`";
    if (rest.len == 0 or rest[rest.len - 1] != '{') {
        p.diags.err("E001", line, col, bad);
        _ = parseBlock(p, line, "the `for` block", false);
        return null;
    }
    const head = u.trimRight(rest[0 .. rest.len - 1]);
    var n: usize = 0;
    while (n < head.len and u.isIdentChar(head[n])) n += 1;
    const name = head[0..n];
    const after_name = u.trim(head[n..]);
    if (name.len == 0 or !u.startsWithWord(after_name, "in")) {
        p.diags.err("E001", line, col, bad);
        _ = parseBlock(p, line, "the `for` block", false);
        return null;
    }
    const iter_text = u.trim(after_name[2..]);
    const iter_col = col + @as(u32, @intCast(4 + n + 4));
    var iter: ?ast.Expr = null;
    var end: ?ast.Expr = null;
    if (findRange(iter_text)) |dots| {
        iter = parseWholeExpr(p, u.trim(iter_text[0..dots]), line, iter_col);
        end = parseWholeExpr(p, u.trim(iter_text[dots + 2 ..]), line, iter_col);
        if (end == null) iter = null;
    } else iter = parseWholeExpr(p, iter_text, line, iter_col);
    const body = parseBlock(p, line, "the `for` block", false);
    return .{ .name = name, .iter = iter orelse return null, .range_end = end, .body = body, .line = line, .col = col };
}

/// `import "path/file.yum"` or `import name` (the file `name.yum` next to this one).
fn parseImport(p: *Parser, t: []const u8, col: u32) ?ast.Import {
    const rest = dropSemicolon(u.trim(t["import".len..]));
    const bad = "expected `import \"file.yum\"` or `import name`";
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
    for (rest) |ch| if (!u.isIdentChar(ch)) {
        p.err(col, bad);
        return null;
    };
    return .{ .path = u.fmt("{s}.yum", .{rest}), .line = p.lineNo(), .col = col };
}
