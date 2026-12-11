//! The traditional compiler (SPEC.md 8.3): Yum -> Zig without the AI.
//!
//! Everything that is code is translated here, deterministically and for
//! free: types, constants, globals, signatures, bindings, assignments, `if`,
//! `match`, calls, returns and `explicit` blocks. What is prose becomes a
//! *hole* that Claude fills afterwards:
//!
//!   | make player              -> a statement hole
//!   | endless game loop { .. } -> a block hole: Claude writes the code around
//!                                 a `// yum:children` line, yumc puts the
//!                                 compiled children there
//!   if | the player is dead {  -> a condition hole (one expression)
//!   law | never allocates      -> a law hole (the body of a test)
//!
//! A function without prose has no holes and never reaches the AI.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const refs = @import("refs.zig");
const lower = @import("lower.zig");
const Config = @import("config.zig").Config;

// ---- names and types --------------------------------------------------------------

const zig_keywords = [_][]const u8{
    "addrspace", "align",  "allowzero", "and",         "anyframe",  "anytype",  "asm",       "break",   "callconv",    "catch",
    "comptime",  "const",  "continue",  "defer",       "else",      "enum",     "errdefer",  "error",   "export",      "extern",
    "fn",        "for",    "if",        "inline",      "linksection", "noalias", "noinline", "nosuspend", "opaque",    "or",
    "orelse",    "packed", "pub",       "resume",      "return",    "struct",   "suspend",   "switch",  "test",        "threadlocal",
    "try",       "type",   "union",     "unreachable", "var",       "volatile", "while",     "null",    "undefined",   "true",
    "false",     "bool",   "void",      "noreturn",    "anyerror",  "usize",    "isize",     "anyopaque", "comptime_int", "comptime_float",
    "f16",       "f32",    "f64",       "f80",         "f128",      "c_int",    "c_uint",    "c_long",  "c_char",
};

/// A Yum name as a Zig identifier.
pub fn ident(name: []const u8) []const u8 {
    // names the prelude uses; locals may not shadow them in Zig
    if (u.eql(name, "std") or u.eql(name, "c")) return u.fmt("{s}_", .{name});
    for (zig_keywords) |k| if (u.eql(name, k)) return u.fmt("@\"{s}\"", .{name});
    if (name.len > 1 and (name[0] == 'i' or name[0] == 'u')) {
        var digits = true;
        for (name[1..]) |ch| if (!std.ascii.isDigit(ch)) {
            digits = false;
        };
        if (digits) return u.fmt("@\"{s}\"", .{name});
    }
    return name;
}

/// A name, a field or an item: needs no parentheses before `.*`.
fn simplePath(e: ast.Expr) bool {
    return e.kind == .ident or e.kind == .field or e.kind == .index;
}

pub fn zigType(t: []const u8) []const u8 {
    if (t.len > 0 and t[0] == '!') return u.fmt("!{s}", .{zigType(t[1..])});
    if (t.len > 1 and t[0] == '?') return u.fmt("?{s}", .{zigType(t[1..])});
    if (ast.pointee(t)) |p| return u.fmt("*{s}", .{zigType(p)});
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') return u.fmt("std.ArrayList({s})", .{zigType(u.trim(t[1 .. t.len - 1]))});
    if (u.eql(t, "int")) return "i64";
    if (u.eql(t, "float")) return "f64";
    if (u.eql(t, "str")) return "[]const u8";
    if (u.eql(t, "never")) return "noreturn";
    if (ast.isClass(t)) return u.fmt("*{s}", .{t});
    return t; // bool, void, user types
}

