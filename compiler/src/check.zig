//! Semantic checks (SPEC.md section 6). No AI involved.
//!
//! Yum is strict where you write code and free where you write prose: calls,
//! bindings, returns and types are checked like a strict language (unused
//! values and names are errors, as in Zig), while `|` text is only linted.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const spell = @import("spell.zig");
const logic = @import("logic.zig");
const Config = @import("config.zig").Config;

/// A parameter or local binding visible at the current point.
const Local = struct {
    name: []const u8,
    ty: ?[]const u8,
    line: u32,
    col: u32,
    is_param: bool,
    used: bool = false,
    /// `var`: may be assigned again.
    mutable: bool = false,
    /// Assigned after its declaration (only meaningful for `var`).
    assigned: bool = false,
    /// Mentioned in prose or explicit code, which may assign it.
    in_prose: bool = false,
    /// A `for` loop variable.
    is_loop: bool = false,
};

const Checker = struct {
    file: ast.File,
    cfg: Config,
    d: *ast.Diags,
    filler: []const []const u8,
    speller: spell.Speller,
    f: *const ast.Fn = undefined,
    has_value_return: bool = false,
    /// Loops around the current statement (`while`, `for`, and `| text { }` blocks, which may be loops).
    loop_depth: u32 = 0,
    scope: std.ArrayList(Local) = .empty,
    lets_used: []bool = &.{},

    fn lookup(c: *Checker, name: []const u8) ?*Local {
        var i = c.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (u.eql(c.scope.items[i].name, name)) return &c.scope.items[i];
        }
        return null;
    }

    fn letIndex(c: *Checker, name: []const u8) ?usize {
        for (c.file.lets, 0..) |l, i| if (u.eql(l.name, name)) return i;
        return null;
    }

    /// Mark a name as used; false if it doesn't exist.
    fn use(c: *Checker, name: []const u8) bool {
        if (c.lookup(name)) |l| {
            l.used = true;
            return true;
        }
        if (c.letIndex(name)) |i| {
            c.lets_used[i] = true;
            return true;
        }
        return false;
    }

    /// Prose and raw code count as using any name they mention as a word.
    fn useWords(c: *Checker, text: []const u8) void {
        for (c.scope.items) |*l| {
            if (containsWord(text, l.name)) {
                l.used = true;
                l.in_prose = true;
            }
        }
        for (c.file.lets, 0..) |l, i| {
            if (containsWord(text, l.name)) c.lets_used[i] = true;
        }
    }

    /// Drop locals declared after `mark`, reporting the unused ones (E013).
    fn popScope(c: *Checker, mark: usize) void {
        for (c.scope.items[mark..]) |l| {
            if (l.mutable and !l.assigned and !l.in_prose) {
                c.d.err("E027", l.line, l.col, u.fmt("`var {s}` is never changed; make it a plain binding: `{s} = ...`", .{ l.name, l.name }));
            }
            if (l.used) continue;
            if (l.is_param) {
                c.d.err("E013", l.line, l.col, u.fmt("parameter `{s}` of `{s}` is never used; use it, or discard it with `_ = {s}`", .{ l.name, c.f.name, l.name }));
            } else if (l.is_loop) {
                c.d.err("E013", l.line, l.col, u.fmt("loop variable `{s}` is never used; write `for _ in ...` if you only need the repetition", .{l.name}));
            } else {
                c.d.err("E013", l.line, l.col, u.fmt("`{s}` is bound but never used; use it, or write `_ = ...` to discard the value", .{l.name}));
            }
        }
        c.scope.shrinkRetainingCapacity(mark);
    }
};

pub fn check(file: ast.File, cfg: Config, d: *ast.Diags) void {
    var c: Checker = .{ .file = file, .cfg = cfg, .d = d, .filler = canon.fillerList(cfg), .speller = spell.Speller.init(file, cfg.words) };
    c.lets_used = u.gpa.alloc(bool, file.lets.len) catch u.oom();
    @memset(c.lets_used, false);

    // E007: duplicates
    for (file.fns, 0..) |f, i| {
        for (file.fns[0..i]) |g| {
            if (u.eql(f.name, g.name)) d.err("E007", f.line, f.col, u.fmt("function `{s}` is already defined on {s}", .{ f.name, ast.at(g.line) }));
        }
        for (f.params, 0..) |p, j| {
            for (f.params[0..j]) |q| {
                if (u.eql(p.name, q.name)) d.err("E007", p.line, p.col, u.fmt("parameter `{s}` appears twice in `{s}`", .{ p.name, f.name }));
            }
            if (file.findLet(p.name) != null) d.err("E007", p.line, p.col, u.fmt("parameter `{s}` of `{s}` has the same name as a `let`", .{ p.name, f.name }));
        }
    }
    for (file.lets, 0..) |l, i| {
        for (file.lets[0..i]) |m| {
            if (u.eql(l.name, m.name)) d.err("E007", l.line, l.col, u.fmt("`let {s}` is already declared on {s}", .{ l.name, ast.at(m.line) }));
        }
        checkWords(&c, l.desc orelse "", l.line, l.col);
    }

    checkDecls(&c);
    checkAttrDupes(&c, file.attrs);
    for (file.attrs) |a| {
        if (a.value.len == 0) d.warn("W106", a.line, a.col, u.fmt("attribute `~ {s}` has no value", .{a.key}));
        checkSpelling(&c, a.value, a.line, a.col + @as(u32, @intCast(4 + a.key.len)));
    }

    var has_main = false;
    for (file.fns) |*f| {
        if (u.eql(f.name, "main")) has_main = true;
        c.f = f;
        c.has_value_return = false;
        for (f.params) |p| {
            u.append(Local, &c.scope, .{ .name = p.name, .ty = p.ty, .line = p.line, .col = p.col, .is_param = true });
        }
        checkBlock(&c, f.body);
        checkFnLogic(&c, f.*);
        c.popScope(0);

        if (f.returnsValue() and !c.has_value_return) {
            d.err("E005", f.line, f.col, u.fmt("`{s}` returns `{s}` but has no `< value`", .{ f.name, f.ret_type.? }));
        }
    }
    for (file.lets, 0..) |l, i| {
        if (!c.lets_used[i]) d.warn("W108", l.line, l.col, u.fmt("`let {s}` is never used", .{l.name}));
    }
    if (!has_main and file.fns.len > 0) d.warn("W103", 1, 1, "no `fn main()`: the program has no entry point");
}

