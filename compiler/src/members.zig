//! The members of a class, by their bare names (SPEC.md section 4.3b).
//!
//! Inside a method, a field or method of its class is used without `self.`:
//! `hp -= 5;` is `self.hp -= 5;` and `heal(5)` is `self.heal(5)`. A constant
//! of the class (`LIMIT :: 3` in the class body) is `LIMIT` inside the class
//! and `Node.LIMIT` outside it; it is the plain constant `Node_LIMIT`.
//!
//! This pass runs on each file right after it is parsed and rewrites those
//! names, so every later pass sees `self.hp`, `self.heal(5)` and `Node_LIMIT`.
//! A parameter or local that has the name of a member of its class would
//! hide it, so it is an error (E007). A `priv` constant used outside its
//! class is E045 (the checker does the same for `priv` fields and methods).
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const Pass = struct {
    fns: []const ast.Fn,
    types: []const ast.TypeDecl,
    consts: []const ast.Const,
    d: *ast.Diags,
    /// The class whose method is being rewritten, or null outside methods.
    class: ?*const ast.TypeDecl = null,
    /// The function being rewritten, for messages.
    fn_name: []const u8 = "",
    /// In a constant or a field's default there is no object: only the
    /// class's constants are members there.
    consts_only: bool = false,

    fn findType(p: *Pass, name: []const u8) ?*const ast.TypeDecl {
        for (p.types) |*t| if (u.eql(t.name, name)) return t;
        return null;
    }

    /// The constant `member` of the class `class`.
    fn classConst(p: *Pass, class: []const u8, member: []const u8) ?*const ast.Const {
        for (p.consts) |*k| if (k.owner) |o| if (u.eql(o, class) and u.eql(k.member, member)) return k;
        return null;
    }

    fn isMethod(p: *Pass, class: []const u8, name: []const u8) bool {
        for (p.fns) |f| if (f.method) |m| if (u.eql(m, name) and f.params.len > 0 and u.eql(f.params[0].ty, class)) return true;
        return false;
    }

    /// What `name` is in the class being rewritten: "field", "constant", "method", or null.
    fn memberKind(p: *Pass, name: []const u8) ?[]const u8 {
        const td = p.class orelse return null;
        if (td.field(name) != null) return "field";
        if (p.classConst(td.name, name) != null) return "constant";
        if (p.isMethod(td.name, name)) return "method";
        return null;
    }

    /// A parameter or local named like a member of the class would hide it.
    fn local(p: *Pass, name: []const u8, line: u32, col: u32, what: []const u8) void {
        const td = p.class orelse return;
        const kind = p.memberKind(name) orelse return;
        const means = if (u.eql(kind, "method")) u.fmt("`{s}(...)` calls `self.{s}(...)`", .{ name, name }) else if (u.eql(kind, "field")) u.fmt("`{s}` means `self.{s}`", .{ name, name }) else u.fmt("`{s}` means `{s}.{s}`", .{ name, td.name, name });
        p.d.err("E007", line, col, u.fmt("{s} `{s}` of `{s}` has the name of a {s} of class `{s}`: inside its methods {s}, so pick another name", .{ what, name, p.fn_name, kind, td.name, means }));
    }

    fn constRef(p: *Pass, e: *ast.Expr, k: *const ast.Const, line: u32, col: u32) void {
        if (k.is_priv) {
            const inside = if (p.class) |td| u.eql(td.name, k.owner.?) else false;
            if (!inside) p.d.err("E045", line, col, u.fmt("`{s}.{s}` is `priv`: only the methods of class `{s}` may use it", .{ k.owner.?, k.member, k.owner.? }));
        }
        const grouped = e.grouped;
        e.* = .{ .kind = .ident, .text = k.name, .grouped = grouped };
    }

    fn selfExpr() *ast.Expr {
        const s = u.gpa.create(ast.Expr) catch u.oom();
        s.* = .{ .kind = .ident, .text = "self" };
        return s;
    }

    fn expr(p: *Pass, e: *ast.Expr, line: u32, col: u32) void {
        switch (e.kind) {
            .ident => {
                const td = p.class orelse return;
                if (!p.consts_only and td.field(e.text) != null) {
                    // copied first: `e.* = .{ ... }` writes into `e` while it is read
                    const name = e.text;
                    const grouped = e.grouped;
                    e.* = .{ .kind = .field, .text = u.fmt("self.{s}", .{name}), .op = name, .lhs = selfExpr(), .grouped = grouped };
                } else if (p.classConst(td.name, e.text)) |k| p.constRef(e, k, line, col);
            },
            .call => p.call(e.call.?, line, col),
            .field => {
                const base = e.lhs.?;
                // `Node.LIMIT`: a constant of the class
                if (base.kind == .ident) if (p.findType(base.text)) |td| if (td.kind == .class) if (p.classConst(td.name, e.op)) |k| {
                    p.constRef(e, k, line, col);
                    return;
                };
                p.expr(base, line, col);
            },
            .struct_lit => for (e.fields) |*fi| p.expr(@constCast(&fi.value), line, col),
            .binary, .unary, .index => {
                if (e.lhs) |l| p.expr(l, line, col);
                if (e.rhs) |x| p.expr(x, line, col);
            },
            .list => for (e.items) |*it| p.expr(@constCast(it), line, col),
            .string, .int, .float, .boolean, .null_lit => {},
        }
    }

    fn call(p: *Pass, c: *ast.Call, line: u32, col: u32) void {
        if (c.recv) |rv| {
            p.expr(rv, line, col);
        } else if (p.class) |td| if (p.isMethod(td.name, c.name)) {
            // `heal(5)` inside a method of the class: `self.heal(5)`
            c.recv = selfExpr();
            c.name = u.fmt("self.{s}", .{c.name});
        };
        for (c.args) |*a| p.expr(a, line, col);
    }

    fn cond(p: *Pass, c: *ast.Cond, line: u32, col: u32) void {
        switch (c.*) {
            .expr => |*e| p.expr(e, line, col),
            .prose => {},
        }
    }

    fn block(p: *Pass, stmts: []const ast.Stmt) void {
        for (stmts) |*s| p.stmt(@constCast(s));
    }

    fn stmt(p: *Pass, s: *ast.Stmt) void {
        switch (s.*) {
            .@"while" => |*w| {
                if (w.bind) |n| p.local(n, w.line, w.col, "the name");
                p.cond(&w.cond, w.line, w.col);
                p.block(w.body);
            },
            .@"for" => |*f| {
                if (!u.eql(f.name, "_")) p.local(f.name, f.line, f.col, "loop variable");
                if (f.index) |ix| p.local(ix, f.line, f.col, "loop index");
                p.expr(&f.iter, f.line, f.col);
                if (f.range_end) |*e| p.expr(e, f.line, f.col);
                p.block(f.body);
            },
            .@"break", .@"continue", .explicit, .attr, .hint => {},
            .intent => |*it| p.block(it.children),
            .ret => |*r| if (r.value) |*v| p.expr(v, r.line, r.col),
            .call => |*c| p.call(c, c.line, c.col),
            .@"defer" => |*d| p.block(d.body),
            .law => |*l| if (l.expr) |*e| {
                p.expr(e, l.line, l.col);
                if (l.given) |*g| p.expr(g, l.line, l.col);
            },
            .bind => |*b| {
                if (!b.isDiscard()) p.local(b.name, b.line, b.col, "local");
                p.expr(&b.value, b.line, b.col);
            },
            .@"if" => |*f| {
                if (f.bind) |n| p.local(n, f.line, f.col, "the name");
                p.cond(&f.cond, f.line, f.col);
                if (f.unless) |*c| p.cond(c, f.line, f.col);
                p.block(f.then);
                if (f.else_body) |eb| p.block(eb);
            },
            .assign => |*a| {
                p.expr(&a.target, a.line, a.col);
                p.expr(&a.value, a.line, a.col);
            },
            .match => |*m| {
                p.expr(&m.value, m.line, m.col);
                for (m.cases) |c| {
                    if (c.bind) |n| p.local(n, c.line, c.col, "the name");
                    p.block(c.body);
                }
            },
        }
    }
};

