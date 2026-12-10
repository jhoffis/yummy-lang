//! Prose that yumc compiles itself (SPEC.md 8.3c).
//!
//! Some `|` lines are code written as a sentence: `| add $steps to $score`,
//! `if | $hp is below 0 {`. yumc turns those into Yum code here, before any
//! AI is asked, so they cost nothing and give the same code every build.
//!
//! It only does so when nothing is left to guess:
//!   - every operand is a `$` reference, a number, a quoted string, `true`,
//!     `false` or `null`. A bare word (`print hello`) could be a name or a
//!     word, so it goes to the AI;
//!   - every other word belongs to one template, and the whole line matches
//!     it (`print $text in red` has two words left over: the AI);
//!   - the types fit the template (`add $x to $list` appends only when the
//!     list holds what `$x` is).
//! Anything else returns null and stays a hole.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const refs = @import("refs.zig");
const emit = @import("emit.zig");
const parser = @import("parser.zig");

const Lit = enum { none, int, float, str, bool, null };

/// A value in a sentence: what it is as Yum code, and its type.
const Operand = struct {
    /// Yum expression.
    text: []const u8,
    /// Yum type (`int` for a whole number, `float` for one with a point).
    ty: []const u8 = "",
    lit: Lit = .none,
    /// Can be assigned: a local that isn't a constant, a global, or a field of one.
    lvalue: bool = false,
    /// A `$function`: only `call` takes it.
    func: ?*const ast.Fn = null,
};

const Token = union(enum) {
    word: []const u8,
    comma,
    operand: Operand,
};