fn checkBlock(c: *Checker, stmts: []const ast.Stmt) void {
    const mark = c.scope.items.len;
    defer c.popScope(mark);

    // What made the rest of this block unreachable, if anything.
    var after_return = false;
    var after_what: []const u8 = "<";
    var after_never: ?[]const u8 = null;
    var after_endless: ?[]const u8 = null;
    var reported = false;

    for (stmts) |s| {
        if (!reported and s != .attr) {
            if (after_return) {
                c.d.warn("W105", s.line(), s.col(), u.fmt("this comes after `{s}` and will never run", .{after_what}));
                reported = true;
            } else if (after_never) |name| {
                c.d.err("E008", s.line(), s.col(), u.fmt("this comes after `{s}()`, which never returns, so it can never run", .{name}));
                reported = true;
            } else if (after_endless) |name| {
                c.d.warn("W107", s.line(), s.col(), u.fmt("this comes after `{s}()`, which looks like an endless loop, so it may never run; mark it `fn {s}() -> never` or move this line into it", .{ name, name }));
                reported = true;
            }
        }

        switch (s) {
            .intent => |it| {
                if (it.text.len == 0) {
                    c.d.err("E011", it.line, it.col, "empty `|` line: say what should happen");
                } else {
                    const tc = if (it.text_col > 0) it.text_col else it.col + 2;
                    checkWords(c, it.text, it.line, tc);
                    checkTicks(c, it.text, it.line, tc);
                    c.useWords(it.text);
                }
                if (it.has_block) c.loop_depth += 1;
                checkBlock(c, it.children);
                if (it.has_block) c.loop_depth -= 1;
            },
            .explicit => |e| {
                if (e.lang) |lang| {
                    if (!u.eql(lang, c.cfg.target)) {
                        c.d.err("E009", e.line, e.col, u.fmt("`explicit {s}` code can't be used when the target is `{s}` (set in .yumconfig)", .{ lang, c.cfg.target }));
                    }
                }
                c.useWords(e.raw);
            },
            .ret => |r| {
                checkReturn(c, r);
                after_return = true;
            },
            .call => |call| {
                checkCall(c, call);
                if (c.file.findFn(call.name)) |callee| {
                    // E012: a returned value must be used or discarded
                    if (callee.returnsValue()) {
                        const args = argText(call);
                        c.d.err("E012", call.line, call.col, u.fmt("the `{s}` returned by `{s}` is ignored; use it (`result = {s}({s})`) or discard it (`_ = {s}({s})`)", .{ callee.ret_type.?, call.name, call.name, args, call.name, args }));
                    }
                    if (callee.isNever()) {
                        after_never = call.name;
                    } else if (looksEndless(callee.body)) {
                        after_endless = call.name;
                    }
                }
            },
            .bind => |b| checkBind(c, b),
            .@"while" => |w| checkWhile(c, w),
            .@"for" => |f| checkFor(c, f),
            .@"break", .@"continue" => |j| {
                const what = if (s == .@"break") "break" else "continue";
                if (c.loop_depth == 0) c.d.err("E031", j.line, j.col, u.fmt("`{s}` outside a loop", .{what}));
                after_return = true;
                after_what = what;
            },
            .assign => |a| checkAssign(c, a),
            .match => |m| checkMatch(c, m),
            .attr => |a| {
                if (a.value.len == 0) c.d.warn("W106", a.line, a.col, u.fmt("attribute `~ {s}` has no value", .{a.key}));
                checkSpelling(c, a.value, a.line, a.col + @as(u32, @intCast(4 + a.key.len)));
            },
            .law => |l| {
                checkLaw(c, l);
                c.useWords(l.text);
            },
            .@"if" => |f| checkIf(c, f),
        }
    }
}

fn argText(call: ast.Call) []const u8 {
    var s: u.Str = .empty;
    for (call.args, 0..) |a, i| {
        if (i > 0) u.put(&s, ", ");
        u.put(&s, a.text);
    }
    return s.items;
}

// ---- types --------------------------------------------------------------------