fn baseType(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

/// `xs.len` on a list or a string (a struct field named `len` is still a field).
fn isLen(base_type: []const u8, field: []const u8) bool {
    return u.eql(field, "len") and (u.eql(base_type, "str") or isList(base_type));
}

/// `T` for `?T`; any other type as it is.
fn payloadOf(t: []const u8) []const u8 {
    return if (t.len > 1 and t[0] == '?') t[1..] else t;
}

fn isList(t: []const u8) bool {
    const b = baseType(t);
    return b.len >= 2 and b[0] == '[';
}

fn elemOf(t: []const u8) ?[]const u8 {
    const b = baseType(t);
    return if (b.len >= 2 and b[0] == '[' and b[b.len - 1] == ']') u.trim(b[1 .. b.len - 1]) else null;
}

fn isFloat(t: []const u8) bool {
    return u.eql(baseType(t), "float");
}

fn isOp(op: []const u8, comptime ops: []const []const u8) bool {
    inline for (ops) |o| if (u.eql(op, o)) return true;
    return false;
}

/// A number the Zig compiler knows while compiling (`3`, `-2`, `2 * 8`): it
/// takes whatever number type it meets, so it never needs a conversion.
fn isLiteral(e: ast.Expr) bool {
    return switch (e.kind) {
        .int, .float => true,
        .unary => u.eql(e.op, "-") and isLiteral(e.lhs.?.*),
        .binary => isOp(e.op, &.{ "+", "-", "*" }) and isLiteral(e.lhs.?.*) and isLiteral(e.rhs.?.*),
        else => false,
    };
}

// ---- expressions ------------------------------------------------------------------

pub const Var = struct { name: []const u8, ty: ?[]const u8, mutable: bool };

pub const Cx = struct {
    file: ast.File,
    f: ?ast.Fn = null,
    /// Prefix for parameter names (law tests use `yum_`).
    param_prefix: []const u8 = "",
    scope: std.ArrayList(Var) = .empty,
    /// Counter for unique labels (list literals).
    labels: u32 = 0,

    pub fn lookup(cx: *Cx, name: []const u8) ?Var {
        var i = cx.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (u.eql(cx.scope.items[i].name, name)) return cx.scope.items[i];
        }
        return null;
    }

    pub fn isParam(cx: *Cx, name: []const u8) ?ast.Param {
        const f = cx.f orelse return null;
        for (f.params) |p| if (u.eql(p.name, name)) return p;
        return null;
    }

    /// The type two numbers meet in: float if one is, else the specific
    /// integer type if one has one, else `int`.
    pub fn meet(cx: *Cx, l: ast.Expr, r: ast.Expr) []const u8 {
        return cx.meetOp("+", l, r);
    }

    /// The type `l op r` is worked out in; two integer types follow ast.mixInts,
    /// as the checker does.
    pub fn meetOp(cx: *Cx, op: []const u8, l: ast.Expr, r: ast.Expr) []const u8 {
        const lt = baseType(cx.typeOf(l));
        const rt = baseType(cx.typeOf(r));
        if (isFloat(lt) or isFloat(rt)) return "float";
        if (ast.unify(lt, rt)) |t| return t;
        if (ast.isInt(lt) and ast.isInt(rt)) return ast.mixInts(cx.file, op, l, lt, r, rt, .{ .ctx = cx, .f = typeCb }).ty;
        return lt;
    }

    fn typeCb(ctx: *anyopaque, e: ast.Expr) ?[]const u8 {
        const cx: *Cx = @ptrCast(@alignCast(ctx));
        return cx.typeOf(e);
    }

    /// Static type of an expression (the checker has already verified it).
    pub fn typeOf(cx: *Cx, e: ast.Expr) []const u8 {
        switch (e.kind) {
            .string => return "str",
            .int => return "int",
            .float => return "float",
            .boolean => return "bool",
            .null_lit => return "null",
            .ident => {
                if (cx.lookup(e.text)) |v| return v.ty orelse "int";
                if (cx.isParam(e.text)) |p| return p.ty;
                if (ast.findConst(cx.file, e.text)) |k| return k.ty;
                if (cx.file.findLet(e.text)) |l| return l.ty;
                if (ast.isMathConst(e.text)) return "float";
                return "int";
            },
            .field => {
                const base = e.lhs.?.*;
                if (base.kind == .ident) if (ast.findType(cx.file, base.text)) |td| return td.name;
                // `p.hp` on a pointer is the field of what it points at
                const whole = cx.typeOf(base);
                const bt = ast.pointee(whole) orelse whole;
                if (isLen(bt, e.op)) return "int";
                const td = ast.findType(cx.file, baseType(bt)) orelse return "int";
                const f = td.field(e.op) orelse return "int";
                return f.ty orelse td.name;
            },
            .struct_lit => return e.op,
            .list => {
                if (e.items.len == 0) return "[]";
                var el = baseType(cx.typeOf(e.items[0]));
                for (e.items[1..]) |it| el = ast.unify(el, cx.typeOf(it)) orelse el;
                return u.fmt("[{s}]", .{el});
            },
            .index => {
                const lt = cx.typeOf(e.lhs.?.*);
                if (ast.recordField(cx.file, baseType(lt), e.rhs.?.*)) |f| return f.ty orelse "int";
                return elemOf(lt) orelse "int";
            },
            .call => {
                const cl = e.call.?.*;
                if (std.mem.indexOfScalar(u8, cl.name, '.')) |dot| return cl.name[0..dot];
                if (cx.file.findFn(cl.name)) |f| return baseType(f.ret_type orelse "void");
                if (ast.findFileBuiltin(cl.name)) |fb| return baseType(fb.ret);
                if (u.eql(cl.name, "pop") and cl.args.len == 1) return elemOf(cx.typeOf(cl.args[0])) orelse "int";
                if (ast.isListMutator(cl.name)) return "void";
                if (ast.findTextBuiltin(cl.name)) |tb| return tb.ret;
                if (u.eql(cl.name, "str")) return "str";
                if (u.eql(cl.name, "float")) return "float";
                if (ast.isSizedInt(cl.name)) return cl.name;
                if (cl.args.len == 2 and (u.eql(cl.name, "min") or u.eql(cl.name, "max"))) return cx.meet(cl.args[0], cl.args[1]);
                if (cl.args.len == 1 and u.eql(cl.name, "abs")) return baseType(cx.typeOf(cl.args[0]));
                if (ast.isMathFn(cl.name)) return if (u.eql(cl.name, "floor") or u.eql(cl.name, "ceil") or u.eql(cl.name, "round")) "int" else "float";
                if (u.eql(cl.name, "rand") and cx.file.findFn("rand") == null) return if (cl.args.len == 0 or isFloat(cx.typeOf(cl.args[0])) or (cl.args.len == 2 and isFloat(cx.typeOf(cl.args[1])))) "float" else baseType(cx.typeOf(cl.args[0]));
                if (u.eql(cl.name, "factorial") and cl.args.len == 1 and cx.file.findFn("factorial") == null) return baseType(cx.typeOf(cl.args[0]));
                if (u.eql(cl.name, "print") or u.eql(cl.name, "append") or u.eql(cl.name, "assert")) return "void";
                return "int"; // int(), len()
            },
            .unary => {
                if (u.eql(e.op, "not")) return "bool";
                const t = cx.typeOf(e.lhs.?.*);
                if (u.eql(e.op, "&")) return u.fmt("*{s}", .{baseType(t)});
                if (u.eql(e.op, "*")) return ast.pointee(t) orelse "int";
                return baseType(t);
            },
            .binary => {
                if (u.eql(e.op, "orelse")) {
                    const rt = cx.typeOf(e.rhs.?.*);
                    return if (rt.len > 1 and rt[0] == '?') rt else payloadOf(cx.typeOf(e.lhs.?.*));
                }
                if (u.eql(e.op, "+") and u.eql(baseType(cx.typeOf(e.lhs.?.*)), "str")) return "str";
                if (u.eql(e.op, "^")) return if (isFloat(cx.typeOf(e.lhs.?.*)) or isFloat(cx.typeOf(e.rhs.?.*))) "float" else baseType(cx.typeOf(e.lhs.?.*));
                if (isOp(e.op, &.{ "+", "-", "*", "/", "%", "&", "xor" })) return cx.meetOp(e.op, e.lhs.?.*, e.rhs.?.*);
                if (isOp(e.op, &.{ "<<", ">>" })) return baseType(cx.typeOf(e.lhs.?.*));
                return "bool";
            },
        }
    }

    /// `e` where its value is kept (a variable, a field, a list item): a list
    /// that belongs to another variable is copied, so the two never share
    /// their items. Lists are values, like everything else in Yum.
    pub fn stored(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        const z = cx.exprAs(e, want_type);
        if (!isList(want_type) or (e.kind != .ident and e.kind != .field and e.kind != .index)) return z;
        return u.fmt("({s}.clone(std.heap.page_allocator) catch @panic(\"out of memory\"))", .{z});
    }

    /// `e` as the value a function returns: a local list is handed over as it
    /// is, any other list is copied.
    pub fn returned(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        if (e.kind == .ident and cx.lookup(e.text) != null and cx.isParam(e.text) == null) return cx.exprAs(e, want_type);
        return cx.stored(e, want_type);
    }

    /// `e` as Zig where a `want` is expected: an integer of another size is
    /// converted (`int` adapts to the specific type it meets), and a list
    /// literal gets the item type that is wanted.
    pub fn exprAs(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        // a `?T` is filled like a T
        const want = payloadOf(baseType(want_type));
        if (e.kind == .list) return cx.listLit(e, elemOf(want));
        if (u.eql(want, "float") and !isLiteral(e) and ast.isInt(baseType(cx.typeOf(e)))) return u.fmt("@as(f64, @floatFromInt({s}))", .{cx.expr(e)});
        if (ast.isInt(want) and !isLiteral(e)) {
            const got = baseType(cx.typeOf(e));
            if (ast.isInt(got) and !u.eql(zigType(got), zigType(want))) {
                return u.fmt("@as({s}, @intCast({s}))", .{ zigType(want), cx.expr(e) });
            }
        }
        return cx.expr(e);
    }

    /// `pi` or `tau` that no local, parameter, constant or global hides.
    pub fn isMathConst(cx: *Cx, name: []const u8) bool {
        return ast.isMathConst(name) and cx.lookup(name) == null and cx.isParam(name) == null and ast.findConst(cx.file, name) == null and cx.file.findLet(name) == null;
    }

    /// `e` as an f64, whatever number it is.
    pub fn asFloat(cx: *Cx, e: ast.Expr) []const u8 {
        if (isFloat(cx.typeOf(e))) return cx.expr(e);
        if (isLiteral(e)) return u.fmt("@as(f64, {s})", .{cx.expr(e)});
        return u.fmt("@as(f64, @floatFromInt({s}))", .{cx.expr(e)});
    }

    /// A list literal allocates; lists live as long as the program.
    fn listLit(cx: *Cx, e: ast.Expr, want_elem: ?[]const u8) []const u8 {
        if (e.items.len == 0) return ".empty";
        const el = want_elem orelse elemOf(cx.typeOf(e)).?;
        cx.labels += 1;
        const n = cx.labels;
        const elem = zigType(el);
        var s: u.Str = .empty;
        u.putf(&s, "yum_list{d}: {{ var yum_l{d}: std.ArrayList({s}) = .empty; yum_l{d}.appendSlice(std.heap.page_allocator, &[_]{s}{{", .{ n, n, elem, n, elem });
        for (e.items, 0..) |it, i| u.putf(&s, "{s} {s}", .{ if (i > 0) "," else "", cx.stored(it, el) });
        u.putf(&s, " }}) catch @panic(\"out of memory\"); break :yum_list{d} yum_l{d}; }}", .{ n, n });
        return s.items;
    }

    pub fn expr(cx: *Cx, e: ast.Expr) []const u8 {
        switch (e.kind) {
            .string, .int, .float, .boolean, .null_lit => return e.text,
            .ident => {
                if (cx.lookup(e.text) == null) if (cx.isParam(e.text) != null) return if (cx.param_prefix.len > 0) u.fmt("{s}{s}", .{ cx.param_prefix, e.text }) else ident(e.text);
                if (cx.isMathConst(e.text)) return u.fmt("@as(f64, std.math.{s})", .{e.text});
                return ident(e.text);
            },
            .field => {
                const base = e.lhs.?.*;
                if (base.kind == .ident) if (ast.findType(cx.file, base.text)) |td| {
                    if (td.kind == .@"union") return u.fmt("{s}{{ .{s} = {{}} }}", .{ td.name, ident(e.op) });
                    return u.fmt("{s}.{s}", .{ td.name, ident(e.op) });
                };
                const bwhole = cx.typeOf(base);
                const btype = ast.pointee(bwhole) orelse bwhole;
                if (isLen(btype, e.op)) {
                    // `xs.len`: the length of a list or a string, as an `int`
                    const inner = cx.expr(base);
                    return if (isList(btype)) u.fmt("@as(i64, @intCast({s}.items.len))", .{inner}) else u.fmt("@as(i64, @intCast({s}.len))", .{inner});
                }
                return u.fmt("{s}.{s}", .{ cx.expr(base), ident(e.op) });
            },
            .struct_lit => {
                const td = ast.findType(cx.file, e.op);
                var s: u.Str = .empty;
                u.putf(&s, "{s}{{", .{e.op});
                for (e.fields, 0..) |f, i| {
                    const ft = if (td) |t| (if (t.field(f.name)) |fd| fd.ty else null) else null;
                    u.putf(&s, "{s} .{s} = {s}", .{ if (i > 0) "," else "", ident(f.name), if (ft) |t| cx.stored(f.value, t) else cx.expr(f.value) });
                }
                // a field left out, without a default, starts at its zero value
                var n = e.fields.len;
                if (td) |t| for (t.fields) |fd| {
                    const ft = fd.ty orelse continue;
                    if (fd.default != null or isList(ft) or ft[0] == '?') continue;
                    const given = for (e.fields) |f| {
                        if (u.eql(f.name, fd.name)) break true;
                    } else false;
                    if (given) continue;
                    u.putf(&s, "{s} .{s} = {s}", .{ if (n > 0) "," else "", ident(fd.name), zeroValue(cx.file, ft, 0) });
                    n += 1;
                };
                u.put(&s, if (n > 0) " }" else "}");
                // an object of a class lives on the heap until `free` or `destroy`
                if (td != null and td.?.kind == .class) return u.fmt("yum_mem.new({s}, {s})", .{ e.op, s.items });
                return s.items;
            },
            .list => return cx.listLit(e, null),
            .index => {
                if (ast.recordField(cx.file, baseType(cx.typeOf(e.lhs.?.*)), e.rhs.?.*)) |f| return u.fmt("{s}.{s}", .{ cx.expr(e.lhs.?.*), ident(f.name) });
                return u.fmt("{s}.items[@intCast({s})]", .{ cx.expr(e.lhs.?.*), cx.expr(e.rhs.?.*) });
            },
            .call => return cx.call(e.call.?.*),
            .unary => {
                const z = cx.expr(e.lhs.?.*);
                // `&x` is `&x`; `*p` is `p.*`
                if (u.eql(e.op, "&")) return u.fmt("&{s}", .{z});
                if (u.eql(e.op, "*")) return if (simplePath(e.lhs.?.*)) u.fmt("{s}.*", .{z}) else u.fmt("({s}).*", .{z});
                return if (u.eql(e.op, "not")) u.fmt("!({s})", .{z}) else u.fmt("-({s})", .{z});
            },
            .binary => {
                const op = e.op;
                const le = e.lhs.?.*;
                const re = e.rhs.?.*;
                if (u.eql(op, "=>")) return u.fmt("(!({s}) or ({s}))", .{ cx.expr(le), cx.expr(re) });
                if (u.eql(op, "orelse")) return u.fmt("({s} orelse {s})", .{ cx.expr(le), cx.exprAs(re, payloadOf(cx.typeOf(le))) });
                if (u.eql(op, "and") or u.eql(op, "or")) return u.fmt("({s} {s} {s})", .{ cx.expr(le), op, cx.expr(re) });
                const lt = baseType(cx.typeOf(le));
                if (u.eql(lt, "str") and (u.eql(op, "==") or u.eql(op, "!="))) {
                    const eq = u.fmt("std.mem.eql(u8, {s}, {s})", .{ cx.expr(le), cx.expr(re) });
                    return if (u.eql(op, "!=")) u.fmt("!{s}", .{eq}) else eq;
                }
                if (u.eql(lt, "str") and u.eql(op, "+")) return u.fmt("yum_str.concat({s}, {s})", .{ cx.expr(le), cx.expr(re) });
                if (u.eql(op, "^")) {
                    // a float on either side: std.math.pow; two integers: std.math.powi, in the base's type
                    if (isFloat(cx.typeOf(le)) or isFloat(cx.typeOf(re))) return u.fmt("std.math.pow(f64, {s}, {s})", .{ cx.asFloat(le), cx.asFloat(re) });
                    const zt = zigType(lt);
                    return u.fmt("(std.math.powi({s}, {s}, @intCast({s})) catch @panic(\"`{s}` doesn't fit in {s}, or is a fraction (use a float)\"))", .{ zt, cx.expr(le), cx.expr(re), escape(e.text), lt });
                }
                if (isOp(op, &.{ "<<", ">>" })) {
                    return u.fmt("std.math.{s}({s}, {s}, {s})", .{ if (op[0] == '<') "shl" else "shr", zigType(lt), cx.expr(le), cx.expr(re) });
                }
                // comparing integers of different types needs no conversion, and
                // must not fail on a value the other type can't hold (-1 < a u32)
                if (isOp(op, &.{ "==", "!=", "<", "<=", ">", ">=" }) and ast.isInt(lt) and !isLiteral(le) and !isLiteral(re)) {
                    const rt = baseType(cx.typeOf(re));
                    if (ast.isInt(rt) and !u.eql(zigType(lt), zigType(rt))) {
                        const how = if (u.eql(op, "==")) "eq" else if (u.eql(op, "!=")) "neq" else if (u.eql(op, "<")) "lt" else if (u.eql(op, "<=")) "lte" else if (u.eql(op, ">")) "gt" else "gte";
                        return u.fmt("std.math.compare({s}, .{s}, {s})", .{ cx.expr(le), how, cx.expr(re) });
                    }
                }
                // both sides as the type they meet in
                var l = cx.expr(le);
                var r = cx.expr(re);
                var float = false;
                if (ast.isInt(lt) or isFloat(lt)) {
                    const m = cx.meetOp(op, le, re);
                    float = isFloat(m);
                    l = cx.exprAs(le, m);
                    r = cx.exprAs(re, m);
                }
                // two float constants: worked out as f64, as at run time (0.1 + 0.2 is 0.30000000000000004)
                if (float and isLiteral(le) and isLiteral(re)) l = u.fmt("@as(f64, {s})", .{l});
                if (u.eql(op, "/") and !float) return u.fmt("@divTrunc({s}, {s})", .{ l, r });
                if (u.eql(op, "%")) return u.fmt("@rem({s}, {s})", .{ l, r });
                return u.fmt("({s} {s} {s})", .{ l, if (u.eql(op, "xor")) "^" else op, r });
            },
        }
    }

    /// `print(a, b)`: `std.debug.print("{s} {d}\n", .{ a, b })`.
    fn printCall(cx: *Cx, c: ast.Call) []const u8 {
        var fmt_s: u.Str = .empty;
        var args: u.Str = .empty;
        for (c.args, 0..) |a, i| {
            if (i > 0) {
                u.put(&fmt_s, " ");
                u.put(&args, ", ");
            }
            const t = baseType(cx.typeOf(a));
            const z = cx.expr(a);
            if (u.eql(t, "str")) {
                u.put(&fmt_s, "{s}");
                u.put(&args, z);
            } else if (isFloat(t)) {
                // as an f64: a constant like `0.1 + 0.2` would print with all the digits of a comptime float
                u.put(&fmt_s, "{d}");
                u.putf(&args, "@as(f64, {s})", .{z});
            } else if (ast.isInt(t)) {
                u.put(&fmt_s, "{d}");
                u.put(&args, z);
            } else if (u.eql(t, "bool")) {
                u.put(&fmt_s, "{s}");
                u.putf(&args, "if ({s}) \"true\" else \"false\"", .{z});
            } else {
                u.put(&fmt_s, "{s}");
                u.putf(&args, "@tagName({s})", .{z});
            }
        }
        return u.fmt("std.debug.print(\"{s}\\n\", .{{{s}{s}{s}}})", .{ fmt_s.items, if (args.items.len > 0) " " else "", args.items, if (args.items.len > 0) " " else "" });
    }

    /// Builtin functions with one or two arguments, or null.
    /// `rand(...)` and `n!` (`factorial(n)`), through the `yum_math` helpers.
    fn mathCall(cx: *Cx, c: ast.Call) []const u8 {
        if (u.eql(c.name, "factorial")) return u.fmt("@as({s}, @intCast(yum_math.factorial(@intCast({s}))))", .{ zigType(baseType(cx.typeOf(c.args[0]))), cx.expr(c.args[0]) });
        if (c.args.len == 0) return "yum_math.unit()";
        if (isFloat(cx.typeOf(c.args[0])) or (c.args.len == 2 and isFloat(cx.typeOf(c.args[1])))) {
            if (c.args.len == 1) return u.fmt("(yum_math.unit() * {s})", .{cx.asFloat(c.args[0])});
            return u.fmt("yum_math.betweenFloat({s}, {s})", .{ cx.asFloat(c.args[0]), cx.asFloat(c.args[1]) });
        }
        const zt = zigType(baseType(cx.typeOf(c.args[0])));
        if (c.args.len == 1) return u.fmt("@as({s}, @intCast(yum_math.below(@intCast({s}))))", .{ zt, cx.expr(c.args[0]) });
        return u.fmt("@as({s}, @intCast(yum_math.between(@intCast({s}), @intCast({s}))))", .{ zt, cx.expr(c.args[0]), cx.expr(c.args[1]) });
    }

    fn builtin(cx: *Cx, c: ast.Call) ?[]const u8 {
        const name = c.name;
        if (u.eql(name, "rand") or u.eql(name, "factorial")) return cx.mathCall(c);
        if (c.args.len == 2) {
            if (u.eql(name, "append")) {
                const el = elemOf(cx.typeOf(c.args[0]));
                return u.fmt("{s}.append(std.heap.page_allocator, {s}) catch @panic(\"out of memory\")", .{ cx.expr(c.args[0]), if (el) |t| cx.stored(c.args[1], t) else cx.expr(c.args[1]) });
            }
            if (u.eql(name, "min") or u.eql(name, "max")) {
                const m = cx.meet(c.args[0], c.args[1]);
                return u.fmt("@as({s}, @{s}({s}, {s}))", .{ zigType(m), name, cx.exprAs(c.args[0], m), cx.exprAs(c.args[1], m) });
            }
            return null;
        }
        if (c.args.len != 1) return null;
        const arg = c.args[0];
        const a = cx.expr(arg);
        const at = baseType(cx.typeOf(arg));
        if (u.eql(name, "float")) return if (isFloat(at)) u.fmt("@as(f64, {s})", .{a}) else if (isLiteral(arg)) u.fmt("@as(f64, {s})", .{a}) else u.fmt("@as(f64, @floatFromInt({s}))", .{a});
        if (u.eql(name, "int") or ast.isSizedInt(name)) {
            const zt = zigType(name);
            if (isFloat(at)) return u.fmt("@as({s}, @intFromFloat({s}))", .{ zt, a });
            if (isLiteral(arg) or u.eql(zigType(at), zt)) return u.fmt("@as({s}, {s})", .{ zt, a });
            return u.fmt("@as({s}, @intCast({s}))", .{ zt, a });
        }
        if (u.eql(name, "len")) return if (isList(cx.typeOf(arg))) u.fmt("@as(i64, @intCast({s}.items.len))", .{a}) else u.fmt("@as(i64, @intCast({s}.len))", .{a});
        if (u.eql(name, "abs")) {
            if (isFloat(at)) return u.fmt("@abs(@as(f64, {s}))", .{a});
            // @abs of a signed integer gives the unsigned type: convert it back
            return u.fmt("@as({s}, @intCast(@abs(@as({s}, {s}))))", .{ zigType(at), zigType(at), a });
        }
        if (ast.isMathFn(name)) {
            const x = cx.asFloat(arg);
            if (u.eql(name, "floor") or u.eql(name, "ceil") or u.eql(name, "round")) return u.fmt("@as(i64, @intFromFloat(@{s}({s})))", .{ name, x });
            return u.fmt("@{s}({s})", .{ if (u.eql(name, "ln")) "log" else name, x });
        }
        if (u.eql(name, "free") or u.eql(name, "destroy")) return u.fmt("yum_mem.{s}({s})", .{ name, a });
        if (u.eql(name, "assert")) {
            return u.fmt("if (!({s})) @panic(\"assert failed on line {d}: {s}\")", .{ a, c.line, escape(arg.text) });
        }
        return null;
    }

    fn call(cx: *Cx, c: ast.Call) []const u8 {
        if (std.mem.indexOfScalar(u8, c.name, '.')) |dot| {
            const tname = c.name[0..dot];
            const vname = c.name[dot + 1 ..];
            const payload = if (ast.findType(cx.file, tname)) |td| (if (td.field(vname)) |v| v.ty else null) else null;
            return u.fmt("{s}{{ .{s} = {s} }}", .{ tname, ident(vname), if (payload) |t| cx.stored(c.args[0], t) else cx.expr(c.args[0]) });
        }
        const callee = cx.file.findFn(c.name);
        if (callee == null) {
            if (u.eql(c.name, "print")) return cx.printCall(c);
            if (cx.builtin(c)) |z| return z;
            if (ast.isListMutator(c.name) and !u.eql(c.name, "append") and c.args.len > 0) {
                const l = cx.expr(c.args[0]);
                const el = elemOf(cx.typeOf(c.args[0])) orelse "int";
                const T = zigType(el);
                if (u.eql(c.name, "remove") and c.args.len == 2) return u.fmt("_ = {s}.orderedRemove(@intCast({s}))", .{ l, cx.expr(c.args[1]) });
                if (u.eql(c.name, "insert") and c.args.len == 3) return u.fmt("{s}.insert(std.heap.page_allocator, @intCast({s}), {s}) catch @panic(\"out of memory\")", .{ l, cx.expr(c.args[1]), cx.stored(c.args[2], el) });
                if (u.eql(c.name, "pop")) return u.fmt("({s}.pop() orelse @panic(\"pop from an empty list\"))", .{l});
                if (u.eql(c.name, "clear")) return u.fmt("{s}.clearRetainingCapacity()", .{l});
                if (u.eql(c.name, "reverse")) return u.fmt("std.mem.reverse({s}, {s}.items)", .{ T, l });
                if (u.eql(c.name, "sort")) {
                    if (u.eql(el, "str")) return u.fmt("std.mem.sort([]const u8, {s}.items, {{}}, yum_str.less)", .{l});
                    return u.fmt("std.mem.sort({s}, {s}.items, {{}}, std.sort.asc({s}))", .{ T, l, T });
                }
            }
            if ((u.eql(c.name, "contains") or u.eql(c.name, "find")) and c.args.len == 2 and isList(cx.typeOf(c.args[0]))) {
                const el = elemOf(cx.typeOf(c.args[0])) orelse "int";
                return u.fmt("yum_str.{s}({s}, {s}.items, {s})", .{ if (u.eql(c.name, "find")) "index" else "has", zigType(el), cx.expr(c.args[0]), cx.exprAs(c.args[1], el) });
            }
            if (ast.findTextBuiltin(c.name)) |tb| {
                var s: u.Str = .empty;
                u.putf(&s, "yum_str.{s}(", .{tb.name});
                for (c.args, 0..) |a, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", if (i < tb.params.len) cx.exprAs(a, tb.params[i]) else cx.expr(a) });
                u.put(&s, ")");
                return s.items;
            }
            if (u.eql(c.name, "str") and c.args.len == 1) {
                // what `print` shows for the value
                const t = baseType(cx.typeOf(c.args[0]));
                const z = cx.expr(c.args[0]);
                if (u.eql(t, "str")) return z;
                if (ast.isInt(t)) return u.fmt("yum_str.int({s})", .{z});
                if (isFloat(t)) return u.fmt("yum_str.float({s})", .{z});
                if (u.eql(t, "bool")) return u.fmt("(if ({s}) \"true\" else \"false\")", .{z});
                return u.fmt("@tagName({s})", .{z});
            }
            if (ast.findFileBuiltin(c.name)) |fb| {
                // compiled helpers in the `builtins` section; open_file and open_folder share one
                const helper = if (u.startsWith(fb.name, "open_")) "open" else fb.name;
                // a value that can fail is wrapped: `(try yum_fs.list_folder(p)).items`
                const wrap = fb.ret[0] == '!' and !u.eql(fb.ret, "!void");
                var s: u.Str = .empty;
                u.putf(&s, "{s}{s}yum_fs.{s}(", .{ if (wrap) "(" else "", if (fb.ret[0] == '!') "try " else "", helper });
                for (c.args, 0..) |a, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", cx.exprAs(a, "str") });
                u.put(&s, if (wrap) "))" else ")");
                return s.items;
            }
        }
        var s: u.Str = .empty;
        const rt = if (callee) |f| f.ret_type orelse "" else "";
        const fails = rt.len > 0 and rt[0] == '!';
        // a value that can fail is wrapped, so `(try load()).items` and `(try f()) + 1` parse
        const wrap = fails and !u.eql(rt, "!void") and !u.eql(rt, "!never");
        if (wrap) u.put(&s, "(");
        if (fails) u.put(&s, "try ");
        u.putf(&s, "{s}(", .{ident(c.name)});
        for (c.args, 0..) |a, i| {
            const want = if (callee) |f| (if (i < f.params.len) f.params[i].ty else null) else null;
            u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", if (want) |t| cx.exprAs(a, t) else cx.expr(a) });
        }
        u.put(&s, if (wrap) "))" else ")");
        return s.items;
    }
};