fn baseOf(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

fn isNum(t: []const u8) bool {
    return ast.isInt(t) or u.eql(t, "float");
}

fn isEnum(file: ast.File, t: []const u8) bool {
    const td = ast.findType(file, t) orelse return false;
    return td.kind == .@"enum";
}

fn listElem(t: []const u8) ?[]const u8 {
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') return u.trim(t[1 .. t.len - 1]);
    return null;
}

/// A plain value: not a function, not `null`, and of a type that isn't
/// optional or failing.
fn isValue(o: Operand) bool {
    return o.func == null and o.lit != .null and o.ty.len > 0 and o.ty[0] != '?' and o.ty[0] != '!';
}

/// Can `src` be stored in (or compared with) something of type `dst`?
fn fits(dst: []const u8, src: Operand) bool {
    if (!isValue(src)) return false;
    if (src.lit == .int) return isNum(dst);
    if (src.lit == .float) return u.eql(dst, "float");
    if (ast.isInt(dst) and ast.isInt(src.ty)) return ast.unify(dst, src.ty) != null;
    return u.eql(dst, src.ty);
}

/// What a `$name.field` is as an operand, or null when it can't be one.
fn refOperand(cx: *emit.Cx, r: refs.Ref) ?Operand {
    var lvalue = false;
    const t: refs.Target = if (cx.lookup(r.root)) |v| blk: {
        lvalue = v.mutable;
        break :blk .{ .kind = if (cx.isParam(r.root) != null) .param else .local, .name = r.root, .ty = v.ty };
    } else refs.global(cx.file, r.root) orelse return null;
    var text: u.Str = .empty;
    u.put(&text, r.root);
    for (r.path) |p| u.putf(&text, ".{s}", .{p});
    switch (t.kind) {
        .function => return if (r.path.len == 0) .{ .text = text.items, .func = cx.file.findFn(r.root).? } else null,
        .type => {
            // `$Color.red`: an enum value (a union variant may need a payload)
            if (r.path.len != 1 or !isEnum(cx.file, r.root)) return null;
            if (ast.findType(cx.file, r.root).?.field(r.path[0]) == null) return null;
            return .{ .text = text.items, .ty = r.root };
        },
        .global => lvalue = true,
        .constant => lvalue = false,
        .local, .param => {},
    }
    // every step of the path must be a plain struct field (or a final `.len`):
    // nothing optional on the way
    var i: usize = 0;
    while (i <= r.path.len) : (i += 1) {
        const w = refs.walk(cx.file, t, r.path[0..i]);
        if (w.bad != null) return null;
        const ty = w.ty orelse return null;
        if (u.eql(ty, "?")) return null;
        if (i == r.path.len) {
            const is_len = r.path.len > 0 and u.eql(r.path[r.path.len - 1], "len") and u.eql(ty, "int") and
                !u.eql(refs.walk(cx.file, t, r.path[0 .. r.path.len - 1]).ty orelse "", "int");
            return .{ .text = text.items, .ty = baseOf(ty), .lvalue = lvalue and !is_len };
        }
        if (ty.len > 0 and (ty[0] == '?' or ty[0] == '!')) return null;
    }
    return null;
}

/// The sentence as words and operands, or null if something in it can't be read.
fn tokenize(cx: *emit.Cx, text_in: []const u8) ?[]const Token {
    var text = u.trim(text_in);
    // the full stop that ends the sentence
    while (text.len > 0 and (text[text.len - 1] == '.' or text[text.len - 1] == '!')) text = u.trimRight(text[0 .. text.len - 1]);
    var out: std.ArrayList(Token) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const before = out.items.len;
        const ch = text[i];
        if (ch == ' ' or ch == '\t') {
            i += 1;
        } else if (ch == ',') {
            u.append(Token, &out, .comma);
            i += 1;
        } else if (ch == '"') {
            var end = i + 1;
            while (end < text.len and text[end] != '"') : (end += 1) {
                if (text[end] == '\\') return null; // escapes: leave them to someone who reads them
            }
            if (end >= text.len) return null;
            u.append(Token, &out, .{ .operand = .{ .text = text[i .. end + 1], .ty = "str", .lit = .str } });
            i = end + 1;
        } else if (ch == '$') {
            if (i + 1 < text.len and text[i + 1] == '$') return null;
            const found = refs.scan(text[i..]);
            if (found.len == 0 or found[0].start != 0) return null;
            u.append(Token, &out, .{ .operand = refOperand(cx, found[0]) orelse return null });
            i += found[0].len;
        } else if (std.ascii.isDigit(ch) or (ch == '-' and i + 1 < text.len and std.ascii.isDigit(text[i + 1]))) {
            var end = i + 1;
            var dots: usize = 0;
            while (end < text.len and (std.ascii.isDigit(text[end]) or (text[end] == '.' and end + 1 < text.len and std.ascii.isDigit(text[end + 1])))) : (end += 1) {
                if (text[end] == '.') dots += 1;
            }
            if (dots > 1) return null;
            u.append(Token, &out, .{ .operand = .{ .text = text[i..end], .ty = if (dots == 1) "float" else "int", .lit = if (dots == 1) .float else .int } });
            i = end;
        } else {
            var end = i;
            while (end < text.len and text[end] != ' ' and text[end] != '\t' and text[end] != ',') end += 1;
            const word = u.dupe(text[i..end]);
            for (word) |*c| c.* = std.ascii.toLower(c.*);
            for (word) |c| if (!std.ascii.isAlphabetic(c)) return null;
            i = end;
            if (u.eql(word, "the")) continue;
            if (u.eql(word, "true") or u.eql(word, "false")) {
                u.append(Token, &out, .{ .operand = .{ .text = word, .ty = "bool", .lit = .bool } });
            } else if (u.eql(word, "null")) {
                u.append(Token, &out, .{ .operand = .{ .text = "null", .lit = .null } });
            } else u.append(Token, &out, .{ .word = word });
        }
        // a value ends at a space, a comma or the end
        if (out.items.len > before and out.items[out.items.len - 1] == .operand and i < text.len and text[i] != ' ' and text[i] != '\t' and text[i] != ',') return null;
    }
    return out.items;
}