fn baseType(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

/// Element type of `[T]`, or null.
fn listElem(t: []const u8) ?[]const u8 {
    const b = baseType(t);
    if (b.len >= 2 and b[0] == '[' and b[b.len - 1] == ']') return u.trim(b[1 .. b.len - 1]);
    return null;
}

/// Strict: the types must be the same. (`!T` and `T` count as the same here;
/// whether failures are handled is checked separately.)
fn compatible(want: []const u8, got: []const u8) bool {
    const w = baseType(want);
    const g = baseType(got);
    if (u.eql(w, g)) return true;
    // `[]` (an empty list literal) fits any list
    if (u.eql(g, "[]") and listElem(w) != null) return true;
    if (listElem(w)) |we| if (listElem(g)) |ge| return compatible(we, ge);
    return false;
}

fn isIntLiteral(e: ast.Expr) bool {
    if (e.kind == .int) return true;
    return e.kind == .unary and u.eql(e.op, "-") and isIntLiteral(e.lhs.?.*);
}

fn isNumberLiteral(e: ast.Expr) bool {
    if (e.kind == .int or e.kind == .float) return true;
    return e.kind == .unary and u.eql(e.op, "-") and isNumberLiteral(e.lhs.?.*);
}

/// Does expression `e` of type `got` fit where `want` is expected? Strict,
/// except that an integer literal like `3` may be used as a float.
fn fits(want: []const u8, got: []const u8, e: ast.Expr) bool {
    if (compatible(want, got)) return true;
    return u.eql(baseType(want), "float") and u.eql(baseType(got), "int") and isIntLiteral(e);
}

fn mismatchHint(want: []const u8, got: []const u8) []const u8 {
    if (u.eql(baseType(want), "float") and u.eql(baseType(got), "int")) return " (convert it with `float(...)`)";
    if (u.eql(baseType(want), "int") and u.eql(baseType(got), "float")) return " (convert it with `int(...)`, which truncates)";
    return "";
}

fn isNumeric(t: []const u8) bool {
    const b = baseType(t);
    return u.eql(b, "int") or u.eql(b, "float");
}

fn isBool(t: []const u8) bool {
    return u.eql(baseType(t), "bool");
}

fn isOneOf(op: []const u8, ops: []const []const u8) bool {
    for (ops) |o| if (u.eql(op, o)) return true;
    return false;
}

const builtin_types = [_][]const u8{ "int", "float", "bool", "str", "void", "never" };

/// E020: is `t` a type that exists? Reports and returns false if not.
fn checkType(c: *Checker, t: []const u8, line: u32, col: u32) bool {
    var b = baseType(t);
    if (listElem(b)) |e| b = e;
    if (b.len > 0 and (b[0] == '!' or b[0] == '[')) return checkType(c, b, line, col);
    for (builtin_types) |bt| if (u.eql(b, bt)) return true;
    if (ast.findType(c.file, b) != null) return true;
    c.d.err("E020", line, col, u.fmt("unknown type `{s}`; types are int, float, bool, str, [T], !T, or a struct, enum or union you declare", .{b}));
    return false;
}

fn userType(c: *Checker, t: []const u8) ?*const ast.TypeDecl {
    return ast.findType(c.file, baseType(t));
}

/// Builtin conversion and size functions, when no user function shadows them.
fn builtinCall(c: *Checker, call: ast.Call) ?[]const u8 {
    const names = [_][]const u8{ "float", "int", "len", "print", "append" };
    var is_builtin = false;
    for (names) |n| if (u.eql(call.name, n)) {
        is_builtin = true;
    };
    if (!is_builtin or c.file.findFn(call.name) != null) return null;
    if (u.eql(call.name, "append")) {
        // append(list, value): the list must be a `var` or `let` (or a field of one)
        if (call.args.len != 2) {
            c.d.err("E003", call.line, call.col, u.fmt("`append` takes 2 arguments (list, value) but got {d}", .{call.args.len}));
            return "void";
        }
        const list = call.args[0];
        const lt = exprType(c, list, call.line, call.col);
        const vt = exprType(c, call.args[1], call.line, call.col);
        var root = list;
        while (root.kind == .field or root.kind == .index) root = root.lhs.?.*;
        if (root.kind == .ident) {
            if (c.lookup(root.text)) |loc| {
                if (!loc.mutable) c.d.err("E024", call.line, call.col, u.fmt("can't append to `{s}`: `{s}` is not a `var`", .{ list.text, root.text })) else loc.assigned = true;
            }
        } else c.d.err("E024", call.line, call.col, u.fmt("`append` needs a list variable, not `{s}`", .{list.text}));
        if (lt) |t| {
            if (listElem(t)) |el| {
                if (vt) |v| if (!fits(el, v, call.args[1])) c.d.err("E014", call.line, call.col, u.fmt("`{s}` holds `{s}`, but `{s}` is `{s}`{s}", .{ list.text, el, call.args[1].text, v, mismatchHint(el, v) }));
            } else c.d.err("E014", call.line, call.col, u.fmt("`append` needs a list, but `{s}` is `{s}`", .{ list.text, t }));
        }
        return "void";
    }
    if (u.eql(call.name, "print")) {
        // print(a, b, ...): values separated by spaces, then a new line
        for (call.args) |a| {
            const t = exprType(c, a, call.line, call.col) orelse continue;
            const b = baseType(t);
            const printable = u.eql(b, "str") or u.eql(b, "int") or u.eql(b, "float") or u.eql(b, "bool") or
                (if (userType(c, b)) |td| td.kind == .@"enum" else false);
            if (!printable) c.d.err("E014", call.line, call.col, u.fmt("`print` shows str, int, float, bool and enum values, but `{s}` is `{s}`; print its fields", .{ a.text, t }));
        }
        return "void";
    }
    if (call.args.len != 1) {
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 argument but got {d}", .{ call.name, call.args.len }));
        return if (u.eql(call.name, "float")) "float" else "int";
    }
    const a = call.args[0];
    const t = exprType(c, a, call.line, call.col) orelse return if (u.eql(call.name, "float")) "float" else "int";
    if (u.eql(call.name, "float")) {
        if (!isNumeric(t)) c.d.err("E014", call.line, call.col, u.fmt("`float` converts a number, but `{s}` is `{s}`", .{ a.text, t }));
        return "float";
    }
    if (u.eql(call.name, "int")) {
        if (!isNumeric(t)) c.d.err("E014", call.line, call.col, u.fmt("`int` converts a number, but `{s}` is `{s}`", .{ a.text, t }));
        return "int";
    }
    if (!u.eql(baseType(t), "str") and listElem(t) == null) c.d.err("E014", call.line, call.col, u.fmt("`len` needs a `str` or a list, but `{s}` is `{s}`", .{ a.text, t }));
    return "int";
}

/// `Type.variant(value)`: a union value.
fn unionCall(c: *Checker, call: ast.Call) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, call.name, '.') orelse return null;
    const tname = call.name[0..dot];
    const vname = call.name[dot + 1 ..];
    const td = ast.findType(c.file, tname) orelse {
        c.d.err("E002", call.line, call.col, u.fmt("unknown function `{s}`", .{call.name}));
        return null;
    };
    if (td.kind != .@"union") {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` is a {s}; only union variants take a value like `{s}(...)`", .{ tname, @tagName(td.kind), call.name }));
        return null;
    }
    const v = td.field(vname) orelse {
        c.d.err("E022", call.line, call.col, u.fmt("union `{s}` has no variant `{s}`", .{ tname, vname }));
        return null;
    };
    const payload = v.ty orelse {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}.{s}` carries no value: write `{s}.{s}` without `(...)`", .{ tname, vname, tname, vname }));
        return tname;
    };
    if (call.args.len != 1) {
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 value but got {d}", .{ call.name, call.args.len }));
        return tname;
    }
    if (exprType(c, call.args[0], call.line, call.col)) |got| if (!fits(payload, got, call.args[0])) {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` carries a `{s}`, but `{s}` is `{s}`{s}", .{ call.name, payload, call.args[0].text, got, mismatchHint(payload, got) }));
    };
    return tname;
}

/// Check an expression (names, calls, operator types) and return its static
/// type, or null when it can't be known.
fn exprType(c: *Checker, e: ast.Expr, line: u32, col: u32) ?[]const u8 {
    switch (e.kind) {
        .string => return "str",
        .int => return "int",
        .float => return "float",
        .boolean => return "bool",
        .ident => {
            if (ast.findType(c.file, e.text) != null) {
                c.d.err("E014", line, col, u.fmt("`{s}` is a type, not a value", .{e.text}));
                return null;
            }
            if (ast.findConst(c.file, e.text)) |k| return k.ty;
            if (!c.use(e.text)) {
                c.d.err("E010", line, col, u.fmt("unknown name `{s}`: not a parameter, local, `let` or `const`", .{e.text}));
                return null;
            }
            if (c.lookup(e.text)) |l| return l.ty;
            if (c.file.findLet(e.text)) |l| return l.ty;
            return null;
        },
        .field => {
            const base = e.lhs.?.*;
            // `Color.red`, `Shape.empty`
            if (base.kind == .ident) if (ast.findType(c.file, base.text)) |td| {
                if (td.kind == .@"struct") {
                    c.d.err("E014", line, col, u.fmt("`{s}` is a struct; make one with `{s}{{ ... }}`", .{ td.name, td.name }));
                    return null;
                }
                const v = td.field(e.op) orelse {
                    c.d.err("E022", line, col, u.fmt("{s} `{s}` has no {s} `{s}`{s}", .{ @tagName(td.kind), td.name, if (td.kind == .@"enum") "value" else "variant", e.op, didYouMean(td.*, e.op) }));
                    return null;
                };
                if (v.ty) |payload| c.d.err("E014", line, col, u.fmt("`{s}.{s}` carries a `{s}`: write `{s}.{s}(value)`", .{ td.name, e.op, payload, td.name, e.op }));
                return td.name;
            };
            const bt = exprType(c, base, line, col) orelse return null;
            const td = userType(c, bt) orelse {
                c.d.err("E014", line, col, u.fmt("`{s}` is `{s}`, which has no fields", .{ base.text, bt }));
                return null;
            };
            if (td.kind != .@"struct") {
                const how = if (td.kind == .@"union") "use `match` to get at a union's value" else "an enum value has no fields";
                c.d.err("E014", line, col, u.fmt("`{s}` is a {s} `{s}`: {s}", .{ base.text, @tagName(td.kind), td.name, how }));
                return null;
            }
            const f = td.field(e.op) orelse {
                c.d.err("E021", line, col, u.fmt("struct `{s}` has no field `{s}`{s}", .{ td.name, e.op, didYouMean(td.*, e.op) }));
                return null;
            };
            return f.ty;
        },
        .struct_lit => {
            const td = ast.findType(c.file, e.op) orelse {
                c.d.err("E020", line, col, u.fmt("unknown type `{s}`", .{e.op}));
                return null;
            };
            if (td.kind != .@"struct") {
                c.d.err("E014", line, col, u.fmt("`{s}{{ ... }}` needs a struct, but `{s}` is a {s}", .{ e.op, e.op, @tagName(td.kind) }));
                return null;
            }
            for (e.fields, 0..) |fi, i| {
                for (e.fields[0..i]) |prev| if (u.eql(prev.name, fi.name)) c.d.err("E007", line, col, u.fmt("field `{s}` is given twice", .{fi.name}));
                const f = td.field(fi.name) orelse {
                    c.d.err("E021", line, col, u.fmt("struct `{s}` has no field `{s}`{s}", .{ td.name, fi.name, didYouMean(td.*, fi.name) }));
                    _ = exprType(c, fi.value, line, col);
                    continue;
                };
                if (exprType(c, fi.value, line, col)) |got| if (!fits(f.ty.?, got, fi.value)) {
                    c.d.err("E014", line, col, u.fmt("field `{s}.{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ td.name, f.name, f.ty.?, fi.value.text, got, mismatchHint(f.ty.?, got) }));
                };
            }
            for (td.fields) |f| {
                if (f.default != null or listElem(f.ty.?) != null) continue; // lists start empty
                var given = false;
                for (e.fields) |fi| if (u.eql(fi.name, f.name)) {
                    given = true;
                };
                if (!given) c.d.err("E021", line, col, u.fmt("`{s}{{ ... }}` is missing field `{s}: {s}` (it has no default)", .{ td.name, f.name, f.ty.? }));
            }
            return td.name;
        },
        .index => {
            const bt = exprType(c, e.lhs.?.*, line, col);
            if (exprType(c, e.rhs.?.*, line, col)) |it| if (!u.eql(baseType(it), "int")) {
                c.d.err("E014", line, col, u.fmt("an index must be `int`, but `{s}` is `{s}`", .{ e.rhs.?.text, it }));
            };
            const t = bt orelse return null;
            return listElem(t) orelse {
                c.d.err("E014", line, col, u.fmt("only lists can be indexed, but `{s}` is `{s}`", .{ e.lhs.?.text, t }));
                return null;
            };
        },
        .list => {
            if (e.items.len == 0) return "[]";
            var elem: ?[]const u8 = null;
            for (e.items) |it| {
                const t = exprType(c, it, line, col) orelse continue;
                if (elem) |el| {
                    if (!compatible(el, t)) c.d.err("E014", line, col, u.fmt("a list holds one type: `{s}` is `{s}`, but earlier items are `{s}`", .{ it.text, t, el }));
                } else elem = t;
            }
            return u.fmt("[{s}]", .{elem orelse return null});
        },
        .call => {
            const call = e.call.?.*;
            if (builtinCall(c, call)) |t| return t;
            if (std.mem.indexOfScalar(u8, call.name, '.') != null) return unionCall(c, call);
            checkCall(c, call);
            const f = c.file.findFn(call.name) orelse return null;
            return f.ret_type orelse "void";
        },
        .unary => {
            const operand = e.lhs.?.*;
            const t = exprType(c, operand, line, col) orelse return if (u.eql(e.op, "not")) "bool" else null;
            if (u.eql(e.op, "not")) {
                if (!isBool(t)) c.d.err("E014", line, col, u.fmt("`not` needs a `bool`, but `{s}` is `{s}`", .{ operand.text, t }));
                return "bool";
            }
            if (!isNumeric(t)) c.d.err("E014", line, col, u.fmt("`-` needs a number, but `{s}` is `{s}`", .{ operand.text, t }));
            return t;
        },
        .binary => {
            const l = e.lhs.?.*;
            const r = e.rhs.?.*;
            const lt = exprType(c, l, line, col);
            const rt = exprType(c, r, line, col);
            const op = e.op;
            if (isOneOf(op, &.{ "+", "-", "*", "/", "%" })) {
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!isNumeric(tt)) {
                        c.d.err("E014", line, col, u.fmt("`{s}` needs numbers, but `{s}` is `{s}`", .{ op, side.text, tt }));
                        return null;
                    };
                }
                const a = lt orelse return null;
                const b = rt orelse return null;
                if (u.eql(baseType(a), baseType(b))) return baseType(a);
                // an int literal next to a float is fine: 2 * speed
                if ((isIntLiteral(l) and u.eql(baseType(b), "float")) or (isIntLiteral(r) and u.eql(baseType(a), "float"))) return "float";
                const int_side = if (u.eql(baseType(a), "int")) l else r;
                c.d.err("E014", line, col, u.fmt("`{s}` mixes `int` and `float`; convert `{s}` with `float(...)` (Yum never converts silently)", .{ op, int_side.text }));
                return "float";
            }
            if (isOneOf(op, &.{ "==", "!=" })) {
                if (lt != null and rt != null) {
                    const ok = fits(lt.?, rt.?, r) or fits(rt.?, lt.?, l);
                    if (!ok) {
                        c.d.err("E014", line, col, u.fmt("can't compare `{s}` (`{s}`) with `{s}` (`{s}`)", .{ l.text, lt.?, r.text, rt.? }));
                    } else if (userType(c, lt.?)) |td| if (td.kind != .@"enum") {
                        c.d.err("E014", line, col, u.fmt("can't compare two `{s}` values with `{s}`; compare their fields (or use `match` for a union)", .{ td.name, op }));
                    };
                    if (listElem(lt.?) != null) c.d.err("E014", line, col, "can't compare lists with `==`");
                }
                return "bool";
            }
            if (isOneOf(op, &.{ "<", "<=", ">", ">=" })) {
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!isNumeric(tt)) c.d.err("E014", line, col, u.fmt("`{s}` compares numbers, but `{s}` is `{s}`", .{ op, side.text, tt }));
                }
                if (lt != null and rt != null and isNumeric(lt.?) and isNumeric(rt.?) and !fits(lt.?, rt.?, r) and !fits(rt.?, lt.?, l)) {
                    c.d.err("E014", line, col, u.fmt("`{s}` compares `int` with `float`; convert one side with `float(...)` or `int(...)`", .{op}));
                }
                return "bool";
            }
            // and / or / =>
            for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                if (t) |tt| if (!isBool(tt)) c.d.err("E014", line, col, u.fmt("`{s}` needs `bool` on both sides, but `{s}` is `{s}`", .{ op, side.text, tt }));
            }
            return "bool";
        },
    }
}