// ---- the compiler-owned `types` section ----------------------------------------------

/// Constants, types and globals as Zig, or "" if there are none.
pub fn typesSection(cfg: Config, file: ast.File) []const u8 {
    if (file.types.len + file.consts.len + file.lets.len == 0) return "";
    const cp = cfg.comment();
    return u.fmt("{s} yum:begin types\n{s} Compiled by yumc from the declarations in {s}, not by the AI.\n{s}{s} yum:end types", .{ cp, cp, file.path, typesBody(file, null), cp });
}

/// The Zig behind the file builtins (`read_file`, ...), keyed by helper name.
const fs_helpers = [_]struct { name: []const u8, code: []const u8 }{
    .{ .name = "input", .code =
    \\    var yum_in_buf: [4096]u8 = undefined;
    \\    var yum_in: ?std.Io.File.Reader = null;
    \\    pub fn input(yum_prompt: []const u8) []const u8 {
    \\        // `print` writes to stderr, unbuffered: the prompt shows before the program waits
    \\        std.debug.print("{s}", .{yum_prompt});
    \\        if (yum_in == null) yum_in = std.Io.File.stdin().reader(yum_io(), &yum_in_buf);
    \\        const yum_line = (yum_in.?.interface.takeDelimiter('\n') catch return "") orelse return "";
    \\        const yum_text = std.mem.trimEnd(u8, yum_line, "\r");
    \\        return yum_gpa.dupe(u8, yum_text) catch "";
    \\    }
    },
    .{ .name = "read_file", .code =
    \\    pub fn read_file(yum_path: []const u8) ![]const u8 {
    \\        return std.Io.Dir.cwd().readFileAlloc(yum_io(), yum_path, yum_gpa, .unlimited);
    \\    }
    },
    .{ .name = "write_file", .code =
    \\    pub fn write_file(yum_path: []const u8, yum_text: []const u8) !void {
    \\        try std.Io.Dir.cwd().writeFile(yum_io(), .{ .sub_path = yum_path, .data = yum_text });
    \\    }
    },
    .{ .name = "append_file", .code =
    \\    pub fn append_file(yum_path: []const u8, yum_text: []const u8) !void {
    \\        const yum_f = try std.Io.Dir.cwd().createFile(yum_io(), yum_path, .{ .truncate = false });
    \\        defer yum_f.close(yum_io());
    \\        try yum_f.writePositionalAll(yum_io(), yum_text, try yum_f.length(yum_io()));
    \\    }
    },
    .{ .name = "delete_file", .code =
    \\    pub fn delete_file(yum_path: []const u8) !void {
    \\        try std.Io.Dir.cwd().deleteFile(yum_io(), yum_path);
    \\    }
    },
    .{ .name = "file_exists", .code =
    \\    pub fn file_exists(yum_path: []const u8) bool {
    \\        std.Io.Dir.cwd().access(yum_io(), yum_path, .{}) catch return false;
    \\        return true;
    \\    }
    },
    .{ .name = "list_folder", .code =
    \\    /// Names of the entries, sorted.
    \\    pub fn list_folder(yum_path: []const u8) !std.ArrayList([]const u8) {
    \\        var yum_dir = try std.Io.Dir.cwd().openDir(yum_io(), yum_path, .{ .iterate = true });
    \\        defer yum_dir.close(yum_io());
    \\        var yum_names: std.ArrayList([]const u8) = .empty;
    \\        var yum_it = yum_dir.iterate();
    \\        while (try yum_it.next(yum_io())) |yum_entry| try yum_names.append(yum_gpa, try yum_gpa.dupe(u8, yum_entry.name));
    \\        std.mem.sort([]const u8, yum_names.items, {}, struct {
    \\            fn yum_lt(_: void, yum_a: []const u8, yum_b: []const u8) bool {
    \\                return std.mem.lessThan(u8, yum_a, yum_b);
    \\            }
    \\        }.yum_lt);
    \\        return yum_names;
    \\    }
    },
    .{ .name = "make_folder", .code =
    \\    /// Also makes the folders above it; fine if it exists.
    \\    pub fn make_folder(yum_path: []const u8) !void {
    \\        try std.Io.Dir.cwd().createDirPath(yum_io(), yum_path);
    \\    }
    },
    .{ .name = "delete_folder", .code =
    \\    /// With everything in it.
    \\    pub fn delete_folder(yum_path: []const u8) !void {
    \\        try std.Io.Dir.cwd().deleteTree(yum_io(), yum_path);
    \\    }
    },
    .{ .name = "open", .code =
    \\    /// open_file / open_folder: show it in the system's default app.
    \\    pub fn open(yum_path: []const u8) !void {
    \\        const yum_argv: []const []const u8 = switch (@import("builtin").os.tag) {
    \\            .windows => &.{ "explorer.exe", yum_path },
    \\            .macos => &.{ "open", yum_path },
    \\            else => &.{ "xdg-open", yum_path },
    \\        };
    \\        var yum_child = try std.process.spawn(yum_io(), .{ .argv = yum_argv, .stdout = .ignore, .stderr = .ignore });
    \\        _ = try yum_child.wait(yum_io());
    \\    }
    },
};