/// Does the sentence match `pattern`? `%` is one value, `%*` (last) is one or
/// more values separated by commas or `and`. The values are returned in order.
fn match(tokens: []const Token, pattern: []const u8) ?[]const Operand {
    var ops: std.ArrayList(Operand) = .empty;
    var ti: usize = 0;
    var parts = std.mem.tokenizeScalar(u8, pattern, ' ');
    while (parts.next()) |p| {
        if (u.eql(p, "%*")) {
            var want_value = true;
            while (ti < tokens.len) : (ti += 1) switch (tokens[ti]) {
                .operand => |o| {
                    if (!want_value) return null;
                    u.append(Operand, &ops, o);
                    want_value = false;
                },
                .comma => {
                    if (want_value) return null;
                    want_value = true;
                    // `a, b, and c`
                    if (ti + 1 < tokens.len and tokens[ti + 1] == .word and u.eql(tokens[ti + 1].word, "and")) ti += 1;
                },
                .word => |w| {
                    if (want_value or !u.eql(w, "and")) return null;
                    want_value = true;
                },
            };
            if (want_value) return null;
            continue;
        }
        if (ti >= tokens.len) return null;
        if (u.eql(p, "%")) {
            if (tokens[ti] != .operand) return null;
            u.append(Operand, &ops, tokens[ti].operand);
        } else if (tokens[ti] != .word or !u.eql(tokens[ti].word, p)) return null;
        ti += 1;
    }
    return if (ti == tokens.len) ops.items else null;
}

// ---- statements ----------------------------------------------------------------

const Act = enum { print, set, add, plus, plus_one, minus_from, minus, minus_one, times, div, append, clear, sort, reverse, call, call_with };

const stmt_patterns = [_]struct { []const u8, Act }{
    .{ "print %*", .print },
    .{ "set % to %", .set },
    .{ "add % to %", .add },
    .{ "increase % by %", .plus },
    .{ "increment % by %", .plus },
    .{ "raise % by %", .plus },
    .{ "increase %", .plus_one },
    .{ "increment %", .plus_one },
    .{ "subtract % from %", .minus_from },
    .{ "decrease % by %", .minus },
    .{ "decrement % by %", .minus },
    .{ "lower % by %", .minus },
    .{ "decrease %", .minus_one },
    .{ "decrement %", .minus_one },
    .{ "multiply % by %", .times },
    .{ "divide % by %", .div },
    .{ "append % to %", .append },
    .{ "push % to %", .append },
    .{ "push % onto %", .append },
    .{ "clear %", .clear },
    .{ "empty %", .clear },
    .{ "sort %", .sort },
    .{ "reverse %", .reverse },
    .{ "call %", .call },
    .{ "run %", .call },
    .{ "call % with %*", .call_with },
    .{ "run % with %*", .call_with },
};

/// `a op= b`, when `a` is a number that can be assigned and `b` fits it.
fn arith(a: Operand, op: []const u8, b: Operand) ?[]const u8 {
    if (!a.lvalue or !isValue(a) or !isNum(a.ty) or !fits(a.ty, b)) return null;
    return u.fmt("{s} {s} {s};", .{ a.text, op, b.text });
}

fn appendTo(list: Operand, item: Operand) ?[]const u8 {
    if (!list.lvalue or !isValue(list)) return null;
    const el = listElem(list.ty) orelse return null;
    if (!fits(el, item)) return null;
    return u.fmt("append({s}, {s});", .{ list.text, item.text });
}

fn listCall(name: []const u8, list: Operand, sortable: bool) ?[]const u8 {
    if (!list.lvalue or !isValue(list)) return null;
    const el = listElem(list.ty) orelse return null;
    if (sortable and !isNum(el) and !u.eql(el, "str")) return null;
    return u.fmt("{s}({s});", .{ name, list.text });
}