fn checkCall(c: *Checker, call: ast.Call) void {
    if (builtinCall(c, call) != null) return;
    if (std.mem.indexOfScalar(u8, call.name, '.') != null) {
        _ = unionCall(c, call);
        return;
    }
    const callee = c.file.findFn(call.name) orelse {
        c.d.err("E002", call.line, call.col, u.fmt("unknown function `{s}`", .{call.name}));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return;
    };
    if (callee.params.len != call.args.len) {
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes {d} argument(s) but got {d}", .{ call.name, callee.params.len, call.args.len }));
    }
    // E028: a call that can fail needs a caller that can fail
    if (callee.ret_type) |rt| if (rt.len > 0 and rt[0] == '!') {
        const mine = c.f.ret_type orelse "";
        if (mine.len == 0 or mine[0] != '!') {
            c.d.err("E028", call.line, call.col, u.fmt("`{s}` can fail (`{s}`), so `{s}` must be able to fail too: declare it `-> !{s}`", .{ call.name, rt, c.f.name, baseType(c.f.ret_type orelse "void") }));
        }
    };
    for (call.args, 0..) |a, i| {
        const got = exprType(c, a, call.line, call.col) orelse continue;
        if (i >= callee.params.len) continue;
        const want = callee.params[i].ty;
        if (!fits(want, got, a)) {
            c.d.err("E014", call.line, call.col, u.fmt("argument {d} of `{s}` (`{s}`) must be `{s}`, but `{s}` is `{s}`{s}", .{ i + 1, call.name, callee.params[i].name, want, a.text, got, mismatchHint(want, got) }));
        }
    }
}