/// The Zig behind objects of classes: `Name{ ... }`, `free` and `destroy` (SPEC.md 4.3b).
/// `rand` (seeded from the system once) and `n!`.
const math_helpers =
    \\const yum_math = struct {
    \\    var yum_prng: ?std.Random.DefaultPrng = null;
    \\    fn yum_rng() std.Random {
    \\        if (yum_prng == null) {
    \\            var yum_seed: u64 = undefined;
    \\            std.Io.random(std.Io.Threaded.global_single_threaded.io(), std.mem.asBytes(&yum_seed));
    \\            yum_prng = std.Random.DefaultPrng.init(yum_seed);
    \\        }
    \\        return yum_prng.?.random();
    \\    }
    \\    pub fn unit() f64 {
    \\        return yum_rng().float(f64);
    \\    }
    \\    pub fn below(yum_n: i64) i64 {
    \\        if (yum_n <= 0) @panic("rand(n) needs n > 0");
    \\        return yum_rng().intRangeLessThan(i64, 0, yum_n);
    \\    }
    \\    pub fn between(yum_a: i64, yum_b: i64) i64 {
    \\        if (yum_b < yum_a) @panic("rand(a, b) needs a <= b");
    \\        return yum_rng().intRangeAtMost(i64, yum_a, yum_b);
    \\    }
    \\    pub fn betweenFloat(yum_a: f64, yum_b: f64) f64 {
    \\        return yum_a + (yum_b - yum_a) * unit();
    \\    }
    \\    pub fn factorial(yum_n: i64) i64 {
    \\        if (yum_n < 0) @panic("n! needs n >= 0");
    \\        var yum_r: i64 = 1;
    \\        var yum_i: i64 = 2;
    \\        while (yum_i <= yum_n) : (yum_i += 1) yum_r = std.math.mul(i64, yum_r, yum_i) catch @panic("n! is too large for an integer");
    \\        return yum_r;
    \\    }
    \\};
    \\
;

const mem_helpers =
    \\const yum_mem = struct {
    \\    const yum_a = std.heap.smp_allocator;
    \\    fn yum_oom() noreturn {
    \\        @panic("out of memory");
    \\    }
    \\    pub fn new(comptime T: type, yum_v: T) *T {
    \\        const yum_p = yum_a.create(T) catch yum_oom();
    \\        yum_p.* = yum_v;
    \\        return yum_p;
    \\    }
    \\    /// The object, and the lists it holds; not the objects it points to.
    \\    pub fn free(yum_p: anytype) void {
    \\        switch (@typeInfo(@TypeOf(yum_p))) {
    \\            .optional => if (yum_p) |yum_q| free(yum_q),
    \\            else => release(@typeInfo(@TypeOf(yum_p)).pointer.child)(@intFromPtr(yum_p)),
    \\        }
    \\    }
    \\    /// The object and every object it reaches, each once (cycles too).
    \\    pub fn destroy(yum_p: anytype) void {
    \\        var yum_w: Walk = .{};
    \\        defer yum_w.seen.deinit(yum_a);
    \\        defer yum_w.todo.deinit(yum_a);
    \\        reach(@TypeOf(yum_p), &yum_p, &yum_w);
    \\        while (yum_w.todo.pop()) |yum_job| yum_job.visit(yum_job.addr, &yum_w);
    \\        for (yum_w.seen.keys(), yum_w.seen.values()) |yum_k, yum_f| yum_f(yum_k);
    \\    }
    \\    const Job = struct { addr: usize, visit: *const fn (usize, *Walk) void };
    \\    const Walk = struct {
    \\        seen: std.AutoArrayHashMapUnmanaged(usize, *const fn (usize) void) = .empty,
    \\        todo: std.ArrayList(Job) = .empty,
    \\    };
    \\    fn isClass(comptime T: type) bool {
    \\        return @typeInfo(T) == .@"struct" and @hasDecl(T, "yum_class");
    \\    }
    \\    fn isList(comptime T: type) bool {
    \\        return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
    \\    }
    \\    fn reach(comptime T: type, yum_v: *const T, yum_w: *Walk) void {
    \\        switch (@typeInfo(T)) {
    \\            .pointer => |yum_i| if (yum_i.size == .one and comptime isClass(yum_i.child)) {
    \\                const yum_got = yum_w.seen.getOrPut(yum_a, @intFromPtr(yum_v.*)) catch yum_oom();
    \\                if (yum_got.found_existing) return;
    \\                yum_got.value_ptr.* = release(yum_i.child);
    \\                yum_w.todo.append(yum_a, .{ .addr = @intFromPtr(yum_v.*), .visit = visit(yum_i.child) }) catch yum_oom();
    \\            },
    \\            .optional => |yum_i| if (yum_v.*) |*yum_x| reach(yum_i.child, yum_x, yum_w),
    \\            .@"struct" => |yum_i| if (comptime isList(T)) {
    \\                for (yum_v.items) |*yum_x| reach(@TypeOf(yum_x.*), yum_x, yum_w);
    \\            } else {
    \\                inline for (yum_i.field_names, yum_i.field_types) |yum_n, yum_t| reach(yum_t, &@field(yum_v.*, yum_n), yum_w);
    \\            },
    \\            .@"union" => |yum_i| if (yum_i.tag_type != null) switch (yum_v.*) {
    \\                inline else => |*yum_x| reach(@TypeOf(yum_x.*), yum_x, yum_w),
    \\            },
    \\            else => {},
    \\        }
    \\    }
    \\    fn visit(comptime T: type) *const fn (usize, *Walk) void {
    \\        return &struct {
    \\            fn f(yum_addr: usize, yum_w: *Walk) void {
    \\                const yum_p: *T = @ptrFromInt(yum_addr);
    \\                const yum_i = @typeInfo(T).@"struct";
    \\                inline for (yum_i.field_names, yum_i.field_types) |yum_n, yum_t| reach(yum_t, &@field(yum_p.*, yum_n), yum_w);
    \\            }
    \\        }.f;
    \\    }
    \\    fn release(comptime T: type) *const fn (usize) void {
    \\        return &struct {
    \\            fn f(yum_addr: usize) void {
    \\                const yum_p: *T = @ptrFromInt(yum_addr);
    \\                drop(T, yum_p);
    \\                yum_a.destroy(yum_p);
    \\            }
    \\        }.f;
    \\    }
    \\    /// The lists inside a value (lists are held by value; objects are not).
    \\    fn drop(comptime T: type, yum_v: *T) void {
    \\        switch (@typeInfo(T)) {
    \\            .optional => |yum_i| if (yum_v.*) |*yum_x| drop(yum_i.child, yum_x),
    \\            .@"struct" => |yum_i| if (comptime isList(T)) {
    \\                for (yum_v.items) |*yum_x| drop(@TypeOf(yum_x.*), yum_x);
    \\                yum_v.deinit(std.heap.page_allocator);
    \\            } else {
    \\                inline for (yum_i.field_names, yum_i.field_types) |yum_n, yum_t| drop(yum_t, &@field(yum_v.*, yum_n));
    \\            },
    \\            .@"union" => |yum_i| if (yum_i.tag_type != null) switch (yum_v.*) {
    \\                inline else => |*yum_x| drop(@TypeOf(yum_x.*), yum_x),
    \\            },
    \\            else => {},
    \\        }
    \\    }
    \\};
    \\
;

/// The compiler-owned `builtins` section: the helpers that `code` (the
/// The Zig behind the text builtins (SPEC.md 5.4f).
const str_helpers =
    \\const yum_str = struct {
    \\    const yum_a = std.heap.c_allocator;
    \\    fn yum_oom() noreturn {
    \\        @panic("out of memory");
    \\    }
    \\    pub fn concat(yum_x: []const u8, yum_y: []const u8) []const u8 {
    \\        return std.mem.concat(yum_a, u8, &.{ yum_x, yum_y }) catch yum_oom();
    \\    }
    \\    pub fn int(yum_x: anytype) []const u8 {
    \\        return std.fmt.allocPrint(yum_a, "{d}", .{yum_x}) catch yum_oom();
    \\    }
    \\    pub fn float(yum_x: f64) []const u8 {
    \\        return std.fmt.allocPrint(yum_a, "{d}", .{yum_x}) catch yum_oom();
    \\    }
    \\    pub fn contains(yum_s: []const u8, yum_part: []const u8) bool {
    \\        return std.mem.indexOf(u8, yum_s, yum_part) != null;
    \\    }
    \\    pub fn starts_with(yum_s: []const u8, yum_part: []const u8) bool {
    \\        return std.mem.startsWith(u8, yum_s, yum_part);
    \\    }
    \\    pub fn ends_with(yum_s: []const u8, yum_part: []const u8) bool {
    \\        return std.mem.endsWith(u8, yum_s, yum_part);
    \\    }
    \\    pub fn find(yum_s: []const u8, yum_part: []const u8) ?i64 {
    \\        return if (std.mem.indexOf(u8, yum_s, yum_part)) |yum_i| @intCast(yum_i) else null;
    \\    }
    \\    pub fn slice(yum_s: []const u8, yum_from: i64, yum_to: i64) []const u8 {
    \\        const yum_n: i64 = @intCast(yum_s.len);
    \\        const yum_lo: i64 = @max(0, @min(yum_from, yum_n));
    \\        const yum_hi: i64 = @max(yum_lo, @min(yum_to, yum_n));
    \\        return yum_s[@intCast(yum_lo)..@intCast(yum_hi)];
    \\    }
    \\    pub fn split(yum_s: []const u8, yum_sep: []const u8) std.ArrayList([]const u8) {
    \\        var yum_out: std.ArrayList([]const u8) = .empty;
    \\        if (yum_sep.len == 0) {
    \\            yum_out.append(yum_a, yum_s) catch yum_oom();
    \\            return yum_out;
    \\        }
    \\        var yum_it = std.mem.splitSequence(u8, yum_s, yum_sep);
    \\        while (yum_it.next()) |yum_p| yum_out.append(yum_a, yum_p) catch yum_oom();
    \\        return yum_out;
    \\    }
    \\    pub fn join(yum_parts: std.ArrayList([]const u8), yum_sep: []const u8) []const u8 {
    \\        return std.mem.join(yum_a, yum_sep, yum_parts.items) catch yum_oom();
    \\    }
    \\    pub fn trim(yum_s: []const u8) []const u8 {
    \\        return std.mem.trim(u8, yum_s, " \t\r\n");
    \\    }
    \\    pub fn upper(yum_s: []const u8) []const u8 {
    \\        const yum_o = yum_a.alloc(u8, yum_s.len) catch yum_oom();
    \\        for (yum_s, 0..) |yum_ch, yum_i| yum_o[yum_i] = std.ascii.toUpper(yum_ch);
    \\        return yum_o;
    \\    }
    \\    pub fn lower(yum_s: []const u8) []const u8 {
    \\        const yum_o = yum_a.alloc(u8, yum_s.len) catch yum_oom();
    \\        for (yum_s, 0..) |yum_ch, yum_i| yum_o[yum_i] = std.ascii.toLower(yum_ch);
    \\        return yum_o;
    \\    }
    \\    pub fn replace(yum_s: []const u8, yum_old: []const u8, yum_new: []const u8) []const u8 {
    \\        if (yum_old.len == 0) return yum_s;
    \\        return std.mem.replaceOwned(u8, yum_a, yum_s, yum_old, yum_new) catch yum_oom();
    \\    }
    \\    pub fn repeat(yum_s: []const u8, yum_n: i64) []const u8 {
    \\        if (yum_n <= 0 or yum_s.len == 0) return "";
    \\        const yum_count: usize = @intCast(yum_n);
    \\        const yum_o = yum_a.alloc(u8, yum_s.len * yum_count) catch yum_oom();
    \\        for (0..yum_count) |yum_i| @memcpy(yum_o[yum_i * yum_s.len ..][0..yum_s.len], yum_s);
    \\        return yum_o;
    \\    }
    \\    pub fn less(_: void, yum_x: []const u8, yum_y: []const u8) bool {
    \\        return std.mem.lessThan(u8, yum_x, yum_y);
    \\    }
    \\    pub fn index(comptime T: type, yum_items: []const T, yum_v: T) ?i64 {
    \\        for (yum_items, 0..) |yum_it, yum_i| {
    \\            if (if (T == []const u8) std.mem.eql(u8, yum_it, yum_v) else yum_it == yum_v) return @intCast(yum_i);
    \\        }
    \\        return null;
    \\    }
    \\    pub fn has(comptime T: type, yum_items: []const T, yum_v: T) bool {
    \\        return index(T, yum_items, yum_v) != null;
    \\    }
    \\    pub fn to_int(yum_s: []const u8) ?i64 {
    \\        if (std.mem.indexOfScalar(u8, yum_s, '_') != null) return null;
    \\        return std.fmt.parseInt(i64, yum_s, 10) catch null;
    \\    }
    \\    pub fn to_float(yum_s: []const u8) ?f64 {
    \\        if (yum_s.len == 0 or std.mem.indexOfScalar(u8, yum_s, '_') != null or std.ascii.isWhitespace(yum_s[0])) return null;
    \\        return std.fmt.parseFloat(f64, yum_s) catch null;
    \\    }
    \\};
    \\