fn callOf(f: Operand, args: []const Operand) ?[]const u8 {
    const func = f.func orelse return null;
    // a value that comes back would be ignored (E012), and so would a failure
    if (func.ret_type != null or u.eql(func.name, "main") or args.len != func.params.len) return null;
    var s: u.Str = .empty;
    u.putf(&s, "{s}(", .{func.name});
    for (args, func.params, 0..) |a, p, i| {
        if (!fits(p.ty, a)) return null;
        u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", a.text });
    }
    u.put(&s, ");");
    return s.items;
}

/// The Yum statement a sentence means, as source text.
fn stmtText(cx: *emit.Cx, tokens: []const Token) ?[]const u8 {
    for (stmt_patterns) |sp| {
        const o = match(tokens, sp[0]) orelse continue;
        return switch (sp[1]) {
            .print => blk: {
                var s: u.Str = .empty;
                u.put(&s, "print(");
                for (o, 0..) |a, i| {
                    if (!isValue(a) or !(isNum(a.ty) or u.eql(a.ty, "str") or u.eql(a.ty, "bool") or isEnum(cx.file, a.ty))) return null;
                    u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", a.text });
                }
                u.put(&s, ");");
                break :blk s.items;
            },
            .set => if (o[0].lvalue and isValue(o[0]) and fits(o[0].ty, o[1])) u.fmt("{s} = {s};", .{ o[0].text, o[1].text }) else null,
            // `add 2 to $score` is arithmetic; `add $item to $list` appends
            .add => arith(o[1], "+=", o[0]) orelse appendTo(o[1], o[0]),
            .plus => arith(o[0], "+=", o[1]),
            .plus_one => if (ast.isInt(o[0].ty)) arith(o[0], "+=", .{ .text = "1", .ty = "int", .lit = .int }) else null,
            .minus_from => arith(o[1], "-=", o[0]),
            .minus => arith(o[0], "-=", o[1]),
            .minus_one => if (ast.isInt(o[0].ty)) arith(o[0], "-=", .{ .text = "1", .ty = "int", .lit = .int }) else null,
            .times => arith(o[0], "*=", o[1]),
            .div => arith(o[0], "/=", o[1]),
            .append => appendTo(o[1], o[0]),
            .clear => listCall("clear", o[0], false),
            .sort => listCall("sort", o[0], true),
            .reverse => listCall("reverse", o[0], false),
            .call => callOf(o[0], &.{}),
            .call_with => callOf(o[0], o[1..]),
        };
    }
    return null;
}

/// The statement a `|` line means, if yumc can tell by itself. `line` is
/// the Yum line it is on.
pub fn stmt(cx: *emit.Cx, text: []const u8, filler: []const []const u8, line: u32) ?ast.Stmt {
    const tokens = tokenize(cx, canon.stripFiller(text, filler)) orelse return null;
    if (tokens.len == 0) return null;
    const code = stmtText(cx, tokens) orelse return null;
    var d: ast.Diags = .{};
    const file = parser.parse("prose", u.fmt("yum_lowered {{\n    {s}\n}}\n", .{code}), &d);
    if (d.list.items.len != 0 or file.fns.len != 1 or file.fns[0].body.len != 1) return null;
    var s = file.fns[0].body[0];
    switch (s) {
        .assign => |*a| a.line = line,
        .call => |*c| c.line = line,
        else => return null,
    }
    return s;
}

// ---- conditions ----------------------------------------------------------------

const Test = enum { eq, ne, lt, gt, ge, le, empty, not_empty, zero, positive, negative, even, odd, is_null, not_null, truth, not_truth };