/// Rewrite the bare member names in the methods of the classes of one file,
/// and `Class.CONSTANT` everywhere (see the top of this file).
pub fn desugar(fns: []ast.Fn, types: []const ast.TypeDecl, consts: []ast.Const, d: *ast.Diags) void {
    var has_class = false;
    for (types) |t| if (t.kind == .class) {
        has_class = true;
    };
    if (!has_class) return;
    var p: Pass = .{ .fns = fns, .types = types, .consts = consts, .d = d };

    p.consts_only = true;
    // a constant of a class may use the class's other constants by their bare names
    for (consts) |*k| {
        p.class = if (k.owner) |o| p.findType(o) else null;
        p.fn_name = k.name;
        p.expr(&k.value, k.line, k.col);
    }
    for (types) |*td| if (td.kind == .class) for (td.fields) |f| {
        p.class = td;
        if (f.default) |*def| p.expr(@constCast(def), f.line, f.col);
    };

    p.consts_only = false;
    for (fns) |*f| {
        if (f.is_extern) continue;
        p.class = null;
        p.fn_name = f.name;
        if (f.method != null) {
            p.class = p.findType(f.params[0].ty);
            p.fn_name = u.fmt("{s}.{s}", .{ f.params[0].ty, f.method.? });
            for (f.params[1..]) |*prm| {
                p.local(prm.name, prm.line, prm.col, "parameter");
                // a default is a constant: `int n :: LIMIT` is the class's constant
                if (prm.default) |*dv| {
                    p.consts_only = true;
                    p.expr(dv, prm.line, prm.col);
                    p.consts_only = false;
                }
            }
        }
        p.block(f.body);
    }
}