;

/// compiled functions) calls as `yum_fs.NAME(`, or "" if it calls none.
pub fn builtinsSection(cfg: Config, code: []const u8) []const u8 {
    var body: u.Str = .empty;
    for (fs_helpers) |h| {
        if (std.mem.indexOf(u8, code, u.fmt("yum_fs.{s}(", .{h.name})) == null) continue;
        u.putf(&body, "\n{s}\n", .{h.code});
    }
    const helpers: []const u8 = u.fmt("{s}{s}{s}{s}", .{ if (std.mem.indexOf(u8, code, "yum_c.") != null) c_helpers else "", if (std.mem.indexOf(u8, code, "yum_str.") != null) str_helpers else "", if (std.mem.indexOf(u8, code, "yum_mem.") != null) mem_helpers else "", if (std.mem.indexOf(u8, code, "yum_math.") != null) math_helpers else "" });
    if (body.items.len == 0 and helpers.len == 0) return "";
    if (body.items.len == 0) return u.fmt("{s} yum:begin builtins\n{s} Compiled by yumc for the builtins and calls to and from C, not by the AI.\n{s}{s} yum:end builtins", .{ cfg.comment(), cfg.comment(), helpers, cfg.comment() });
    const cp = cfg.comment();
    return u.fmt(
        \\{s} yum:begin builtins
        \\{s} Compiled by yumc for the builtins, not by the AI.
        \\{s}const yum_fs = struct {{
        \\    const yum_gpa = std.heap.page_allocator;
        \\    var yum_threaded: ?std.Io.Threaded = null;
        \\    fn yum_io() std.Io {{
        \\        if (yum_threaded == null) {{
        \\            // the environment, so that a spawned `xdg-open` finds the desktop
        \\            const yum_env: std.process.Environ = if (@import("builtin").os.tag == .windows) .{{ .block = .global }} else .{{ .block = .{{ .slice = std.mem.span(std.c.environ) }} }};
        \\            yum_threaded = std.Io.Threaded.init(yum_gpa, .{{ .environ = yum_env }});
        \\        }}
        \\        return yum_threaded.?.io();
        \\    }}
        \\{s}}};
        \\{s} yum:end builtins
    , .{ cp, cp, helpers, body.items, cp });
}

/// The compiled constants, types and globals. With `keep`, only the types it
/// marks (same order as `file.types`): the AI prompt shows just the types in
/// reach of the holes it is asked to fill.
pub fn typesBody(file: ast.File, keep: ?[]const bool) []const u8 {
    var cx: Cx = .{ .file = file };
    var s: u.Str = .empty;
    for (file.consts) |k| u.putf(&s, "pub const {s}: {s} = {s};\n", .{ ident(k.name), zigType(k.ty), cx.exprAs(k.value, k.ty) });
    for (file.types, 0..) |td, ti| {
        if (td.kind == .@"opaque") {
            // `extern type Name`: a pointer (maybe NULL) to C's type of that name; others are defined by the AI in the prelude
            if (td.is_extern and (keep == null or keep.?[ti])) u.putf(&s, "pub const {s} = ?*c.{s};\n", .{ td.name, td.name });
            continue;
        }
        if (keep) |k| if (!k[ti]) continue;
        u.put(&s, "\n");
        switch (td.kind) {
            .@"opaque" => unreachable,
            .@"struct" => u.putf(&s, "pub const {s} = {s}struct {{\n", .{ td.name, if (lib_mode and ast.cStruct(file, td)) "extern " else "" }),
            .@"enum" => u.putf(&s, "pub const {s} = enum{s} {{\n", .{ td.name, if (lib_mode) "(c_int)" else "" }),
            .@"union" => u.putf(&s, "pub const {s} = union(enum) {{\n", .{td.name}),
            .class => u.putf(&s, "pub const {s} = struct {{\n    pub const yum_class = {{}};\n", .{td.name}),
        }
        for (td.fields) |f| {
            if (f.desc) |d| u.putf(&s, "    /// {s}\n", .{d});
            switch (td.kind) {
                .@"struct", .class => {
                    u.putf(&s, "    {s}: {s}", .{ ident(f.name), zigType(f.ty.?) });
                    if (f.default) |d| {
                        u.putf(&s, " = {s}", .{cx.exprAs(d, f.ty.?)});
                    } else if (isList(f.ty.?)) {
                        u.put(&s, " = .empty");
                    } else if (f.ty.?[0] == '?') u.put(&s, " = null");
                    u.put(&s, ",\n");
                },
                .@"enum" => u.putf(&s, "    {s},\n", .{ident(f.name)}),
                .@"union" => u.putf(&s, "    {s}: {s},\n", .{ ident(f.name), if (f.ty) |t| zigType(t) else "void" }),
                .@"opaque" => unreachable,
            }
        }
        u.put(&s, "};\n");
    }
    if (file.lets.len > 0) u.put(&s, "\n");
    for (file.lets) |l| {
        if (l.desc) |d| u.putf(&s, "/// {s}\n", .{d});
        const init = if (l.value) |v| cx.exprAs(v, l.ty) else zeroValue(file, l.ty, 0);
        u.putf(&s, "pub var {s}: {s} = {s};\n", .{ ident(l.name), zigType(l.ty), init });
    }
    return s.items;
}

/// The starting value of a global without `= value`.
fn zeroValue(file: ast.File, t: []const u8, depth: usize) []const u8 {
    if (isList(t)) return ".empty";
    if (t.len > 0 and t[0] == '?') return "null";
    if (ast.isInt(t) or u.eql(t, "float")) return "0";
    if (u.eql(t, "bool")) return "false";
    if (u.eql(t, "str")) return "\"\"";
    const td = ast.findType(file, t) orelse return "undefined";
    if (depth > 16) return "undefined";
    switch (td.kind) {
        .@"opaque" => return "undefined",
        .class => return "undefined",
        .@"enum" => return u.fmt("{s}.{s}", .{ td.name, ident(td.fields[0].name) }),
        .@"union" => {
            const f = td.fields[0];
            return u.fmt("{s}{{ .{s} = {s} }}", .{ td.name, ident(f.name), if (f.ty) |ft| zeroValue(file, ft, depth + 1) else "{}" });
        },
        .@"struct" => {
            var s: u.Str = .empty;
            u.putf(&s, "{s}{{", .{td.name});
            var any = false;
            for (td.fields) |f| {
                if (f.default != null or isList(f.ty.?) or f.ty.?[0] == '?') continue;
                u.putf(&s, "{s} .{s} = {s}", .{ if (any) "," else "", ident(f.name), zeroValue(file, f.ty.?, depth + 1) });
                any = true;
            }
            u.put(&s, if (any) " }" else "}");
            return s.items;
        },
    }
}

// ---- functions with holes --------------------------------------------------------

pub const HoleKind = enum { stmt, block, cond, law };

pub const Hole = struct {
    /// `fn.N`, numbered in source order; how the AI refers to it.
    id: []const u8,
    kind: HoleKind,
    /// Canonical prose (filler removed), for matching holes across builds.
    text: []const u8,
    line: u32,
    /// Compiled children of a block hole (may contain more hole placeholders).
    children: []const u8 = "",
    /// The code, once known.
    code: ?[]const u8 = null,
    /// What each `$name` in the text is in the compiled code, one line each
    /// (refs.describe), for the prompt.
    refs: []const []const u8 = &.{},

    /// Marker text after `yum:hole L<n> `; the identity of the hole.
    pub fn key(h: Hole) []const u8 {
        return switch (h.kind) {
            .stmt => h.text,
            .block => u.fmt("{s} {{", .{h.text}),
            .cond => u.fmt("if: {s}", .{h.text}),
            .law => u.fmt("law: {s}", .{h.text}),
        };
    }
};

/// What each `$name` in a hole's text is at that point of the function, as
/// lines for the AI. A name given twice is described once.
pub fn holeRefs(cx: *Cx, text: []const u8, lang: refs.Lang) []const []const u8 {
    if (!refs.has(text)) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    for (refs.scan(text)) |r| {
        const written = r.written(text);
        var dup = false;
        for (seen.items) |s| dup = dup or u.eql(s, written);
        if (dup) continue;
        u.append([]const u8, &seen, written);
        const t: refs.Target = if (cx.lookup(r.root)) |v|
            .{ .kind = if (cx.isParam(r.root) != null) .param else .local, .name = r.root, .ty = v.ty }
        else
            refs.global(cx.file, r.root) orelse continue;
        if (refs.describe(cx.file, lang, t, r.path)) |line| u.append([]const u8, &out, line);
    }
    // `$( code )`: Yum code to run there as written, and the names it uses
    for (refs.scanCode(text)) |c| {
        const code = c.code(text);
        u.append([]const u8, &out, u.fmt("`{s}` is Yum code that must run right here, exactly as written: translate it as it is, and don't drop or change it (`&x` is a pointer to `x`, `*p` is what the pointer `p` points at; a name that isn't declared is one the hole's text brings in)", .{code}));
        var i: usize = 0;
        while (i < code.len) {
            if (code[i] == '"') {
                i += 1;
                while (i < code.len and code[i] != '"') : (i += 1) if (code[i] == '\\') {
                    i += 1;
                };
                i += 1;
                continue;
            }
            if (!u.isIdentStart(code[i]) or (i > 0 and (u.isIdentChar(code[i - 1]) or code[i - 1] == '.'))) {
                i += 1;
                continue;
            }
            var end = i;
            while (end < code.len and u.isIdentChar(code[end])) end += 1;
            const name = code[i..end];
            i = end;
            var dup = false;
            for (seen.items) |s| dup = dup or u.eql(s, name);
            if (dup) continue;
            u.append([]const u8, &seen, name);
            const t: refs.Target = if (cx.lookup(name)) |v|
                .{ .kind = if (cx.isParam(name) != null) .param else .local, .name = name, .ty = v.ty }
            else
                refs.global(cx.file, name) orelse continue;
            if (t.kind == .function or t.kind == .type) continue;
            if (refs.describe(cx.file, lang, t, &.{})) |line| u.append([]const u8, &out, line);
        }
    }
    return out.items;
}

pub const Compiled = struct {
    /// Function (and prose-law tests) with `// yum:fill <id>` placeholder lines.
    skeleton: []const u8,
    holes: []Hole,
    /// Prose lines and conditions that yumc compiled itself (lower.zig).
    lowered: usize = 0,
};