fn checkBind(c: *Checker, b: ast.Bind) void {
    const got = exprType(c, b.value, b.line, b.col);
    if (got) |g| {
        if (u.eql(g, "void") or u.eql(g, "never")) {
            const what = if (b.value.call) |call| call.name else b.value.text;
            c.d.err("E015", b.line, b.col, u.fmt("`{s}` returns nothing, so there is no value to bind", .{what}));
            return;
        }
    }
    if (b.isDiscard()) {
        if (b.ty != null) c.d.err("E001", b.line, b.col, "`_` discards a value and can't have a type");
        if (b.mutable) c.d.err("E001", b.line, b.col, "`var _` makes no sense: `_ = ...` discards a value");
        if (b.value.kind != .call and b.value.kind != .ident) {
            c.d.warn("W109", b.line, b.col, u.fmt("discarding `{s}` does nothing", .{b.value.text}));
        }
        return;
    }
    if (b.ty) |want| {
        if (checkType(c, want, b.line, b.col)) {
            if (got) |g| if (!fits(want, g, b.value)) {
                c.d.err("E014", b.line, b.col, u.fmt("`{s}` is declared `{s}`, but `{s}` is `{s}`{s}", .{ b.name, want, b.value.text, g, mismatchHint(want, g) }));
            };
        }
    }
    if (c.lookup(b.name)) |prev| {
        // `x = value` on a `var` assigns it
        if (prev.mutable and !b.mutable and b.ty == null) {
            prev.assigned = true;
            if (got) |g| if (prev.ty) |pt| if (!fits(pt, g, b.value)) {
                c.d.err("E014", b.line, b.col, u.fmt("`{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ b.name, pt, b.value.text, g, mismatchHint(pt, g) }));
            };
            return;
        }
        if (prev.is_param) {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` is a parameter ({s}) and can't be changed; copy it: `var my_{s} = {s}`", .{ b.name, ast.at(prev.line), b.name, b.name }));
        } else if (b.mutable or b.ty != null) {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` already exists ({s}); pick another name", .{ b.name, ast.at(prev.line) }));
        } else {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` ({s}) can't be changed; declare it with `var {s} = ...` if it must change", .{ b.name, ast.at(prev.line), b.name }));
        }
        return;
    }
    if (ast.findConst(c.file, b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is a `const` and can't be changed", .{b.name}));
        return;
    }
    if (ast.findType(c.file, b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is a type; pick another name", .{b.name}));
        return;
    }
    // `name = value` on a `let` assigns the global
    if (c.letIndex(b.name)) |i| {
        const l = c.file.lets[i];
        if (b.ty != null or b.mutable) {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` is a global `let` ({s}); assign it with `{s} = ...` or pick another name", .{ b.name, ast.at(l.line), b.name }));
        } else if (got) |g| if (!fits(l.ty, g, b.value)) {
            c.d.err("E014", b.line, b.col, u.fmt("`let {s}` is `{s}`, but `{s}` is `{s}`{s}", .{ b.name, l.ty, b.value.text, g, mismatchHint(l.ty, g) }));
        };
        c.lets_used[i] = true;
        return;
    }
    if (c.file.findFn(b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is already a function; pick another name", .{b.name}));
        return;
    }
    var ty = b.ty orelse got;
    if (ty != null and u.eql(ty.?, "[]")) {
        c.d.err("E014", b.line, b.col, u.fmt("`[]` has no element type yet: write `{s}{s}: [T] = []`", .{ if (b.mutable) "var " else "", b.name }));
        ty = null;
    }
    u.append(Local, &c.scope, .{ .name = b.name, .ty = ty, .line = b.line, .col = b.col, .is_param = false, .mutable = b.mutable });
}

/// `target = v`, `target += v`: the root must be a `var` or a `let`.
fn checkAssign(c: *Checker, a: ast.Assign) void {
    var root = a.target;
    while (root.kind == .field or root.kind == .index) root = root.lhs.?.*;
    if (root.kind != .ident) {
        c.d.err("E024", a.line, a.col, u.fmt("can't assign to `{s}`", .{a.target.text}));
        return;
    }
    if (c.lookup(root.text)) |loc| {
        if (!loc.mutable) {
            const what = if (loc.is_param) "a parameter" else "not a `var`";
            c.d.err("E024", a.line, a.col, u.fmt("can't change `{s}`: `{s}` is {s}; declare it with `var {s} = ...`", .{ a.target.text, root.text, what, root.text }));
        } else loc.assigned = true;
    } else if (c.letIndex(root.text)) |i| {
        c.lets_used[i] = true;
    } else if (ast.findConst(c.file, root.text) != null) {
        c.d.err("E024", a.line, a.col, u.fmt("can't change `{s}`: `{s}` is a `const`", .{ a.target.text, root.text }));
    }
    const want = exprType(c, a.target, a.line, a.col) orelse {
        _ = exprType(c, a.value, a.line, a.col);
        return;
    };
    const got = exprType(c, a.value, a.line, a.col) orelse return;
    if (!u.eql(a.op, "=") and !isNumeric(want)) {
        c.d.err("E014", a.line, a.col, u.fmt("`{s}` needs a number, but `{s}` is `{s}`", .{ a.op, a.target.text, want }));
        return;
    }
    if (!fits(want, got, a.value)) {
        c.d.err("E014", a.line, a.col, u.fmt("`{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ a.target.text, want, a.value.text, got, mismatchHint(want, got) }));
    }
}

/// `match`: an enum or union value, known variants, every variant handled.
fn checkMatch(c: *Checker, m: ast.Match) void {
    const t = exprType(c, m.value, m.line, m.col + 6) orelse {
        for (m.cases) |cs| checkBlock(c, cs.body);
        return;
    };
    const td = userType(c, t) orelse {
        c.d.err("E029", m.line, m.col, u.fmt("`match` works on enums and unions, but `{s}` is `{s}`; use `if` for other values", .{ m.value.text, t }));
        for (m.cases) |cs| checkBlock(c, cs.body);
        return;
    };
    if (td.kind == .@"struct") {
        c.d.err("E029", m.line, m.col, u.fmt("`match` works on enums and unions, but `{s}` is the struct `{s}`", .{ m.value.text, td.name }));
    }
    var has_else = false;
    for (m.cases, 0..) |cs, i| {
        if (u.eql(cs.name, "else")) {
            if (i != m.cases.len - 1) c.d.err("E001", cs.line, cs.col, "`else` must be the last case");
            has_else = true;
            checkBlock(c, cs.body);
            continue;
        }
        for (m.cases[0..i]) |prev| if (u.eql(prev.name, cs.name)) c.d.err("E007", cs.line, cs.col, u.fmt("case `{s}` already appears on {s}", .{ cs.name, ast.at(prev.line) }));
        const v = td.field(cs.name);
        if (v == null) c.d.err("E022", cs.line, cs.col, u.fmt("{s} `{s}` has no {s} `{s}`", .{ @tagName(td.kind), td.name, if (td.kind == .@"enum") "value" else "variant", cs.name }));
        const mark = c.scope.items.len;
        if (cs.bind) |bname| {
            const payload = if (v) |vv| vv.ty else null;
            if (v != null and payload == null) {
                c.d.err("E014", cs.line, cs.col, u.fmt("`{s}` carries no value, so there is nothing to bind: write `{s} {{`", .{ cs.name, cs.name }));
            }
            u.append(Local, &c.scope, .{ .name = bname, .ty = payload, .line = cs.line, .col = cs.col, .is_param = false });
        }
        checkBlock(c, cs.body);
        c.popScope(mark);
    }
    var missing: u.Str = .empty;
    for (td.fields) |v| {
        var found = false;
        for (m.cases) |cs| if (u.eql(cs.name, v.name)) {
            found = true;
        };
        if (!found) u.putf(&missing, "{s}`{s}`", .{ if (missing.items.len > 0) ", " else "", v.name });
    }
    if (missing.items.len > 0 and !has_else) {
        c.d.err("E023", m.line, m.col, u.fmt("this `match` doesn't handle {s} of `{s}`; add the case(s) or an `else {{ }}`", .{ missing.items, td.name }));
    } else if (missing.items.len == 0 and has_else) {
        c.d.warn("W114", m.line, m.col, "every case is handled, so the `else` never runs");
    }
}

fn checkReturn(c: *Checker, r: ast.Ret) void {
    const f = c.f;
    if (r.value) |v| {
        c.has_value_return = true;
        if (!f.returnsValue()) {
            c.d.err("E004", r.line, r.col, u.fmt("`{s}` has no return type, so `<` can't return a value; add `-> type` to the header", .{f.name}));
            return;
        }
        const want = f.ret_type.?;
        if (exprType(c, v, r.line, r.col)) |got| {
            if (!fits(want, got, v)) {
                c.d.err("E006", r.line, r.col, u.fmt("`{s}` returns `{s}`, but `{s}` is `{s}`{s}", .{ f.name, want, v.text, got, mismatchHint(want, got) }));
            }
        }
    } else if (f.returnsValue()) {
        c.d.err("E005", r.line, r.col, u.fmt("`{s}` must return a `{s}` here", .{ f.name, f.ret_type.? }));
    }
}

// ---- declarations -------------------------------------------------------------

/// A value that can be computed while compiling: literals, consts, enum
/// values, struct literals of constants, and operators on these.
fn isConstant(c: *Checker, e: ast.Expr) bool {
    return switch (e.kind) {
        .string, .int, .float, .boolean => true,
        .ident => ast.findConst(c.file, e.text) != null,
        .field => e.lhs.?.kind == .ident and ast.findType(c.file, e.lhs.?.text) != null,
        .struct_lit => blk: {
            for (e.fields) |f| if (!isConstant(c, f.value)) break :blk false;
            break :blk true;
        },
        // a list with items is built at run time
        .list => e.items.len == 0,
        .index => false,
        .unary => isConstant(c, e.lhs.?.*),
        .binary => isConstant(c, e.lhs.?.*) and isConstant(c, e.rhs.?.*),
        .call => false,
    };
}

/// Types, constants and globals.
fn checkDecls(c: *Checker) void {
    const file = c.file;
    for (file.types, 0..) |td, i| {
        for (file.types[0..i]) |o| if (u.eql(o.name, td.name)) c.d.err("E007", td.line, td.col, u.fmt("type `{s}` is already declared on {s}", .{ td.name, ast.at(o.line) }));
        for (builtin_types) |bt| if (u.eql(bt, td.name)) c.d.err("E007", td.line, td.col, u.fmt("`{s}` is a built-in type", .{td.name}));
        if (file.findFn(td.name) != null) c.d.err("E007", td.line, td.col, u.fmt("`{s}` is both a type and a function", .{td.name}));
        if (td.kind == .@"opaque") {
            if (td.desc == null) c.d.warn("W102", td.line, td.col, u.fmt("say what `type {s}` is (`type {s} | ...`) so the AI knows what to define", .{ td.name, td.name }));
            continue;
        }
        if (td.fields.len == 0) c.d.err("E001", td.line, td.col, u.fmt("{s} `{s}` is empty", .{ @tagName(td.kind), td.name }));
        for (td.fields, 0..) |f, j| {
            for (td.fields[0..j]) |o| if (u.eql(o.name, f.name)) c.d.err("E007", f.line, f.col, u.fmt("`{s}` appears twice in `{s}`", .{ f.name, td.name }));
            if (f.ty) |t| {
                if (checkType(c, t, f.line, f.col) and f.default != null) {
                    const d = f.default.?;
                    if (!isConstant(c, d)) c.d.err("E026", f.line, f.col, u.fmt("the default of `{s}.{s}` must be a constant", .{ td.name, f.name }));
                    if (exprType(c, d, f.line, f.col)) |got| if (!fits(t, got, d)) {
                        c.d.err("E014", f.line, f.col, u.fmt("the default of `{s}.{s}` must be `{s}`, but `{s}` is `{s}`", .{ td.name, f.name, t, d.text, got }));
                    };
                }
                if (u.eql(baseType(t), "void") or u.eql(baseType(t), "never")) c.d.err("E014", f.line, f.col, u.fmt("`{s}` can't be the type of a field", .{t}));
            }
            if (f.desc) |d| checkWords(c, d, f.line, f.col);
        }
        if (td.kind == .@"struct") checkCycle(c, td, td.name, 0);
    }
    for (file.consts, 0..) |k, i| {
        for (file.consts[0..i]) |o| if (u.eql(o.name, k.name)) c.d.err("E007", k.line, k.col, u.fmt("`const {s}` is already declared on {s}", .{ k.name, ast.at(o.line) }));
        if (file.findLet(k.name) != null or file.findFn(k.name) != null) c.d.err("E007", k.line, k.col, u.fmt("`{s}` is declared twice", .{k.name}));
        if (!checkType(c, k.ty, k.line, k.col)) continue;
        if (!isConstant(c, k.value)) c.d.err("E026", k.line, k.col, u.fmt("`const {s}` must be computable while compiling (no calls); use `let` for a value set at run time", .{k.name}));
        if (exprType(c, k.value, k.line, k.col)) |got| if (!fits(k.ty, got, k.value)) {
            c.d.err("E014", k.line, k.col, u.fmt("`const {s}` is `{s}`, but `{s}` is `{s}`{s}", .{ k.name, k.ty, k.value.text, got, mismatchHint(k.ty, got) }));
        };
    }
    for (file.lets) |l| {
        if (!checkType(c, l.ty, l.line, l.col)) continue;
        const v = l.value orelse continue;
        if (!isConstant(c, v)) c.d.err("E026", l.line, l.col, u.fmt("the starting value of `let {s}` must be a constant; set it at run time in a function instead", .{l.name}));
        if (exprType(c, v, l.line, l.col)) |got| if (!fits(l.ty, got, v)) {
            c.d.err("E014", l.line, l.col, u.fmt("`let {s}` is `{s}`, but `{s}` is `{s}`{s}", .{ l.name, l.ty, v.text, got, mismatchHint(l.ty, got) }));
        };
    }
}

/// E025: a struct that contains itself by value would be infinitely big.
fn checkCycle(c: *Checker, root: ast.TypeDecl, name: []const u8, depth: usize) void {
    if (depth > 32) return;
    const td = ast.findType(c.file, name) orelse return;
    for (td.fields) |f| {
        const t = f.ty orelse continue;
        if (listElem(t) != null) continue; // a list holds its items elsewhere
        const inner = ast.findType(c.file, baseType(t)) orelse continue;
        if (u.eql(inner.name, root.name)) {
            c.d.err("E025", root.line, root.col, u.fmt("struct `{s}` contains itself (through `{s}.{s}`), so it would be infinitely big; use a list `[{s}]` instead", .{ root.name, td.name, f.name, root.name }));
            return;
        }
        if (inner.kind != .@"enum") checkCycle(c, root, inner.name, depth + 1);
    }
}

fn checkIf(c: *Checker, f: ast.If) void {
    switch (f.cond) {
        .expr => |e| if (exprType(c, e, f.line, f.col + 3)) |t| {
            if (!isBool(t)) c.d.err("E014", f.line, f.col + 3, u.fmt("an `if` condition must be `bool`, but `{s}` is `{s}`", .{ e.text, t }));
        },
        .prose => |text| {
            checkWords(c, text, f.line, f.col);
            checkTicks(c, text, f.line, f.col);
            c.useWords(text);
        },
    }
    if (f.cond == .expr) checkCondTruth(c, f.cond.expr, f.line, f.col + 3, "if");
    if (!f.chained) checkChain(c, f);
    checkBlock(c, f.then);
    if (f.else_body) |eb| checkBlock(c, eb);
}

/// Types a law can range over: yumc enumerates edge values and samples for them.
pub fn quantifiable(t: []const u8) bool {
    return u.eql(t, "int") or u.eql(t, "float") or u.eql(t, "bool") or u.eql(t, "str");
}

/// Names in a law must be parameters (which the law ranges over) or lets:
/// yumc runs the law outside the function, where locals don't exist.
fn checkLawNames(c: *Checker, e: ast.Expr, l: ast.Law) void {
    switch (e.kind) {
        .ident => if (c.lookup(e.text)) |loc| {
            if (!loc.is_param) {
                c.d.err("E010", l.line, l.col, u.fmt("a law can only use the function's parameters and lets, not the local `{s}`", .{e.text}));
            } else if (loc.ty) |t| if (!quantifiable(t)) {
                c.d.err("E016", l.line, l.col, u.fmt("a law can't range over `{s}: {s}`; laws range over int, float, bool and str parameters", .{ e.text, t }));
            };
        },
        .call => for (e.call.?.args) |a| checkLawNames(c, a, l),
        .unary => checkLawNames(c, e.lhs.?.*, l),
        .binary => {
            checkLawNames(c, e.lhs.?.*, l);
            checkLawNames(c, e.rhs.?.*, l);
        },
        else => {},
    }
}

fn checkLaw(c: *Checker, l: ast.Law) void {
    if (l.expr) |e| {
        if (exprType(c, e, l.line, l.col + 4)) |t| {
            if (!isBool(t)) c.d.err("E014", l.line, l.col + 4, u.fmt("a law must be a true/false property, but `{s}` is `{s}`", .{ e.text, t }));
        }
        checkLawNames(c, e, l);
        if (l.given) |g| {
            if (exprType(c, g, l.line, l.col + 4)) |t| {
                if (!isBool(t)) c.d.err("E014", l.line, l.col + 4, u.fmt("`given` needs a true/false condition, but `{s}` is `{s}`", .{ g.text, t }));
            }
            checkLawNames(c, g, l);
        }
    } else {
        checkWords(c, l.text, l.line, l.col + 4);
        checkTicks(c, l.text, l.line, l.col);
    }
}


/// E010: every `name` in backticks must be a parameter, local, `let` or function.
fn checkTicks(c: *Checker, text: []const u8, line: u32, col: u32) void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, text, open + 1, '`') orelse return;
        const name = text[open + 1 .. close];
        if (u.isIdent(name) and !c.use(name) and c.file.findFn(name) == null) {
            c.d.err("E010", line, col + @as(u32, @intCast(open)), u.fmt("`{s}` in backticks is not a parameter, local, `let` or function", .{name}));
        }
        i = close + 1;
    }
}

/// W101 filler words and W102 vague words.
fn checkWords(c: *Checker, text: []const u8, line: u32, col: u32) void {
    checkSpelling(c, text, line, col);
    for (canon.findWords(text, c.filler)) |h| {
        c.d.warn("W101", line, col + @as(u32, @intCast(h.start)), u.fmt("filler word `{s}` (removed before the AI sees it)", .{text[h.start .. h.start + h.len]}));
    }
    for (canon.findWords(text, &canon.vague_words)) |h| {
        c.d.warn("W102", line, col + @as(u32, @intCast(h.start)), u.fmt("vague word `{s}`: say what you mean so the AI doesn't have to guess", .{text[h.start .. h.start + h.len]}));
    }
}

/// Heuristic for W107: an intent that describes a loop that never ends.
fn looksEndless(stmts: []const ast.Stmt) bool {
    const words = [_][]const u8{ "endless", "forever", "infinite", "never ends", "main loop" };
    for (stmts) |s| switch (s) {
        .intent => |it| {
            if (canon.findWords(it.text, &words).len > 0) return true;
            if (looksEndless(it.children)) return true;
        },
        .@"while" => |w| if (w.cond == .expr and w.cond.expr.kind == .boolean and u.eql(w.cond.expr.text, "true") and !hasBreak(w.body)) return true,
        .@"if" => |f| {
            if (looksEndless(f.then)) return true;
            if (f.else_body) |eb| if (looksEndless(eb)) return true;
        },
        else => {},
    };
    return false;
}

fn containsWord(text: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, word)) |at| {
        const before_ok = at == 0 or !u.isIdentChar(text[at - 1]);
        const after_ok = at + word.len >= text.len or !u.isIdentChar(text[at + word.len]);
        if (before_ok and after_ok) return true;
        i = at + 1;
    }
    return false;
}

