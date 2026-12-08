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

pub fn zigType(t: []const u8) []const u8 {
    if (t.len > 0 and t[0] == '!') return u.fmt("!{s}", .{zigType(t[1..])});
    if (t.len >= 2 and t[0] == '[' and t[t.len - 1] == ']') return u.fmt("std.ArrayList({s})", .{zigType(u.trim(t[1 .. t.len - 1]))});
    if (u.eql(t, "int")) return "i64";
    if (u.eql(t, "float")) return "f64";
    if (u.eql(t, "str")) return "[]const u8";
    if (u.eql(t, "never")) return "noreturn";
    return t; // bool, void, user types
}

fn baseType(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

fn isList(t: []const u8) bool {
    const b = baseType(t);
    return b.len >= 2 and b[0] == '[';
}

// ---- expressions ------------------------------------------------------------------

const Var = struct { name: []const u8, ty: ?[]const u8, mutable: bool };

pub const Cx = struct {
    file: ast.File,
    f: ?ast.Fn = null,
    /// Prefix for parameter names (law tests use `yum_`).
    param_prefix: []const u8 = "",
    scope: std.ArrayList(Var) = .empty,
    /// Counter for unique labels (list literals).
    labels: u32 = 0,

    fn lookup(cx: *Cx, name: []const u8) ?Var {
        var i = cx.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (u.eql(cx.scope.items[i].name, name)) return cx.scope.items[i];
        }
        return null;
    }

    fn isParam(cx: *Cx, name: []const u8) ?ast.Param {
        const f = cx.f orelse return null;
        for (f.params) |p| if (u.eql(p.name, name)) return p;
        return null;
    }

    /// Static type of an expression (the checker has already verified it).
    pub fn typeOf(cx: *Cx, e: ast.Expr) []const u8 {
        switch (e.kind) {
            .string => return "str",
            .int => return "int",
            .float => return "float",
            .boolean => return "bool",
            .ident => {
                if (cx.lookup(e.text)) |v| return v.ty orelse "int";
                if (cx.isParam(e.text)) |p| return p.ty;
                if (ast.findConst(cx.file, e.text)) |k| return k.ty;
                if (cx.file.findLet(e.text)) |l| return l.ty;
                return "int";
            },
            .field => {
                const base = e.lhs.?.*;
                if (base.kind == .ident) if (ast.findType(cx.file, base.text)) |td| return td.name;
                const td = ast.findType(cx.file, baseType(cx.typeOf(base))) orelse return "int";
                const f = td.field(e.op) orelse return "int";
                return f.ty orelse td.name;
            },
            .struct_lit => return e.op,
            .list => return if (e.items.len > 0) u.fmt("[{s}]", .{cx.typeOf(e.items[0])}) else "[]",
            .index => {
                const lt = baseType(cx.typeOf(e.lhs.?.*));
                return if (lt.len >= 2 and lt[0] == '[') u.trim(lt[1 .. lt.len - 1]) else "int";
            },
            .call => {
                const cl = e.call.?.*;
                if (std.mem.indexOfScalar(u8, cl.name, '.')) |dot| return cl.name[0..dot];
                if (cx.file.findFn(cl.name)) |f| return baseType(f.ret_type orelse "void");
                if (u.eql(cl.name, "float")) return "float";
                return "int"; // int(), len()
            },
            .unary => return if (u.eql(e.op, "not")) "bool" else cx.typeOf(e.lhs.?.*),
            .binary => {
                if (std.mem.indexOf(u8, "+-*/%", e.op) != null and e.op.len == 1) {
                    const l = baseType(cx.typeOf(e.lhs.?.*));
                    const r = baseType(cx.typeOf(e.rhs.?.*));
                    return if (u.eql(l, "float") or u.eql(r, "float")) "float" else "int";
                }
                return "bool";
            },
        }
    }

    pub fn expr(cx: *Cx, e: ast.Expr) []const u8 {
        switch (e.kind) {
            .string, .int, .float, .boolean => return e.text,
            .ident => {
                if (cx.lookup(e.text) == null) if (cx.isParam(e.text) != null) return u.fmt("{s}{s}", .{ cx.param_prefix, ident(e.text) });
                return ident(e.text);
            },
            .field => {
                const base = e.lhs.?.*;
                if (base.kind == .ident) if (ast.findType(cx.file, base.text)) |td| {
                    if (td.kind == .@"union") return u.fmt("{s}{{ .{s} = {{}} }}", .{ td.name, ident(e.op) });
                    return u.fmt("{s}.{s}", .{ td.name, ident(e.op) });
                };
                return u.fmt("{s}.{s}", .{ cx.expr(base), ident(e.op) });
            },
            .struct_lit => {
                var s: u.Str = .empty;
                u.putf(&s, "{s}{{", .{e.op});
                for (e.fields, 0..) |f, i| u.putf(&s, "{s} .{s} = {s}", .{ if (i > 0) "," else "", ident(f.name), cx.expr(f.value) });
                u.put(&s, if (e.fields.len > 0) " }" else "}");
                return s.items;
            },
            .list => {
                if (e.items.len == 0) return ".empty";
                // a list literal allocates; lists live as long as the program
                cx.labels += 1;
                const elem = zigType(baseType(cx.typeOf(e.items[0])));
                var s: u.Str = .empty;
                u.putf(&s, "yum_list{d}: {{ var yum_l{d}: std.ArrayList({s}) = .empty; yum_l{d}.appendSlice(std.heap.page_allocator, &[_]{s}{{", .{ cx.labels, cx.labels, elem, cx.labels, elem });
                for (e.items, 0..) |it, i| u.putf(&s, "{s} {s}", .{ if (i > 0) "," else "", cx.expr(it) });
                u.putf(&s, " }}) catch @panic(\"out of memory\"); break :yum_list{d} yum_l{d}; }}", .{ cx.labels, cx.labels });
                return s.items;
            },
            .index => return u.fmt("{s}.items[@intCast({s})]", .{ cx.expr(e.lhs.?.*), cx.expr(e.rhs.?.*) }),
            .call => return cx.call(e.call.?.*),
            .unary => {
                const z = cx.expr(e.lhs.?.*);
                return if (u.eql(e.op, "not")) u.fmt("!({s})", .{z}) else u.fmt("-({s})", .{z});
            },
            .binary => {
                const l = cx.expr(e.lhs.?.*);
                const r = cx.expr(e.rhs.?.*);
                const op = e.op;
                if (u.eql(op, "=>")) return u.fmt("(!({s}) or ({s}))", .{ l, r });
                if (u.eql(op, "and") or u.eql(op, "or")) return u.fmt("({s} {s} {s})", .{ l, op, r });
                const lt = baseType(cx.typeOf(e.lhs.?.*));
                if (u.eql(lt, "str") and (u.eql(op, "==") or u.eql(op, "!="))) {
                    const eq = u.fmt("std.mem.eql(u8, {s}, {s})", .{ l, r });
                    return if (u.eql(op, "!=")) u.fmt("!{s}", .{eq}) else eq;
                }
                const float = u.eql(lt, "float") or u.eql(baseType(cx.typeOf(e.rhs.?.*)), "float");
                if (u.eql(op, "/") and !float) return u.fmt("@divTrunc({s}, {s})", .{ l, r });
                if (u.eql(op, "%")) return u.fmt("@rem({s}, {s})", .{ l, r });
                return u.fmt("({s} {s} {s})", .{ l, op, r });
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
            } else if (u.eql(t, "int") or u.eql(t, "float")) {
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

    fn call(cx: *Cx, c: ast.Call) []const u8 {
        if (std.mem.indexOfScalar(u8, c.name, '.')) |dot| {
            return u.fmt("{s}{{ .{s} = {s} }}", .{ c.name[0..dot], ident(c.name[dot + 1 ..]), cx.expr(c.args[0]) });
        }
        const callee = cx.file.findFn(c.name);
        if (callee == null and u.eql(c.name, "print")) return cx.printCall(c);
        if (callee == null and u.eql(c.name, "append") and c.args.len == 2) {
            return u.fmt("{s}.append(std.heap.page_allocator, {s}) catch @panic(\"out of memory\")", .{ cx.expr(c.args[0]), cx.expr(c.args[1]) });
        }
        if (callee == null and c.args.len == 1) {
            const a = cx.expr(c.args[0]);
            if (u.eql(c.name, "float")) return if (u.eql(baseType(cx.typeOf(c.args[0])), "float")) a else u.fmt("@as(f64, @floatFromInt({s}))", .{a});
            if (u.eql(c.name, "int")) return if (u.eql(baseType(cx.typeOf(c.args[0])), "int")) a else u.fmt("@as(i64, @intFromFloat({s}))", .{a});
            if (u.eql(c.name, "len")) return if (isList(cx.typeOf(c.args[0]))) u.fmt("@as(i64, @intCast({s}.items.len))", .{a}) else u.fmt("@as(i64, @intCast({s}.len))", .{a});
        }
        var s: u.Str = .empty;
        const rt = if (callee) |f| f.ret_type orelse "" else "";
        if (rt.len > 0 and rt[0] == '!') u.put(&s, "try ");
        u.putf(&s, "{s}(", .{ident(c.name)});
        for (c.args, 0..) |a, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", cx.expr(a) });
        u.put(&s, ")");
        return s.items;
    }
};

// ---- the compiler-owned `types` section ----------------------------------------------

/// Constants, types and globals as Zig, or "" if there are none.
pub fn typesSection(cfg: Config, file: ast.File) []const u8 {
    if (file.types.len + file.consts.len + file.lets.len == 0) return "";
    const cp = cfg.comment();
    var cx: Cx = .{ .file = file };
    var s: u.Str = .empty;
    u.putf(&s, "{s} yum:begin types\n{s} Compiled by yumc from the declarations in {s}, not by the AI.\n", .{ cp, cp, file.path });
    for (file.consts) |k| u.putf(&s, "pub const {s}: {s} = {s};\n", .{ ident(k.name), zigType(k.ty), cx.expr(k.value) });
    for (file.types) |td| {
        if (td.kind == .@"opaque") continue; // defined by the AI in the prelude
        u.put(&s, "\n");
        switch (td.kind) {
            .@"opaque" => unreachable,
            .@"struct" => u.putf(&s, "pub const {s} = struct {{\n", .{td.name}),
            .@"enum" => u.putf(&s, "pub const {s} = enum {{\n", .{td.name}),
            .@"union" => u.putf(&s, "pub const {s} = union(enum) {{\n", .{td.name}),
        }
        for (td.fields) |f| {
            if (f.desc) |d| u.putf(&s, "    /// {s}\n", .{d});
            switch (td.kind) {
                .@"struct" => {
                    u.putf(&s, "    {s}: {s}", .{ ident(f.name), zigType(f.ty.?) });
                    if (f.default) |d| {
                        u.putf(&s, " = {s}", .{cx.expr(d)});
                    } else if (isList(f.ty.?)) u.put(&s, " = .empty");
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
        const init = if (l.value) |v| cx.expr(v) else zeroValue(file, l.ty, 0);
        u.putf(&s, "pub var {s}: {s} = {s};\n", .{ ident(l.name), zigType(l.ty), init });
    }
    u.putf(&s, "{s} yum:end types", .{cp});
    return s.items;
}

/// The starting value of a global without `= value`.
fn zeroValue(file: ast.File, t: []const u8, depth: usize) []const u8 {
    if (isList(t)) return ".empty";
    if (u.eql(t, "int") or u.eql(t, "float")) return "0";
    if (u.eql(t, "bool")) return "false";
    if (u.eql(t, "str")) return "\"\"";
    const td = ast.findType(file, t) orelse return "undefined";
    if (depth > 16) return "undefined";
    switch (td.kind) {
        .@"opaque" => return "undefined",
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
                if (f.default != null or isList(f.ty.?)) continue;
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

pub const Compiled = struct {
    /// Function (and prose-law tests) with `// yum:fill <id>` placeholder lines.
    skeleton: []const u8,
    holes: []Hole,
};

const Emitter = struct {
    cx: Cx,
    filler: []const []const u8,
    out: u.Str = .empty,
    holes: std.ArrayList(Hole) = .empty,
    laws_out: u.Str = .empty,

    fn line(em: *Emitter, depth: usize, text: []const u8) void {
        for (0..depth) |_| u.put(&em.out, "    ");
        u.put(&em.out, text);
        u.put(&em.out, "\n");
    }

    fn newHole(em: *Emitter, kind: HoleKind, text: []const u8, src_line: u32) *Hole {
        const id = u.fmt("{s}.{d}", .{ em.cx.f.?.name, em.holes.items.len + 1 });
        u.append(Hole, &em.holes, .{ .id = id, .kind = kind, .text = canon.stripFiller(text, em.filler), .line = src_line });
        return &em.holes.items[em.holes.items.len - 1];
    }

    fn block(em: *Emitter, stmts: []const ast.Stmt, depth: usize) void {
        const mark = em.cx.scope.items.len;
        defer em.cx.scope.shrinkRetainingCapacity(mark);
        for (stmts) |s| {
            em.stmt(s, depth);
            if (s == .ret or s == .@"break" or s == .@"continue") break; // the rest can never run (W105)
        }
    }

    fn stmt(em: *Emitter, s: ast.Stmt, depth: usize) void {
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
                } else {
                    const h = em.newHole(.stmt, it.text, it.line);
                    em.line(depth, u.fmt("// yum:fill {s}", .{h.id}));
                }
            },
            .explicit => |e| {
                em.line(depth, u.fmt("// yum:L{d} explicit", .{e.line}));
                for (dedent(e.raw)) |l| em.line(if (l.len > 0) depth else 0, l);
            },
            .ret => |r| {
                if (r.value) |v| em.line(depth, u.fmt("return {s};", .{em.cx.expr(v)})) else em.line(depth, "return;");
            },
            .call => |c| em.line(depth, u.fmt("{s};", .{em.cx.call(c)})),
            .attr => |a| em.line(depth, u.fmt("// ~ {s}: {s}", .{ a.key, a.value })),
            .law => |l| if (l.expr == null) {
                const h = em.newHole(.law, u.trim(l.text[1..]), l.line);
                u.putf(&em.laws_out, "\ntest \"law {s}:{d} ({s}): {s}\" {{\n    // yum:fill {s}\n}}\n", .{ em.cx.file.path, l.line, em.cx.f.?.name, escape(h.text), h.id });
            },
            .bind => |b| em.bind(b, depth),
            .assign => |a| {
                const t = em.cx.expr(a.target);
                const v = em.cx.expr(a.value);
                const int = u.eql(baseType(em.cx.typeOf(a.target)), "int");
                if (u.eql(a.op, "/=") and int) {
                    em.line(depth, u.fmt("{s} = @divTrunc({s}, {s});", .{ t, t, v }));
                } else if (u.eql(a.op, "%=")) {
                    em.line(depth, u.fmt("{s} = @rem({s}, {s});", .{ t, t, v }));
                } else em.line(depth, u.fmt("{s} {s} {s};", .{ t, a.op, v }));
            },
            .@"if" => |f| em.ifStmt(f, depth, false),
            .@"while" => |w| {
                switch (w.cond) {
                    .expr => |e| em.line(depth, u.fmt("while ({s}) {{", .{em.cx.expr(e)})),
                    .prose => |text| {
                        const h = em.newHole(.cond, text, w.line);
                        em.line(depth, "while (");
                        em.line(depth + 1, u.fmt("// yum:fill {s}", .{h.id}));
                        em.line(depth, ") {");
                    },
                }
                em.block(w.body, depth + 1);
                em.line(depth, "}");
            },
            .@"for" => |f| em.forStmt(f, depth),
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

    fn bind(em: *Emitter, b: ast.Bind, depth: usize) void {
        const v = em.cx.expr(b.value);
        if (b.isDiscard()) {
            em.line(depth, u.fmt("_ = {s};", .{v}));
            return;
        }
        // assignment to an existing var or a global let
        if (!b.mutable and b.ty == null) {
            if (em.cx.lookup(b.name)) |prev| if (prev.mutable) {
                em.line(depth, u.fmt("{s} = {s};", .{ ident(b.name), v }));
                return;
            };
            if (em.cx.lookup(b.name) == null and em.cx.file.findLet(b.name) != null) {
                em.line(depth, u.fmt("{s} = {s};", .{ ident(b.name), v }));
                return;
            }
        }
        const ty = b.ty orelse em.cx.typeOf(b.value);
        u.append(Var, &em.cx.scope, .{ .name = b.name, .ty = ty, .mutable = b.mutable });
        em.line(depth, u.fmt("{s} {s}: {s} = {s};", .{ if (b.mutable) "var" else "const", ident(b.name), zigType(baseType(ty)), v }));
    }

    fn forStmt(em: *Emitter, f: ast.For, depth: usize) void {
        const mark = em.cx.scope.items.len;
        defer em.cx.scope.shrinkRetainingCapacity(mark);
        if (f.range_end) |end| {
            // lo..hi, hi excluded and computed once
            const v = if (u.eql(f.name, "_")) u.fmt("yum_i{d}", .{f.line}) else ident(f.name);
            em.line(depth, "{");
            em.line(depth + 1, u.fmt("const yum_end{d}: i64 = {s};", .{ f.line, em.cx.expr(end) }));
            em.line(depth + 1, u.fmt("var {s}: i64 = {s};", .{ v, em.cx.expr(f.iter) }));
            em.line(depth + 1, u.fmt("while ({s} < yum_end{d}) : ({s} += 1) {{", .{ v, f.line, v }));
            if (!u.eql(f.name, "_")) u.append(Var, &em.cx.scope, .{ .name = f.name, .ty = "int", .mutable = false });
            em.block(f.body, depth + 2);
            em.line(depth + 1, "}");
            em.line(depth, "}");
            return;
        }
        const lt = baseType(em.cx.typeOf(f.iter));
        const elem = if (lt.len >= 2) u.trim(lt[1 .. lt.len - 1]) else "int";
        if (!u.eql(f.name, "_")) u.append(Var, &em.cx.scope, .{ .name = f.name, .ty = elem, .mutable = false });
        em.line(depth, u.fmt("for ({s}.items) |{s}| {{", .{ em.cx.expr(f.iter), if (u.eql(f.name, "_")) "_" else ident(f.name) }));
        em.block(f.body, depth + 1);
        em.line(depth, "}");
    }

    fn ifStmt(em: *Emitter, f: ast.If, depth: usize, chained: bool) void {
        const head = if (chained) "} else if (" else "if (";
        switch (f.cond) {
            .expr => |e| em.line(depth, u.fmt("{s}{s}) {{", .{ head, em.cx.expr(e) })),
            .prose => |text| {
                const h = em.newHole(.cond, text, f.line);
                em.line(depth, head);
                em.line(depth + 1, u.fmt("// yum:fill {s}", .{h.id}));
                em.line(depth, ") {");
            },
        }
        em.block(f.then, depth + 1);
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

fn escape(s: []const u8) []const u8 {
    var out: u.Str = .empty;
    for (s) |ch| switch (ch) {
        '"' => u.put(&out, "\\\""),
        '\\' => u.put(&out, "\\\\"),
        else => out.append(u.gpa, ch) catch u.oom(),
    };
    return out.items;
}

/// Lines of an explicit block with their common indentation removed.
fn dedent(raw: []const u8) []const []const u8 {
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

pub fn signature(file: ast.File, f: ast.Fn) []const u8 {
    _ = file;
    var s: u.Str = .empty;
    u.putf(&s, "pub fn {s}(", .{ident(f.name)});
    for (f.params, 0..) |p, i| u.putf(&s, "{s}{s}: {s}", .{ if (i > 0) ", " else "", ident(p.name), zigType(p.ty) });
    u.putf(&s, ") {s}", .{zigType(f.ret_type orelse "void")});
    return s.items;
}

/// Compile one function. Its holes are numbered `NAME.1`, `NAME.2`, ...
pub fn compileFn(file: ast.File, f: ast.Fn, filler: []const []const u8) Compiled {
    var em: Emitter = .{ .cx = .{ .file = file, .f = f }, .filler = filler };
    for (f.params) |p| u.append(Var, &em.cx.scope, .{ .name = p.name, .ty = p.ty, .mutable = false });
    em.line(0, u.fmt("// yum:L{d}", .{f.line}));
    em.line(0, u.fmt("{s} {{", .{signature(file, f)}));
    em.block(f.body, 1);
    em.line(0, "}");
    u.put(&em.out, em.laws_out.items);
    return .{ .skeleton = em.out.items, .holes = em.holes.items };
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
        \\    name: str
        \\    hp: int = 100
        \\}
        \\enum Mood { calm, angry }
        \\fn hurt(p: Player, amount: int) -> Player {
        \\    var q = p
        \\    q.hp -= amount
        \\    | play a sound
        \\    if q.hp < 0 {
        \\        q.hp = 0
        \\    }
        \\    < q
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try std.testing.expectEqual(@as(usize, 0), d.list.items.len);
    const c = compileFn(file, file.fns[0], &.{});
    try std.testing.expectEqual(@as(usize, 1), c.holes.len);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "var q: Player = p;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "q.hp -= amount;") != null);
    try std.testing.expect(std.mem.indexOf(u8, c.skeleton, "// yum:fill hurt.1") != null);
    c.holes[0].code = "std.debug.print(\"ouch\\n\", .{});";
    const filled = try fill(c.skeleton, c.holes);
    try std.testing.expect(std.mem.indexOf(u8, filled, "// yum:hole L9 play a sound") != null);
    const old = extractHoles(filled);
    try std.testing.expectEqual(@as(usize, 1), old.len);
    try std.testing.expectEqualStrings("play a sound", old[0].key);
}