const Emitter = struct {
    cx: Cx,
    filler: []const []const u8,
    /// Prose that needed no hole (lower.zig).
    lowered: usize = 0,
    out: u.Str = .empty,
    holes: std.ArrayList(Hole) = .empty,
    laws_out: u.Str = .empty,
    /// Yum line of the statement being compiled; its first line of code gets
    /// a `// L<n>` tag, which `yumc run` uses to say where a crash happened.
    mark: u32 = 0,

    fn line(em: *Emitter, depth: usize, text: []const u8) void {
        for (0..depth) |_| u.put(&em.out, "    ");
        u.put(&em.out, text);
        if (em.mark != 0 and text.len > 0 and !u.startsWith(text, "//")) {
            u.putf(&em.out, " // L{d}", .{em.mark});
            em.mark = 0;
        }
        u.put(&em.out, "\n");
    }

    fn newHole(em: *Emitter, kind: HoleKind, text: []const u8, src_line: u32) *Hole {
        const id = u.fmt("{s}.{d}", .{ em.cx.f.?.name, em.holes.items.len + 1 });
        u.append(Hole, &em.holes, .{ .id = id, .kind = kind, .text = canon.stripFiller(text, em.filler), .line = src_line, .refs = holeRefs(&em.cx, text, .zig) });
        return &em.holes.items[em.holes.items.len - 1];
    }

    fn block(em: *Emitter, stmts: []const ast.Stmt, depth: usize) void {
        const mark = em.cx.scope.items.len;
        defer em.cx.scope.shrinkRetainingCapacity(mark);
        for (stmts, 0..) |s, i| {
            if (s == .bind) em.bind(s.bind, stmts[i + 1 ..], depth) else em.stmt(s, depth);
            if (s == .ret or s == .@"break" or s == .@"continue") break; // the rest can never run (W105)
        }
    }

    fn returnValue(em: *Emitter, v: ast.Expr, depth: usize) void {
        const rt = em.cx.f.?.ret_type orelse "void";
        em.line(depth, u.fmt("return {s};", .{em.cx.returned(v, rt)}));
    }

    /// `cond`, or a hole for a prose condition, between `open` and `close`.
    fn condLines(em: *Emitter, cond: ast.Cond, src_line: u32, depth: usize, open: []const u8, close: []const u8) void {
        switch (cond) {
            .expr => |e| em.line(depth, u.fmt("{s}{s}{s}", .{ open, em.cx.expr(e), close })),
            .prose => |text| {
                if (lower.cond(&em.cx, text, em.filler)) |e| {
                    em.lowered += 1;
                    em.line(depth, u.fmt("{s}{s}{s}", .{ open, em.cx.expr(e), close }));
                    return;
                }
                const h = em.newHole(.cond, text, src_line);
                em.line(depth, open);
                em.line(depth + 1, u.fmt("// yum:fill {s}", .{h.id}));
                em.line(depth, close);
            },
        }
    }

    fn stmt(em: *Emitter, s: ast.Stmt, depth: usize) void {
        em.mark = switch (s) {
            .bind => |b| b.line,
            .assign => |a| a.line,
            .call => |c| c.line,
            .ret => |r| r.line,
            .@"if" => |f| f.line,
            .@"while" => |w| w.line,
            .@"for" => |f| f.line,
            .match => |m| m.line,
            .@"defer" => |d| d.line,
            else => 0,
        };
        switch (s) {
            .intent => |it| {
                if (it.has_block) {
                    // compile the children separately; they go where the AI puts `// yum:children`
                    const saved = em.out;
                    em.out = .empty;
                    em.block(it.children, depth + 1);
                    const children = em.out.items;
                    em.out = saved;
                    const h = em.newHole(.block, it.text, it.line);
                    h.children = children;
                    em.line(depth, u.fmt("// yum:fill {s}", .{h.id}));
                } else if (lower.stmt(&em.cx, it.text, em.filler, it.line)) |code| {
                    // a sentence yumc can compile itself: no hole, no AI
                    em.lowered += 1;
                    em.line(depth, u.fmt("// | {s}", .{refs.plain(it.text)}));
                    em.stmt(code, depth);
                } else {
                    const h = em.newHole(.stmt, it.text, it.line);
                    em.line(depth, u.fmt("// yum:fill {s}", .{h.id}));
                }
            },
            .hint => |h| em.line(depth, u.fmt("// § {s}", .{refs.plain(h.text)})),
            .explicit => |e| {
                em.line(depth, u.fmt("// yum:L{d} explicit", .{e.line}));
                for (dedent(e.raw)) |l| em.line(if (l.len > 0) depth else 0, l);
            },
            .ret => |r| {
                if (r.value) |v| em.returnValue(v, depth) else em.line(depth, "return;");
            },
            .call => |c| em.line(depth, u.fmt("{s};", .{em.cx.call(c)})),
            .attr => |a| em.line(depth, u.fmt("// ~ {s}: {s}", .{ a.key, a.value })),
            .law => |l| if (l.expr == null) {
                const h = em.newHole(.law, u.trim(l.text[1..]), l.line);
                u.putf(&em.laws_out, "\ntest \"law {s}:{d} ({s}): {s}\" {{\n    // yum:fill {s}\n}}\n", .{ em.cx.file.path, l.line, em.cx.f.?.name, escape(h.text), h.id });
            } else {
                // a checked property of this function; yumc tests it (laws.zig)
                em.line(depth, u.fmt("// law: {s}", .{l.text}));
            },
            .bind => |b| em.bind(b, &.{}, depth),
            .assign => |a| {
                const tt = baseType(em.cx.typeOf(a.target));
                const t = em.cx.expr(a.target);
                const v = em.cx.stored(a.value, tt);
                if (u.eql(a.op, "/=") and ast.isInt(tt)) {
                    em.line(depth, u.fmt("{s} = @divTrunc({s}, {s});", .{ t, t, v }));
                } else if (u.eql(a.op, "%=")) {
                    em.line(depth, u.fmt("{s} = @rem({s}, {s});", .{ t, t, v }));
                } else em.line(depth, u.fmt("{s} {s} {s};", .{ t, a.op, v }));
            },
            .@"if" => |f| {
                if (f.unless) |un| {
                    // `} unless cond`: the whole `if` is skipped when it holds
                    em.condLines(un, f.line, depth, "if (!(", ")) {");
                    em.ifStmt(f, depth + 1, false);
                    em.line(depth, "}");
                } else em.ifStmt(f, depth, false);
            },
            .@"while" => |w| {
                const scope_mark = em.cx.scope.items.len;
                defer em.cx.scope.shrinkRetainingCapacity(scope_mark);
                if (w.bind) |name| {
                    const cap = u.fmt("yum_some{d}", .{w.line});
                    em.condLines(w.cond, w.line, depth, "while (", u.fmt(") |{s}| {{", .{cap}));
                    em.line(depth + 1, u.fmt("const {s} = {s};", .{ ident(name), cap }));
                    em.line(depth + 1, u.fmt("_ = &{s};", .{ident(name)}));
                    const ct = em.cx.typeOf(w.cond.expr);
                    u.append(Var, &em.cx.scope, .{ .name = name, .ty = payloadOf(if (ct.len > 0 and ct[0] == '!') ct[1..] else ct), .mutable = false });
                } else em.condLines(w.cond, w.line, depth, "while (", ") {");
                em.block(w.body, depth + 1);
                em.line(depth, "}");
            },
            .@"for" => |f| em.forStmt(f, depth),
            .@"defer" => |d| {
                em.line(depth, "defer {");
                em.block(d.body, depth + 1);
                em.line(depth, "}");
            },
            .@"break" => em.line(depth, "break;"),
            .@"continue" => em.line(depth, "continue;"),
            .match => |m| {
                em.line(depth, u.fmt("switch ({s}) {{", .{em.cx.expr(m.value)}));
                const td = ast.findType(em.cx.file, baseType(em.cx.typeOf(m.value)));
                for (m.cases) |cs| {
                    const mark = em.cx.scope.items.len;
                    if (u.eql(cs.name, "else")) {
                        em.line(depth + 1, "else => {");
                    } else if (cs.bind) |b| {
                        const payload = if (td) |t| (if (t.field(cs.name)) |v| v.ty else null) else null;
                        u.append(Var, &em.cx.scope, .{ .name = b, .ty = payload, .mutable = false });
                        em.line(depth + 1, u.fmt(".{s} => |{s}| {{", .{ ident(cs.name), ident(b) }));
                        if (!ast.usesName(cs.body, b)) em.line(depth + 2, u.fmt("_ = &{s};", .{ident(b)}));
                    } else {
                        em.line(depth + 1, u.fmt(".{s} => {{", .{ident(cs.name)}));
                    }
                    em.block(cs.body, depth + 2);
                    em.cx.scope.shrinkRetainingCapacity(mark);
                    em.line(depth + 1, "},");
                }
                em.line(depth, "}");
            },
        }
    }

    /// A declaration. `rest` is the code that can see the new name: whether it
    /// changes there decides between `const` and `var`.
    fn bind(em: *Emitter, b: ast.Bind, rest: []const ast.Stmt, depth: usize) void {
        if (b.isDiscard()) {
            em.line(depth, u.fmt("_ = {s};", .{em.cx.expr(b.value)}));
            return;
        }
        const ty = baseType(b.ty orelse em.cx.typeOf(b.value));
        const v = if (b.zero) zeroValue(em.cx.file, ty, 0) else em.cx.stored(b.value, ty);
        const mut: ast.Mut = if (b.is_const) .never else ast.mutabilityOf(em.cx.file, rest, b.name, ty);
        u.append(Var, &em.cx.scope, .{ .name = b.name, .ty = ty, .mutable = mut != .never });
        em.line(depth, u.fmt("{s} {s}: {s} = {s};", .{ if (mut == .never) "const" else "var", ident(b.name), zigType(ty), v }));
        // only prose mentions it: it may or may not change it; or no code uses it, which Zig refuses
        if (mut == .prose or !ast.usesName(rest, b.name)) em.line(depth, u.fmt("_ = &{s};", .{ident(b.name)}));
    }

    fn forStmt(em: *Emitter, f: ast.For, depth: usize) void {
        const mark = em.cx.scope.items.len;
        defer em.cx.scope.shrinkRetainingCapacity(mark);
        const iter_type = baseType(em.cx.typeOf(f.iter));
        if (f.range_end != null or ast.isInt(iter_type)) {
            // lo..hi (or 0..n), the end excluded and computed once
            const zero: ast.Expr = .{ .kind = .int, .text = "0" };
            const lo = if (f.range_end != null) f.iter else zero;
            const hi = f.range_end orelse f.iter;
            const t = ast.unify(baseType(em.cx.typeOf(lo)), baseType(em.cx.typeOf(hi))) orelse "int";
            const v = if (u.eql(f.name, "_")) u.fmt("yum_i{d}", .{f.line}) else ident(f.name);
            em.line(depth, "{");
            em.line(depth + 1, u.fmt("const yum_end{d}: {s} = {s};", .{ f.line, zigType(t), em.cx.exprAs(hi, t) }));
            em.line(depth + 1, u.fmt("var {s}: {s} = {s};", .{ v, zigType(t), em.cx.exprAs(lo, t) }));
            em.line(depth + 1, u.fmt("while ({s} < yum_end{d}) : ({s} += 1) {{", .{ v, f.line, v }));
            if (!u.eql(f.name, "_")) u.append(Var, &em.cx.scope, .{ .name = f.name, .ty = t, .mutable = false });
            if (!u.eql(f.name, "_") and !ast.usesName(f.body, f.name)) em.line(depth + 2, u.fmt("_ = &{s};", .{ident(f.name)}));
            em.block(f.body, depth + 2);
            em.line(depth + 1, "}");
            em.line(depth, "}");
            return;
        }
        const elem = elemOf(iter_type) orelse "int";
        if (!u.eql(f.name, "_")) u.append(Var, &em.cx.scope, .{ .name = f.name, .ty = elem, .mutable = false });
        if (f.index) |ix| {
            // `for i, item in list`: Zig counts in usize, Yum's index is an int
            u.append(Var, &em.cx.scope, .{ .name = ix, .ty = "int", .mutable = false });
            em.line(depth, u.fmt("for ({s}.items, 0..) |{s}, yum_ix{d}| {{", .{ em.cx.expr(f.iter), if (u.eql(f.name, "_")) "_" else ident(f.name), f.line }));
            em.line(depth + 1, u.fmt("const {s}: i64 = @intCast(yum_ix{d});", .{ ident(ix), f.line }));
            if (!ast.usesName(f.body, ix)) em.line(depth + 1, u.fmt("_ = &{s};", .{ident(ix)}));
        } else em.line(depth, u.fmt("for ({s}.items) |{s}| {{", .{ em.cx.expr(f.iter), if (u.eql(f.name, "_")) "_" else ident(f.name) }));
        // a loop variable no code uses (Zig refuses an unused capture)
        if (!u.eql(f.name, "_") and !ast.usesName(f.body, f.name)) em.line(depth + 1, u.fmt("_ = &{s};", .{ident(f.name)}));
        em.block(f.body, depth + 1);
        em.line(depth, "}");
    }

    fn ifStmt(em: *Emitter, f: ast.If, depth: usize, chained: bool) void {
        const scope_mark = em.cx.scope.items.len;
        if (f.bind) |name| {
            // `if name := maybe {`: Zig's own capture, under a name that is always used
            const cap = u.fmt("yum_some{d}", .{f.line});
            em.condLines(f.cond, f.line, depth, if (chained) "} else if (" else "if (", u.fmt(") |{s}| {{", .{cap}));
            em.line(depth + 1, u.fmt("const {s} = {s};", .{ ident(name), cap }));
            em.line(depth + 1, u.fmt("_ = &{s};", .{ident(name)}));
            const ct = em.cx.typeOf(f.cond.expr);
            u.append(Var, &em.cx.scope, .{ .name = name, .ty = payloadOf(if (ct.len > 0 and ct[0] == '!') ct[1..] else ct), .mutable = false });
        } else em.condLines(f.cond, f.line, depth, if (chained) "} else if (" else "if (", ") {");
        em.block(f.then, depth + 1);
        em.cx.scope.shrinkRetainingCapacity(scope_mark);
        if (f.else_body) |eb| {
            if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) {
                em.ifStmt(eb[0].@"if", depth, true);
                return;
            }
            em.line(depth, "} else {");
            em.block(eb, depth + 1);
        }
        em.line(depth, "}");
    }
};