const cond_patterns = [_]struct { []const u8, Test }{
    .{ "% is %", .eq },
    .{ "% equals %", .eq },
    .{ "% is equal to %", .eq },
    .{ "% is not %", .ne },
    .{ "% is not equal to %", .ne },
    .{ "% does not equal %", .ne },
    .{ "% differs from %", .ne },
    .{ "% is below %", .lt },
    .{ "% is under %", .lt },
    .{ "% is less than %", .lt },
    .{ "% is smaller than %", .lt },
    .{ "% is lower than %", .lt },
    .{ "% is above %", .gt },
    .{ "% is over %", .gt },
    .{ "% is greater than %", .gt },
    .{ "% is more than %", .gt },
    .{ "% is larger than %", .gt },
    .{ "% is bigger than %", .gt },
    .{ "% is higher than %", .gt },
    .{ "% is at least %", .ge },
    .{ "% is at most %", .le },
    .{ "% is empty", .empty },
    .{ "% is not empty", .not_empty },
    .{ "% is zero", .zero },
    .{ "% is positive", .positive },
    .{ "% is negative", .negative },
    .{ "% is even", .even },
    .{ "% is odd", .odd },
    .{ "% is missing", .is_null },
    .{ "% has no value", .is_null },
    .{ "% has a value", .not_null },
    .{ "%", .truth },
    .{ "not %", .not_truth },
};

fn comparable(file: ast.File, a: Operand, b: Operand, ordered: bool) bool {
    if (!isValue(a) or !isValue(b)) return false;
    if (a.lit != .none and b.lit != .none) return false; // `3 is 3`: not a question about the program
    const t = if (a.lit != .none) b.ty else a.ty;
    if (ordered) return isNum(t) and fits(t, a) and fits(t, b);
    if (!(isNum(t) or u.eql(t, "str") or u.eql(t, "bool") or isEnum(file, t))) return false;
    return fits(t, a) and fits(t, b);
}

fn clauseText(cx: *emit.Cx, tokens: []const Token) ?[]const u8 {
    for (cond_patterns) |cp| {
        const o = match(tokens, cp[0]) orelse continue;
        const a = o[0];
        const optional = a.func == null and a.lit == .none and a.ty.len > 0 and a.ty[0] == '?';
        // `$x is null`, `$x is not null`
        if ((cp[1] == .eq or cp[1] == .ne) and o[1].lit == .null) {
            if (!optional) return null;
            return u.fmt("{s} {s} null", .{ a.text, if (cp[1] == .eq) "==" else "!=" });
        }
        const op: []const u8 = switch (cp[1]) {
            .eq => "==",
            .ne => "!=",
            .lt => "<",
            .gt => ">",
            .ge => ">=",
            .le => "<=",
            else => "",
        };
        if (op.len > 0) {
            if (!comparable(cx.file, a, o[1], cp[1] != .eq and cp[1] != .ne)) return null;
            return u.fmt("{s} {s} {s}", .{ a.text, op, o[1].text });
        }
        switch (cp[1]) {
            .is_null, .not_null => return if (optional) u.fmt("{s} {s} null", .{ a.text, if (cp[1] == .is_null) "==" else "!=" }) else null,
            else => {},
        }
        if (!isValue(a) or a.lit != .none) return null;
        const num = isNum(a.ty);
        return switch (cp[1]) {
            .empty, .not_empty => if (listElem(a.ty) != null or u.eql(a.ty, "str")) u.fmt("{s}.len {s} 0", .{ a.text, if (cp[1] == .empty) "==" else ">" }) else null,
            .zero => if (num) u.fmt("{s} == 0", .{a.text}) else null,
            .positive => if (num) u.fmt("{s} > 0", .{a.text}) else null,
            .negative => if (num) u.fmt("{s} < 0", .{a.text}) else null,
            .even => if (ast.isInt(a.ty)) u.fmt("{s} % 2 == 0", .{a.text}) else null,
            .odd => if (ast.isInt(a.ty)) u.fmt("{s} % 2 != 0", .{a.text}) else null,
            .truth => if (u.eql(a.ty, "bool")) a.text else null,
            .not_truth => if (u.eql(a.ty, "bool")) u.fmt("!{s}", .{a.text}) else null,
            else => null,
        };
    }
    return null;
}