/// W110: likely typos in prose.
fn checkSpelling(c: *Checker, text: []const u8, line: u32, col: u32) void {
    for (spell.check(&c.speller, text)) |h| {
        c.d.warn("W110", line, col + @as(u32, @intCast(h.start)), u.fmt("possible typo `{s}`: did you mean `{s}`? (if it's right, add it to `words` in .yumconfig)", .{ text[h.start .. h.start + h.len], h.suggestion }));
    }
}

// ---- contradictions (logic.zig) -------------------------------------------------

fn logicCtx(c: *Checker) logic.Ctx {
    return .{ .ptr = c, .is_int = isIntCb };
}

fn isIntCb(ptr: *anyopaque, e: ast.Expr) bool {
    const c: *Checker = @ptrCast(@alignCast(ptr));
    return isIntExpr(c, e);
}

fn isIntExpr(c: *Checker, e: ast.Expr) bool {
    return switch (e.kind) {
        .int => true,
        .ident => blk: {
            if (c.lookup(e.text)) |loc| break :blk loc.ty != null and u.eql(loc.ty.?, "int");
            if (c.file.findLet(e.text)) |l| break :blk u.eql(l.ty, "int");
            break :blk false;
        },
        .call => blk: {
            const f = c.file.findFn(e.call.?.name) orelse break :blk false;
            const rt = f.ret_type orelse break :blk false;
            break :blk u.eql(rt, "int") or u.eql(rt, "!int");
        },
        .unary => isIntExpr(c, e.lhs.?.*),
        .binary => !u.eql(e.op, "/") and isIntExpr(c, e.lhs.?.*) and isIntExpr(c, e.rhs.?.*),
        else => false,
    };
}