pub fn escape(s: []const u8) []const u8 {
    var out: u.Str = .empty;
    for (s) |ch| switch (ch) {
        '"' => u.put(&out, "\\\""),
        '\\' => u.put(&out, "\\\\"),
        else => out.append(u.gpa, ch) catch u.oom(),
    };
    return out.items;
}

/// Lines of an explicit block with their common indentation removed.
pub fn dedent(raw: []const u8) []const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    for (u.splitLines(raw)) |l| u.append([]const u8, &lines, u.trimRight(l));
    while (lines.items.len > 0 and lines.items[0].len == 0) _ = lines.orderedRemove(0);
    while (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    var min: usize = std.math.maxInt(usize);
    for (lines.items) |l| {
        if (l.len == 0) continue;
        var n: usize = 0;
        while (n < l.len and l[n] == ' ') n += 1;
        min = @min(min, n);
    }
    if (min == std.math.maxInt(usize)) min = 0;
    for (lines.items) |*l| {
        if (l.len >= min) l.* = l.*[min..];
    }
    return lines.items;
}

/// Does `f` read the command line? (`main(args)`)
pub fn takesArgs(f: ast.Fn) bool {
    return u.eql(f.name, "main") and f.params.len == 1;
}

/// Does the function change this parameter (`int x` without `::`)? A Zig
/// parameter is a constant, so such a one arrives as `yum_p_x` and the
/// function starts with `var x = yum_p_x;`.
fn changedParam(file: ast.File, f: ast.Fn, p: ast.Param) ast.Mut {
    if (p.is_const or f.is_extern or takesArgs(f)) return .never;
    return ast.mutabilityOf(file, f.body, p.name, p.ty);
}

pub fn signature(file: ast.File, f: ast.Fn) []const u8 {
    // the system calls main: it gets the process, and yumc makes `args` from that
    if (takesArgs(f)) return u.fmt("pub fn main(yum_init: std.process.Init) {s}", .{zigType(f.ret_type orelse "void")});
    var s: u.Str = .empty;
    u.putf(&s, "pub fn {s}(", .{ident(f.name)});
    for (f.params, 0..) |p, i| {
        const name = if (changedParam(file, f, p) != .never) u.fmt("yum_p_{s}", .{p.name}) else ident(p.name);
        u.putf(&s, "{s}{s}: {s}", .{ if (i > 0) ", " else "", name, zigType(p.ty) });
    }
    u.putf(&s, ") {s}", .{zigType(f.ret_type orelse "void")});
    return s.items;
}

/// Compile one function. Its holes are numbered `NAME.1`, `NAME.2`, ...
pub fn compileFn(file: ast.File, f: ast.Fn, filler: []const []const u8) Compiled {
    var em: Emitter = .{ .cx = .{ .file = file, .f = f }, .filler = filler };
    for (f.params) |p| u.append(Var, &em.cx.scope, .{ .name = p.name, .ty = p.ty, .mutable = changedParam(file, f, p) != .never });
    em.line(0, u.fmt("// yum:L{d}", .{f.line}));
    em.line(0, u.fmt("{s} {{", .{signature(file, f)}));
    if (f.is_extern) {
        externBody(&em, file, f);
        em.line(0, "}");
        return .{ .skeleton = em.out.items, .holes = &.{} };
    }
    // a parameter no code uses (Zig refuses an unused parameter)
    if (!takesArgs(f)) for (f.params) |p| {
        if (changedParam(file, f, p) == .never and !ast.usesName(f.body, p.name)) em.line(1, u.fmt("_ = &{s};", .{ident(p.name)}));
    };
    // the parameters the function changes are its own copies
    for (f.params) |p| {
        const mut = changedParam(file, f, p);
        if (mut == .never) continue;
        // a list is a value: the function changes its own copy, not the caller's
        const from = if (isList(p.ty)) u.fmt("yum_p_{s}.clone(std.heap.page_allocator) catch @panic(\"out of memory\")", .{p.name}) else u.fmt("yum_p_{s}", .{p.name});
        em.line(1, u.fmt("var {s}: {s} = {s};", .{ ident(p.name), zigType(p.ty), from }));
        // only prose mentions it: it may or may not change it
        if (mut == .prose) em.line(1, u.fmt("_ = &{s};", .{ident(p.name)}));
    }
    if (takesArgs(f)) {
        // the arguments after the program's own name, as a Yum list of strings (one line:
        // the prompt shows it as `const args: ... = …;`)
        em.line(1, u.fmt("const {s}: std.ArrayList([]const u8) = yum_args: {{ var yum_a: std.ArrayList([]const u8) = .empty; " ++
            "const yum_raw = yum_init.minimal.args.toSlice(std.heap.page_allocator) catch @panic(\"out of memory\"); " ++
            "for (yum_raw[@min(1, yum_raw.len)..]) |yum_arg| yum_a.append(std.heap.page_allocator, yum_arg) catch @panic(\"out of memory\"); " ++
            "break :yum_args yum_a; }};", .{ident(f.params[0].name)}));
    }
    em.block(f.body, 1);
    em.line(0, "}");
    u.put(&em.out, em.laws_out.items);
    return .{ .skeleton = em.out.items, .holes = em.holes.items, .lowered = em.lowered };
}

// ---- C: `extern` functions, and the exports and header of a library -----------------

/// `kind = lib`: structs and enums that can cross to C get C's layout.
pub var lib_mode: bool = false;

/// The body of an `extern` function: a call of the C function (module `c`,
/// translated from the headers in .yumconfig) with each value converted to
/// whatever type the header really uses. Zig works those types out, so
/// `extern int f(int n)` fits a C `int`, `long` or `size_t` alike.
fn externBody(em: *Emitter, file: ast.File, f: ast.Fn) void {
    var call: u.Str = .empty;
    u.putf(&call, "c.{s}(", .{f.name});
    for (f.params, 0..) |p, i| {
        const name = ident(p.name);
        const arg = switch (ast.cKind(file, p.ty) orelse .handle) {
            .int => u.fmt("@intCast({s})", .{name}),
            .float => u.fmt("@floatCast({s})", .{name}),
            .str => u.fmt("yum_c.str({s})", .{name}),
            .@"enum" => u.fmt("@intCast(@intFromEnum({s}))", .{name}),
            .bool, .handle, .@"struct", .void => name,
        };
        u.putf(&call, "{s}{s}", .{ if (i > 0) ", " else "", arg });
    }
    u.put(&call, ")");
    const rt = f.ret_type orelse "void";
    const k = ast.cKind(file, rt) orelse .void;
    em.line(1, switch (k) {
        .void => u.fmt("{s};", .{call.items}),
        .int => u.fmt("return @intCast({s});", .{call.items}),
        .float => u.fmt("return @floatCast({s});", .{call.items}),
        .bool => u.fmt("return yum_c.truth({s});", .{call.items}),
        .str => u.fmt("return yum_c.text({s});", .{call.items}),
        .@"enum" => u.fmt("return @enumFromInt({s});", .{call.items}),
        .handle, .@"struct" => u.fmt("return {s};", .{call.items}),
    });
}

/// Helpers behind `extern` functions and exports.
const c_helpers =
    \\const yum_c = struct {
    \\    /// A Yum str as a C string (a copy that ends in 0).
    \\    fn str(yum_s: []const u8) [*:0]const u8 {
    \\        const yum_z = std.heap.page_allocator.allocSentinel(u8, yum_s.len, 0) catch @panic("out of memory");
    \\        @memcpy(yum_z, yum_s);
    \\        return yum_z.ptr;
    \\    }
    \\    /// A C string as a Yum str ("" for NULL).
    \\    fn text(yum_p: anytype) []const u8 {
    \\        const yum_q: ?[*:0]const u8 = @ptrCast(yum_p);
    \\        return if (yum_q) |yum_z| std.mem.span(yum_z) else "";
    \\    }
    \\    /// C's idea of true: a bool, or a number that isn't 0.
    \\    fn truth(yum_v: anytype) bool {
    \\        return if (@TypeOf(yum_v) == bool) yum_v else yum_v != 0;
    \\    }
    \\};
    \\
;

/// Why `f` is not part of a library's C interface, or null if it is.
pub fn notExported(file: ast.File, f: ast.Fn) ?[]const u8 {
    if (f.is_extern) return "";
    if (u.eql(f.name, "main")) return "";
    for (f.params) |p| {
        const k = ast.cKind(file, p.ty);
        if (k == null or k.? == .void) return u.fmt("`{s} {s}` has no C form", .{ p.ty, p.name });
    }
    const rt = f.ret_type orelse return null;
    if (u.eql(rt, "!void") or u.eql(rt, "never")) return null;
    if (ast.cKind(file, rt) == null) return u.fmt("returns `{s}`, which has no C form", .{rt});
    return null;
}

/// The Zig type a value has in an exported function's signature.
fn exportType(file: ast.File, t: []const u8) []const u8 {
    return switch (ast.cKind(file, t) orelse .void) {
        .str => "[*:0]const u8",
        else => zigType(t),
    };
}

/// The compiler-owned `exports` section of a library: one C-callable wrapper
/// per function that can cross, exported under its name (after `prefix`).
pub fn exportsSection(cfg: Config, file: ast.File) []const u8 {
    if (cfg.kind != .lib) return "";
    var s: u.Str = .empty;
    var names: u.Str = .empty;
    for (file.fns) |f| {
        if (notExported(file, f) != null) continue;
        const rt = f.ret_type orelse "void";
        const fails = u.eql(rt, "!void");
        u.putf(&s, "fn yum_export_{s}(", .{f.name});
        var args: u.Str = .empty;
        for (f.params, 0..) |p, i| {
            const sep = if (i > 0) ", " else "";
            u.putf(&s, "{s}{s}: {s}", .{ sep, ident(p.name), exportType(file, p.ty) });
            u.putf(&args, "{s}{s}", .{ sep, if (ast.cKind(file, p.ty).? == .str) u.fmt("std.mem.span({s})", .{ident(p.name)}) else ident(p.name) });
        }
        u.putf(&s, ") callconv(.c) {s} {{\n", .{if (fails) "bool" else if (u.eql(rt, "never")) "noreturn" else exportType(file, rt)});
        const call = u.fmt("{s}({s})", .{ ident(f.name), args.items });
        if (fails) {
            // a function that can fail tells C whether it worked
            u.putf(&s, "    {s} catch return false;\n    return true;\n", .{call});
        } else if (u.eql(rt, "void") or u.eql(rt, "never")) {
            u.putf(&s, "    {s};\n", .{call});
        } else if (ast.cKind(file, rt).? == .str) {
            u.putf(&s, "    return yum_c.str({s});\n", .{call});
        } else u.putf(&s, "    return {s};\n", .{call});
        u.put(&s, "}\n");
        u.putf(&names, "    @export(&yum_export_{s}, .{{ .name = \"{s}{s}\" }});\n", .{ f.name, cfg.prefix, f.name });
    }
    if (names.items.len == 0) return "";
    const cp = cfg.comment();
    return u.fmt("{s} yum:begin exports\n{s} Compiled by yumc: what C calls (see the generated .h), not by the AI.\n{s}comptime {{\n{s}}}\n{s} yum:end exports", .{ cp, cp, s.items, names.items, cp });
}

fn cTypeName(cfg: Config, file: ast.File, t: []const u8) []const u8 {
    const k = ast.cKind(file, t) orelse return "void";
    return switch (k) {
        .void => "void",
        .float => "double",
        .bool => "bool",
        .str => "const char *",
        .int => if (u.eql(t, "int")) "int64_t" else u.fmt("{s}int{s}_t", .{ if (t[0] == 'u') "u" else "", t[1..] }),
        // a handle is the C type of that name, from your own header
        .handle => u.fmt("{s} *", .{t}),
        .@"enum", .@"struct" => u.fmt("{s}{s}", .{ cfg.prefix, t }),
    };
}

fn cDecl(ty: []const u8, name: []const u8) []const u8 {
    return if (u.endsWith(ty, "*")) u.fmt("{s}{s}", .{ ty, name }) else u.fmt("{s} {s}", .{ ty, name });
}