/// The condition a sentence means, as Yum source: one test, or several
/// joined by `and` alone or by `or` alone (mixing them would need a rule for
/// which binds tighter, and prose has none).
fn condText(cx: *emit.Cx, tokens: []const Token) ?[]const u8 {
    if (clauseText(cx, tokens)) |one| return one;
    for ([_][]const u8{ "and", "or" }) |joiner| {
        var s: u.Str = .empty;
        var start: usize = 0;
        var n: usize = 0;
        var ok = true;
        var i: usize = 0;
        while (i <= tokens.len and ok) : (i += 1) {
            const at_end = i == tokens.len;
            if (!at_end and !(tokens[i] == .word and u.eql(tokens[i].word, joiner))) continue;
            const part = clauseText(cx, tokens[start..i]) orelse {
                ok = false;
                break;
            };
            u.putf(&s, "{s}({s})", .{ if (n > 0) (if (u.eql(joiner, "and")) " && " else " || ") else "", part });
            n += 1;
            start = i + 1;
        }
        if (ok and n > 1) return s.items;
    }
    return null;
}

/// The condition an `if | ...` or `while | ...` means, if yumc can tell by itself.
pub fn cond(cx: *emit.Cx, text: []const u8, filler: []const []const u8) ?ast.Expr {
    const tokens = tokenize(cx, canon.stripFiller(text, filler)) orelse return null;
    if (tokens.len == 0) return null;
    const code = condText(cx, tokens) orelse return null;
    var d: ast.Diags = .{};
    const file = parser.parse("prose", u.fmt("yum_lowered {{\n    _ = {s};\n}}\n", .{code}), &d);
    if (d.list.items.len != 0 or file.fns.len != 1 or file.fns[0].body.len != 1 or file.fns[0].body[0] != .bind) return null;
    return file.fns[0].body[0].bind.value;
}

// ---- tests ---------------------------------------------------------------------

const test_src =
    \\struct Hex {
    \\    int q
    \\    int r
    \\}
    \\enum Color { red, green }
    \\int score | points
    \\int LIMIT :: 10;
    \\beep() {
    \\    print("beep");
    \\}
    \\move(Hex to, int by) {
    \\    print(to.q, by);
    \\}
    \\int twice(int n) {
    \\    <- n * 2;
    \\}
    \\play(Hex at, int steps, str name, Color tint, ?int maybe, float speed) {
    \\    pos := at;
    \\    trail := [1, 2];
    \\    names := ["a"];
    \\    done := false;
    \\    fixed :: 3;
    \\    | anything
    \\}
;

fn testCx(file: ast.File) emit.Cx {
    var cx: emit.Cx = .{ .file = file, .f = file.findFn("play").?.* };
    const V = emit.Var;
    for ([_]V{
        .{ .name = "at", .ty = "Hex", .mutable = false },
        .{ .name = "steps", .ty = "int", .mutable = false },
        .{ .name = "name", .ty = "str", .mutable = false },
        .{ .name = "tint", .ty = "Color", .mutable = false },
        .{ .name = "maybe", .ty = "?int", .mutable = false },
        .{ .name = "speed", .ty = "float", .mutable = false },
        .{ .name = "pos", .ty = "Hex", .mutable = true },
        .{ .name = "trail", .ty = "[int]", .mutable = true },
        .{ .name = "names", .ty = "[str]", .mutable = true },
        .{ .name = "done", .ty = "bool", .mutable = true },
        .{ .name = "fixed", .ty = "int", .mutable = false },
    }) |v| u.append(V, &cx.scope, v);
    return cx;
}

fn stmtOf(cx: *emit.Cx, text: []const u8) ?[]const u8 {
    const t = tokenize(cx, text) orelse return null;
    return stmtText(cx, t);
}

fn condOf(cx: *emit.Cx, text: []const u8) ?[]const u8 {
    const t = tokenize(cx, text) orelse return null;
    return condText(cx, t);
}