/// E019 / W111: a condition that is decided before the program runs.
fn checkCondTruth(c: *Checker, e: ast.Expr, line: u32, col: u32, what: []const u8) void {
    switch (logic.truth(logicCtx(c), e)) {
        .always_false => c.d.err("E019", line, col, u.fmt("this {s} condition can never be true: `{s}`", .{ what, e.text })),
        .always_true => c.d.warn("W111", line, col, u.fmt("this {s} condition is always true: `{s}`", .{ what, e.text })),
        .unknown => {},
    }
}

/// W112: an `else if` branch that earlier branches already cover.
fn checkChain(c: *Checker, first: ast.If) void {
    var conds: std.ArrayList(ast.Expr) = .empty;
    var lines: std.ArrayList(u32) = .empty;
    var cur = first;
    while (true) {
        if (cur.cond != .expr) return;
        u.append(ast.Expr, &conds, cur.cond.expr);
        u.append(u32, &lines, cur.line);
        const eb = cur.else_body orelse break;
        if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) cur = eb[0].@"if" else break;
    }
    if (conds.items.len < 2) return;
    if (logic.deadBranch(logicCtx(c), conds.items)) |i| {
        c.d.warn("W112", lines.items[i], 1, u.fmt("this branch can never run: `{s}` is already covered by the conditions before it", .{conds.items[i].text}));
    }
}