/// The C header of a library: its enums, the structs that cross, and a
/// prototype for every exported function.
pub fn cHeader(cfg: Config, file: ast.File, lib_name: []const u8) []const u8 {
    var guard: u.Str = .empty;
    for (lib_name) |ch| guard.append(u.gpa, if (std.ascii.isAlphanumeric(ch)) std.ascii.toUpper(ch) else '_') catch u.oom();
    var s: u.Str = .empty;
    u.putf(&s,
        \\/* Generated by yumc from {s} (kind = lib). Do not edit: change the Yum source. */
        \\#ifndef YUM_{s}_H
        \\#define YUM_{s}_H
        \\
        \\#include <stdbool.h>
        \\#include <stdint.h>
        \\
    , .{ file.path, guard.items, guard.items });
    for (cfg.c_headers) |h| u.putf(&s, "#include \"{s}\"\n", .{h});
    u.put(&s, "\n#ifdef __cplusplus\nextern \"C\" {\n#endif\n");

    for (file.types) |td| {
        if (td.kind != .@"enum") continue;
        u.putf(&s, "\ntypedef enum {{\n", .{});
        for (td.fields) |f| u.putf(&s, "    {s}{s}_{s},\n", .{ cfg.prefix, td.name, f.name });
        u.putf(&s, "}} {s}{s};\n", .{ cfg.prefix, td.name });
    }
    // a struct after the structs it holds
    const done = u.gpa.alloc(bool, file.types.len) catch u.oom();
    @memset(done, false);
    var progress = true;
    while (progress) {
        progress = false;
        for (file.types, 0..) |td, i| {
            if (done[i] or td.kind != .@"struct" or !ast.cStruct(file, td)) continue;
            var ready = true;
            for (td.fields) |f| for (file.types, 0..) |o, j| {
                if (o.kind == .@"struct" and u.eql(o.name, f.ty.?) and !done[j]) ready = false;
            };
            if (!ready) continue;
            done[i] = true;
            progress = true;
            u.put(&s, "\ntypedef struct {\n");
            for (td.fields) |f| {
                u.putf(&s, "    {s};", .{cDecl(cTypeName(cfg, file, f.ty.?), f.name)});
                if (f.desc) |d| u.putf(&s, " /* {s} */", .{d});
                u.put(&s, "\n");
            }
            u.putf(&s, "}} {s}{s};\n", .{ cfg.prefix, td.name });
        }
    }

    u.put(&s, "\n");
    var skipped: u.Str = .empty;
    for (file.fns) |f| {
        if (notExported(file, f)) |why| {
            if (why.len > 0) u.putf(&skipped, " * {s}: {s}\n", .{ f.name, why });
            continue;
        }
        const rt = f.ret_type orelse "void";
        const ret = if (u.eql(rt, "!void")) "bool" else if (u.eql(rt, "never")) "void" else cTypeName(cfg, file, rt);
        var params: u.Str = .empty;
        for (f.params, 0..) |p, i| u.putf(&params, "{s}{s}", .{ if (i > 0) ", " else "", cDecl(cTypeName(cfg, file, p.ty), p.name) });
        if (u.eql(rt, "!void")) u.put(&s, "/* false if it failed */\n");
        u.putf(&s, "{s}({s});\n", .{ cDecl(ret, u.fmt("{s}{s}", .{ cfg.prefix, f.name })), if (f.params.len == 0) "void" else params.items });
    }
    if (skipped.items.len > 0) u.putf(&s, "\n/* Not callable from C (only from Yum):\n{s} */\n", .{skipped.items});
    u.putf(&s, "\n#ifdef __cplusplus\n}}\n#endif\n\n#endif /* YUM_{s}_H */\n", .{guard.items});
    return s.items;
}

// ---- filling holes ------------------------------------------------------------------

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

fn findHole(holes: []const Hole, id: []const u8) ?Hole {
    for (holes) |h| if (u.eql(h.id, id)) return h;
    return null;
}

/// Replace every `// yum:fill ID` line with the hole's code, wrapped in
/// markers so the next build can find and reuse it. Fails on a missing hole.
pub fn fill(text: []const u8, holes: []const Hole) error{MissingHole}![]const u8 {
    var out: u.Str = .empty;
    for (u.splitLines(text)) |line| {
        const t = u.trim(line);
        if (!u.startsWith(t, "// yum:fill ")) {
            u.put(&out, line);
            u.put(&out, "\n");
            continue;
        }
        const id = u.trim(t["// yum:fill ".len..]);
        const h = findHole(holes, id) orelse return error.MissingHole;
        const code = h.code orelse return error.MissingHole;
        const pad = line[0..indentOf(line)];
        u.putf(&out, "{s}// yum:hole L{d} {s}\n", .{ pad, h.line, h.key() });
        for (dedent(code)) |cl| {
            if (h.kind == .block and u.eql(u.trim(cl), "// yum:children")) {
                const cpad = u.fmt("{s}{s}", .{ pad, cl[0..indentOf(cl)] });
                u.putf(&out, "{s}// yum:children\n", .{cpad});
                // children were compiled one level deeper than the hole; re-indent
                const filled = try fill(h.children, holes);
                const shift = (h.children.len > 0 and true);
                _ = shift;
                for (u.splitLines(u.trimRight(filled))) |chl| {
                    const own = indentOf(chl);
                    const base = indentOf(line) + 4;
                    const rel = if (own >= base) chl[base..] else u.trim(chl);
                    if (rel.len == 0) {
                        u.put(&out, "\n");
                    } else u.putf(&out, "{s}{s}\n", .{ cpad, rel });
                }
                u.putf(&out, "{s}// yum:end children\n", .{cpad});
                continue;
            }
            if (cl.len == 0) u.put(&out, "\n") else u.putf(&out, "{s}{s}\n", .{ pad, cl });
        }
        u.putf(&out, "{s}// yum:end hole\n", .{pad});
    }
    return u.trimRight(out.items);
}

/// Hole code found in an earlier compiled section: marker key -> code (with
/// children regions collapsed back to a `// yum:children` line).
pub const OldHole = struct { key: []const u8, code: []const u8, used: bool = false };

pub fn extractHoles(sec: []const u8) []OldHole {
    var out: std.ArrayList(OldHole) = .empty;
    const Frame = struct { key: []const u8, pad: usize, body: u.Str, child_depth: usize };
    var stack: std.ArrayList(Frame) = .empty;
    for (u.splitLines(sec)) |line| {
        const t = u.trim(line);
        if (u.startsWith(t, "// yum:hole L")) {
            const rest = t["// yum:hole L".len..];
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
            // inside a parent's children region the parent doesn't see this text
            u.append(Frame, &stack, .{ .key = u.trim(rest[sp + 1 ..]), .pad = indentOf(line), .body = .empty, .child_depth = 0 });
            continue;
        }
        if (stack.items.len == 0) continue;
        const top = &stack.items[stack.items.len - 1];
        if (u.eql(t, "// yum:end hole") and top.child_depth == 0) {
            const fr = stack.pop().?;
            u.append(OldHole, &out, .{ .key = fr.key, .code = fr.body.items });
            continue;
        }
        if (u.eql(t, "// yum:children")) {
            if (top.child_depth == 0) {
                const rel = if (line.len >= top.pad) line[top.pad..] else t;
                u.putf(&top.body, "{s}\n", .{rel});
            }
            top.child_depth += 1;
            continue;
        }
        if (u.eql(t, "// yum:end children")) {
            top.child_depth -|= 1;
            continue;
        }
        if (top.child_depth > 0) continue;
        const rel = if (indentOf(line) >= top.pad) line[top.pad..] else t;
        u.putf(&top.body, "{s}\n", .{rel});
    }
    return out.items;
}

/// The AI's helper code kept in a compiled section, or "".
pub fn extractHelpers(sec: []const u8) []const u8 {
    const b = std.mem.indexOf(u8, sec, "// yum:helpers\n") orelse return "";
    const e = std.mem.indexOf(u8, sec, "// yum:end helpers") orelse return "";
    if (e < b) return "";
    return sec[b + "// yum:helpers\n".len .. e];
}

/// A finished compiled function section.
pub fn section(cfg: Config, name: []const u8, helpers: []const u8, body: []const u8) []const u8 {
    const cp = cfg.comment();
    var s: u.Str = .empty;
    u.putf(&s, "{s} yum:begin fn {s}\n{s} yum:compiled\n", .{ cp, name, cp });
    if (u.trim(helpers).len > 0) u.putf(&s, "// yum:helpers\n{s}\n// yum:end helpers\n", .{u.trimRight(helpers)});
    u.putf(&s, "{s}\n{s} yum:end fn {s}", .{ body, cp, name });
    return s.items;
}

pub fn isCompiled(sec: []const u8) bool {
    return std.mem.indexOf(u8, sec, "yum:compiled") != null;
}

test "compile a function" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const parser = @import("parser.zig");
    const src =
        \\struct Player {
        \\    str name
        \\    int hp = 100
        \\}
        \\enum Mood { calm, angry }
        \\Player hurt(Player p, u8 amount) {
        \\    q := p;
        \\    fixed := 2;
        \\    q.hp -= amount * fixed;
        \\    | play a sound
        \\    if q.hp < 0 {
        \\        q.hp = 0;
        \\    }
        \\    <- q;
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try std.testing.expectEqual(@as(usize, 0), d.list.items.len);
    const c = compileFn(file, file.fns[0], &.{});
    try std.testing.expectEqual(@as(usize, 1), c.holes.len);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "var q: Player = p;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "const fixed: i64 = 2;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "q.hp -= @as(i64, @intCast((amount * @as(u8, @intCast(fixed)))));") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "// yum:fill hurt.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "return q;") != null);
    c.holes[0].code = "std.debug.print(\"ouch\\n\", .{});";
    const filled = try fill(c.skeleton, c.holes);
    try std.testing.expect(std.mem.indexOf(u8, filled, "// yum:hole L10 play a sound") != null);
    const old = extractHoles(filled);
    try std.testing.expectEqual(@as(usize, 1), old.len);
    try std.testing.expectEqualStrings("play a sound", old[0].key);
}

test "main(args)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", "main(args) {\n    print(len(args));\n}\n", &d);
    check.resolve(file, .{}, &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    // the untyped parameter of main is the command line
    try T.expectEqualStrings("[str]", file.fns[0].params[0].ty);
    const c = compileFn(file, file.fns[0], &.{});
    try T.expect(std.mem.indexOf(u8, c.skeleton, "pub fn main(yum_init: std.process.Init) void {") != null);
    try T.expect(std.mem.indexOf(u8, c.skeleton, "const args: std.ArrayList([]const u8) = yum_args:") != null);

    // any other shape of main is an error
    var d2: ast.Diags = .{};
    const bad = parser.parse("t.yum", "main(int n) {\n    print(n);\n}\n", &d2);
    check.resolve(bad, .{}, &d2);
    check.check(bad, .{}, &d2);
    var found = false;
    for (d2.list.items) |it| {
        if (u.eql(it.code, "E035")) found = true;
    }
    try T.expect(found);
}


test "parameters: changed copies, constants and defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    const src =
        \\int scale(int x::, int by := 10, int plus :: 1) {
        \\    by += 1;
        \\    <- x * by + plus;
        \\}
        \\main {
        \\    print(scale(2));
        \\}
        \\
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    check.check(file, .{}, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    const ps = file.fns[0].params;
    try T.expect(ps[0].is_const and ps[0].default == null);
    try T.expect(!ps[1].is_const and ps[1].default != null);
    try T.expect(ps[2].is_const and ps[2].default != null);
    // the call gets the left-out defaults
    const call = file.fns[1].body[0].call;
    try T.expectEqual(@as(usize, 3), call.args[0].call.?.args.len);
    // only the parameter that changes becomes a `var` copy
    const c = compileFn(file, file.fns[0], &.{});
    try T.expect(std.mem.indexOf(u8, c.skeleton, "pub fn scale(x: i64, yum_p_by: i64, plus: i64) i64 {") != null);
    try T.expect(std.mem.indexOf(u8, c.skeleton, "var by: i64 = yum_p_by;") != null);

    // changing a `::` parameter is E024
    var d2: ast.Diags = .{};
    const bad = parser.parse("t.yum", "int f(int x::) {\n    x += 1;\n    <- x;\n}\nmain {\n    print(f(1));\n}\n", &d2);
    check.check(bad, .{}, &d2);
    var found = false;
    for (d2.list.items) |it| {
        if (u.eql(it.code, "E024")) found = true;
    }
    try T.expect(found);
}


test "a local without a value starts at the zero value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    const src =
        \\int f() {
        \\    int total;
        \\    str name;
        \\    total += 2;
        \\    print(name);
        \\    <- total;
        \\}
        \\main {
        \\    print(f());
        \\}
        \\
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    check.check(file, .{}, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    try T.expect(file.fns[0].body[0].bind.zero);
    const c = compileFn(file, file.fns[0], &.{});
    try T.expect(std.mem.indexOf(u8, c.skeleton, "var total: i64 = 0;") != null);
    try T.expect(std.mem.indexOf(u8, c.skeleton, "const name: []const u8 = \"\";") != null);
}

/// `line` without the `// L<n>` tag of its Yum line (see `Emitter.mark`).
pub fn stripMark(line: []const u8) []const u8 {
    const at = std.mem.lastIndexOf(u8, line, " // L") orelse return line;
    const digits = line[at + " // L".len ..];
    if (digits.len == 0) return line;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return line;
    return line[0..at];
}

/// The Yum line a line of generated code came from: the tag on it, or 0.
pub fn markOf(line: []const u8) u32 {
    const stripped = stripMark(line);
    if (stripped.len == line.len) return 0;
    return std.fmt.parseInt(u32, line[stripped.len + " // L".len ..], 10) catch 0;
}