test "statements yumc compiles itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", test_src, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    var cx = testCx(file);

    const yes = [_][2][]const u8{
        .{ "print $name", "print(name);" },
        .{ "Print $name, $steps and \"done\".", "print(name, steps, \"done\");" },
        .{ "add $steps to $score", "score += steps;" },
        .{ "add 2 to the $pos.q", "pos.q += 2;" },
        .{ "add $steps to $trail", "append(trail, steps);" },
        .{ "append \"x\" to $names", "append(names, \"x\");" },
        .{ "set $done to true", "done = true;" },
        .{ "set $pos to $at", "pos = at;" },
        .{ "increase $score by $LIMIT", "score += LIMIT;" },
        .{ "increment $score", "score += 1;" },
        .{ "subtract 1 from $score", "score -= 1;" },
        .{ "multiply $score by 2", "score *= 2;" },
        .{ "sort $trail", "sort(trail);" },
        .{ "clear $names", "clear(names);" },
        .{ "call $beep", "beep();" },
        .{ "call $move with $at and $steps", "move(at, steps);" },
    };
    for (yes) |c| try T.expectEqualStrings(c[1], stmtOf(&cx, c[0]) orelse "(not compiled)");

    const no = [_][]const u8{
        "print hello", // a word or a name?
        "print $name in red", // words left over
        "add $steps to $at.q", // a parameter can't be assigned
        "set $fixed to 4", // a constant
        "set $LIMIT to 4",
        "add $name to $trail", // a str in a list of int
        "add 1.5 to $score", // a float into an int
        "set $score to $name",
        "call $twice with 2", // its value would be ignored
        "call $move with $at", // too few values
        "call $move with $steps and $at",
        "increment $speed",
        "print $at", // a struct: how?
        "print $maybe",
        "set $pos.z to 1",
        "print $nobody",
        "sort $score",
        "draw $name",
        "",
    };
    for (no) |c| try T.expect(stmtOf(&cx, c) == null);

    const s = stmt(&cx, "add $steps to $score", &.{}, 42).?;
    try T.expectEqual(@as(u32, 42), s.assign.line);
    try T.expectEqualStrings("+=", s.assign.op);
}

test "conditions yumc compiles itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", test_src, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    var cx = testCx(file);

    const yes = [_][2][]const u8{
        .{ "$score is below 0", "score < 0" },
        .{ "$score is at least $LIMIT", "score >= LIMIT" },
        .{ "$name is \"Ada\"", "name == \"Ada\"" },
        .{ "$tint is not $Color.red", "tint != Color.red" },
        .{ "$trail is empty", "trail.len == 0" },
        .{ "$name is not empty", "name.len > 0" },
        .{ "$trail.len is more than 3", "trail.len > 3" },
        .{ "$steps is even", "steps % 2 == 0" },
        .{ "$maybe is null", "maybe == null" },
        .{ "$maybe has a value", "maybe != null" },
        .{ "$done", "done" },
        .{ "not $done", "!done" },
        .{ "$speed is above 2", "speed > 2" },
        .{ "$score is zero and $trail is empty", "(score == 0) && (trail.len == 0)" },
        .{ "$done or $steps is negative", "(done) || (steps < 0)" },
    };
    for (yes) |c| try T.expectEqualStrings(c[1], condOf(&cx, c[0]) orelse "(not compiled)");

    const no = [_][]const u8{
        "$score is low", // low compared with what?
        "$name is below 3",
        "$at is $pos", // structs aren't compared
        "$score is null",
        "$maybe is 3", // it may be missing
        "$steps", // not a bool
        "$speed is even",
        "$done and $steps is zero or $trail is empty", // and + or
        "3 is 3",
        "$score is 1.5",
        "the player is dead",
    };
    for (no) |c| try T.expect(condOf(&cx, c) == null);

    const e = cond(&cx, "$score is below 0", &.{}).?;
    try T.expectEqual(ast.ExprKind.binary, e.kind);
}