/// E017: the same attribute key twice in one scope, with different values.
fn checkAttrDupes(c: *Checker, attrs: []const ast.Attr) void {
    for (attrs, 0..) |a, i| for (attrs[0..i]) |b| {
        if (u.eql(a.key, b.key) and !u.eql(a.value, b.value)) {
            c.d.err("E017", a.line, a.col, u.fmt("`~ {s}` is set twice in the same scope, and {s} says `{s}`: which one?", .{ a.key, ast.at(b.line), b.value }));
        }
    };
}

fn blockAttrs(stmts: []const ast.Stmt) []const ast.Attr {
    var out: std.ArrayList(ast.Attr) = .empty;
    for (stmts) |s| if (s == .attr) u.append(ast.Attr, &out, s.attr);
    return out.items;
}

/// Prose claims of a block: `|` lines and `~` values, nested intents
/// included, `if` branches not (they describe different cases).
fn collectClaims(c: *Checker, stmts: []const ast.Stmt, out: *std.ArrayList(logic.Claim)) void {
    checkAttrDupes(c, blockAttrs(stmts));
    for (stmts) |s| switch (s) {
        .intent => |it| {
            u.append(logic.Claim, out, .{ .text = it.text, .line = it.line, .col = if (it.text_col > 0) it.text_col else it.col + 2 });
            collectClaims(c, it.children, out);
        },
        .attr => |a| u.append(logic.Claim, out, .{ .text = a.value, .line = a.line, .col = a.col, .attr_key = a.key }),
        .@"if" => |f| {
            checkAttrDupes(c, blockAttrs(f.then));
            if (f.else_body) |eb| checkAttrDupes(c, blockAttrs(eb));
        },
        else => {},
    };
}

fn collectLaws(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Law)) void {
    for (stmts) |s| switch (s) {
        .law => |l| u.append(ast.Law, out, l),
        .intent => |it| collectLaws(it.children, out),
        else => {},
    };
}

/// E018 / E019 for one function: contradicting prose, laws that can't all hold.
fn checkFnLogic(c: *Checker, f: ast.Fn) void {
    var claims: std.ArrayList(logic.Claim) = .empty;
    // file attributes apply unless the function sets the same key itself
    const own = blockAttrs(f.body);
    for (c.file.attrs) |a| {
        var overridden = false;
        for (own) |o| if (u.eql(o.key, a.key)) {
            overridden = true;
        };
        if (!overridden) u.append(logic.Claim, &claims, .{ .text = a.value, .line = a.line, .col = a.col, .attr_key = a.key });
    }
    collectClaims(c, f.body, &claims);
    for (logic.proseConflicts(claims.items)) |k| {
        c.d.err("E018", k.b.line, k.b.col, u.fmt("this contradicts {s} (`{s}`): {s}", .{ ast.at(k.a.line), k.a.text, k.why }));
    }

    var ls: std.ArrayList(ast.Law) = .empty;
    collectLaws(f.body, &ls);
    for (ls.items) |l| {
        if (l.expr) |e| checkCondTruth(c, e, l.line, l.col + 4, "law");
        if (l.given) |g| if (logic.truth(logicCtx(c), g) == .always_false) {
            c.d.err("E019", l.line, l.col, u.fmt("`given {s}` can never be true, so this law checks nothing", .{g.text}));
        };
    }
    if (logic.conflictingLaws(logicCtx(c), ls.items)) |pair| {
        c.d.err("E019", pair[1].line, pair[1].col, u.fmt("this law and the one on {s} (`{s}`) can't both hold", .{ ast.at(pair[0].line), pair[0].text }));
    }
}

/// ", did you mean `color`?" when a field or variant name is one letter off.
fn didYouMean(td: ast.TypeDecl, name: []const u8) []const u8 {
    for (td.fields) |f| if (spell.oneEdit(name, f.name) or (name.len > 3 and std.ascii.eqlIgnoreCase(name, f.name))) return u.fmt("; did you mean `{s}`?", .{f.name});
    // also "colour" -> "color": one deletion away
    for (td.fields) |f| if (f.name.len + 1 == name.len and spell.oneEdit(f.name, name)) return u.fmt("; did you mean `{s}`?", .{f.name});
    return "";
}

/// A `break` that leaves this loop (not one inside a nested loop).
fn hasBreak(stmts: []const ast.Stmt) bool {
    for (stmts) |s| switch (s) {
        .@"break" => return true,
        .@"if" => |f| {
            if (hasBreak(f.then)) return true;
            if (f.else_body) |eb| if (hasBreak(eb)) return true;
        },
        .match => |m| for (m.cases) |cs| if (hasBreak(cs.body)) return true,
        .intent => |it| if (hasBreak(it.children)) return true,
        else => {},
    };
    return false;
}

fn checkWhile(c: *Checker, w: ast.While) void {
    switch (w.cond) {
        .expr => |e| {
            if (exprType(c, e, w.line, w.col + 6)) |t| {
                if (!isBool(t)) c.d.err("E014", w.line, w.col + 6, u.fmt("a `while` condition must be `bool`, but `{s}` is `{s}`", .{ e.text, t }));
            }
            // `while true` is the normal endless loop; only never-true is an error
            if (logic.truth(logicCtx(c), e) == .always_false) c.d.err("E019", w.line, w.col + 6, u.fmt("this `while` condition can never be true, so the loop never runs: `{s}`", .{e.text}));
        },
        .prose => |text| {
            checkWords(c, text, w.line, w.col);
            checkTicks(c, text, w.line, w.col);
            c.useWords(text);
        },
    }
    c.loop_depth += 1;
    checkBlock(c, w.body);
    c.loop_depth -= 1;
}

fn checkFor(c: *Checker, f: ast.For) void {
    var elem: ?[]const u8 = null;
    if (f.range_end) |end| {
        for ([_]ast.Expr{ f.iter, end }) |e| {
            if (exprType(c, e, f.line, f.col)) |t| {
                if (!u.eql(baseType(t), "int")) c.d.err("E014", f.line, f.col, u.fmt("a range `lo..hi` needs `int` bounds, but `{s}` is `{s}`", .{ e.text, t }));
            }
        }
        elem = "int";
        if (f.iter.kind == .int and end.kind == .int) {
            const lo = std.fmt.parseInt(i64, f.iter.text, 10) catch 0;
            const hi = std.fmt.parseInt(i64, end.text, 10) catch 0;
            if (hi <= lo) c.d.warn("W115", f.line, f.col, u.fmt("`{d}..{d}` is empty (the end is excluded), so the loop never runs", .{ lo, hi }));
        }
    } else if (exprType(c, f.iter, f.line, f.col)) |t| {
        if (listElem(t)) |e| {
            elem = e;
        } else {
            c.d.err("E014", f.line, f.col, u.fmt("`for` goes over a list `[T]` or a range `lo..hi`, but `{s}` is `{s}`", .{ f.iter.text, t }));
        }
    }
    const mark = c.scope.items.len;
    if (!u.eql(f.name, "_")) {
        if (c.lookup(f.name) != null or c.file.findLet(f.name) != null or ast.findConst(c.file, f.name) != null or c.file.findFn(f.name) != null) {
            c.d.err("E007", f.line, f.col, u.fmt("the loop variable `{s}` already exists; pick another name", .{f.name}));
        }
        u.append(Local, &c.scope, .{ .name = f.name, .ty = elem, .line = f.line, .col = f.col, .is_param = false, .is_loop = true });
    }
    c.loop_depth += 1;
    checkBlock(c, f.body);
    c.loop_depth -= 1;
    c.popScope(mark);
}