test "bare members, class constants, positional literals, ? return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    defer ast.class_names = &.{};
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    const src =
        \\class Box {
        \\    priv LIMIT :: 3
        \\    int n
        \\    priv int hidden = 1
        \\
        \\    ? grow(int by) {
        \\        n += by + LIMIT;
        \\        <- n + bump();
        \\    }
        \\
        \\    priv int bump() {
        \\        <- hidden;
        \\    }
        \\}
        \\
        \\struct P { int x, int y }
        \\
        \\main {
        \\    b := Box{n: 1,};
        \\    p := P{2, 3};
        \\    print(b.grow(p.x), p.y);
        \\    destroy b;
        \\}
        \\
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    check.check(file, .{}, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    try T.expectEqualStrings("Box_LIMIT", file.consts[0].name);
    const grow = file.findFn("Box_grow").?;
    try T.expectEqualStrings("int", grow.ret_type.?);
    // `n += ...` is `self.n += ...`, `LIMIT` the class's constant, `bump()` a method call
    const a = grow.body[0].assign;
    try T.expectEqualStrings("self.n", a.target.text);
    try T.expectEqualStrings("Box_LIMIT", a.value.rhs.?.text);

    // outside the class: `priv` members, and a parameter named like a field
    const bad =
        \\class Box {
        \\    priv LIMIT :: 3
        \\    int n
        \\    priv int hidden = 1
        \\
        \\    int get(int n) {
        \\        <- n + self.n;
        \\    }
        \\}
        \\
        \\main {
        \\    b := Box{n: 1};
        \\    print(Box.LIMIT);
        \\    print(b.hidden);
        \\    destroy b;
        \\}
        \\
    ;
    var d2: ast.Diags = .{};
    const f2 = parser.parse("t.yum", bad, &d2);
    var e007 = false;
    var e045 = false;
    for (d2.list.items) |x| {
        if (u.eql(x.code, "E007")) e007 = true;
        if (u.eql(x.code, "E045")) e045 = true;
    }
    try T.expect(e007 and e045);
    _ = f2;
}
