//! Objects that free themselves (SPEC.md section 4.3b).
//!
//! A local that holds a new object (`node := Node{ ... };`) is freed where its
//! block ends, unless the object escapes: it is returned, stored (in a field,
//! a list, another variable, a literal), handed to a function that keeps it,
//! mentioned in prose or `explicit` code (what the AI writes might keep it),
//! or freed by hand (`free`/`destroy`). This pass runs on the checked program
//! before it is compiled, and writes `defer free node;` after such a local,
//! so both backends free it the way they free any `defer free`.
//!
//! Only the object itself is freed (`free`, not `destroy`): an object it
//! refers to may still be in use elsewhere. Whether a function keeps a
//! parameter is worked out from its body, through the calls it makes.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const State = enum { unknown, working, keeps, lets_go };

const Pass = struct {
    file: ast.File,
    /// Per function and parameter: does the function keep what it is given?
    memo: std.StringHashMap(State),

    fn key(f: *const ast.Fn, i: usize) []const u8 {
        return u.fmt("{s}#{d}", .{ f.name, i });
    }

    /// Does `f` keep its parameter `i` (store it, return it, pass it on to
    /// something that keeps it)? While this is being worked out (recursion)
    /// the answer is yes, to be safe.
    fn keepsParam(p: *Pass, f: *const ast.Fn, i: usize) bool {
        if (f.is_extern or i >= f.params.len) return true;
        const k = key(f, i);
        switch (p.memo.get(k) orelse .unknown) {
            .keeps, .working => return true,
            .lets_go => return false,
            .unknown => {},
        }
        p.memo.put(k, .working) catch u.oom();
        const kept = p.block(f.body, f.params[i].name);
        p.memo.put(k, if (kept) .keeps else .lets_go) catch u.oom();
        return kept;
    }

    /// Does `name` escape anywhere in these statements?
    fn block(p: *Pass, stmts: []const ast.Stmt, name: []const u8) bool {
        for (stmts) |s| if (p.stmt(s, name)) return true;
        return false;
    }

    fn cond(p: *Pass, c: ast.Cond, name: []const u8) bool {
        return switch (c) {
            .expr => |e| p.expr(e, name),
            .prose => |t| hasWord(t, name),
        };
    }

    fn stmt(p: *Pass, s: ast.Stmt, name: []const u8) bool {
        return switch (s) {
            .@"while" => |w| (w.bind != null and p.cond(w.cond, name)) or p.cond(w.cond, name) or p.block(w.body, name),
            .@"for" => |f| p.expr(f.iter, name) or (f.range_end != null and p.expr(f.range_end.?, name)) or p.block(f.body, name),
            .@"break", .@"continue", .attr => false,
            // prose and raw code: what is written there might keep it
            .intent => |it| hasWord(it.text, name) or p.block(it.children, name),
            .hint => |h| hasWord(h.text, name),
            .explicit => |x| hasWord(x.raw, name),
            .law => |l| if (l.expr) |e| p.expr(e, name) or (l.given != null and p.expr(l.given.?, name)) else hasWord(l.text, name),
            .ret => |r| r.value != null and p.expr(r.value.?, name),
            .call => |c| p.call(c, name),
            .@"defer" => |d| p.block(d.body, name),
            .bind => |b| !b.zero and p.expr(b.value, name),
            .@"if" => |f| p.cond(f.cond, name) or (f.unless != null and p.cond(f.unless.?, name)) or p.block(f.then, name) or (f.else_body != null and p.block(f.else_body.?, name)),
            .assign => |a| blk: {
                // `name = other` replaces the object: what it held is no longer known
                if (a.target.kind == .ident and u.eql(a.target.text, name)) break :blk true;
                break :blk p.place(a.target, name) or p.expr(a.value, name);
            },
            .match => |m| blk: {
                if (p.expr(m.value, name)) break :blk true;
                for (m.cases) |c| if (p.block(c.body, name)) break :blk true;
                break :blk false;
            },
        };
    }

    /// A place that is assigned (`name.count = 3`): changing a field of the object is fine.
    fn place(p: *Pass, e: ast.Expr, name: []const u8) bool {
        return switch (e.kind) {
            .ident => false,
            .field => p.place(e.lhs.?.*, name),
            .index => p.place(e.lhs.?.*, name) or p.expr(e.rhs.?.*, name),
            else => p.expr(e, name),
        };
    }

    /// Does the object `name` escape in `e`? Reading its fields, calling it,
    /// or comparing it doesn't let it go anywhere; any other use of it as a
    /// value does.
    fn expr(p: *Pass, e: ast.Expr, name: []const u8) bool {
        return switch (e.kind) {
            .ident => u.eql(e.text, name),
            .field => if (e.lhs.?.kind == .ident and u.eql(e.lhs.?.text, name)) false else p.expr(e.lhs.?.*, name),
            .index => p.expr(e.lhs.?.*, name) or p.expr(e.rhs.?.*, name),
            .unary => p.expr(e.lhs.?.*, name),
            .binary => blk: {
                if (u.eql(e.op, "==") or u.eql(e.op, "!=")) {
                    break :blk p.compared(e.lhs.?.*, name) or p.compared(e.rhs.?.*, name);
                }
                break :blk p.expr(e.lhs.?.*, name) or p.expr(e.rhs.?.*, name);
            },
            .call => p.call(e.call.?.*, name),
            .struct_lit => for (e.fields) |fi| {
                if (p.expr(fi.value, name)) break true;
            } else false,
            .list => for (e.items) |it| {
                if (p.expr(it, name)) break true;
            } else false,
            .string, .int, .float, .boolean, .null_lit => false,
        };
    }

    fn compared(p: *Pass, e: ast.Expr, name: []const u8) bool {
        if (e.kind == .ident and u.eql(e.text, name)) return false;
        return p.expr(e, name);
    }

    fn call(p: *Pass, c: ast.Call, name: []const u8) bool {
        // `obj.method(...)` as written (the checker usually made it `Class_method(obj, ...)`)
        if (c.recv) |rv| {
            if (rv.kind == .ident and u.eql(rv.text, name)) {
                const dot = std.mem.lastIndexOfScalar(u8, c.name, '.') orelse return true;
                const m = c.name[dot + 1 ..];
                var found = false;
                for (p.file.fns) |*f| if (f.method) |fm| if (u.eql(fm, m)) {
                    found = true;
                    if (p.keepsParam(f, 0)) return true;
                };
                if (!found) return true;
            } else if (p.expr(rv.*, name)) return true;
        }
        const callee = p.file.findFn(c.name);
        for (c.args, 0..) |a, i| {
            if (a.kind == .ident and u.eql(a.text, name)) {
                // freed by hand, or given to a builtin: the program manages it itself
                const f = callee orelse return true;
                const at = if (c.recv != null and f.method != null) i + 1 else i;
                if (p.keepsParam(f, at)) return true;
            } else if (p.expr(a, name)) return true;
        }
        return false;
    }
};

fn hasWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        if ((at == 0 or !u.isIdentChar(text[at - 1])) and (end >= text.len or !u.isIdentChar(text[end]))) return true;
        from = at + 1;
    }
    return false;
}

/// A local that holds a new object: `name := Node{ ... }` (or `Node name = Node{ ... }`).
fn newObject(b: ast.Bind) bool {
    if (b.isDiscard() or b.zero or b.value.kind != .struct_lit) return false;
    return ast.isClass(b.value.op);
}

/// Add `defer free name;` after each local of these statements that holds a
/// new object that never escapes, here and in every block inside.
fn rewrite(p: *Pass, stmts: []const ast.Stmt) []const ast.Stmt {
    var out: std.ArrayList(ast.Stmt) = .empty;
    for (stmts, 0..) |s, i| {
        var cs = s;
        switch (cs) {
            .@"while" => |*w| w.body = rewrite(p, w.body),
            .@"for" => |*f| f.body = rewrite(p, f.body),
            .intent => |*it| it.children = rewrite(p, it.children),
            .@"defer" => |*d| d.body = rewrite(p, d.body),
            .@"if" => |*f| {
                f.then = rewrite(p, f.then);
                if (f.else_body) |eb| f.else_body = rewrite(p, eb);
            },
            .match => |*m| {
                const cases = u.gpa.dupe(ast.Case, m.cases) catch u.oom();
                for (cases) |*c| c.body = rewrite(p, c.body);
                m.cases = cases;
            },
            else => {},
        }
        u.append(ast.Stmt, &out, cs);
        if (s == .bind and newObject(s.bind) and !p.block(stmts[i + 1 ..], s.bind.name)) {
            const b = s.bind;
            const args = u.gpa.alloc(ast.Expr, 1) catch u.oom();
            args[0] = .{ .kind = .ident, .text = b.name };
            const body = u.gpa.alloc(ast.Stmt, 1) catch u.oom();
            body[0] = .{ .call = .{ .name = "free", .args = args, .line = b.line, .col = b.col } };
            u.append(ast.Stmt, &out, .{ .@"defer" = .{ .body = body, .line = b.line, .col = b.col, .auto = true } });
        }
    }
    return out.items;
}

/// Free the objects that never leave their block (see the top of this file).
pub fn apply(file: ast.File) void {
    var p: Pass = .{ .file = file, .memo = std.StringHashMap(State).init(u.gpa) };
    for (file.fns) |*f| {
        if (f.is_extern) continue;
        f.body = @constCast(rewrite(&p, f.body));
    }
}

test "objects that never leave their block are freed there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    defer ast.class_names = &.{};
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    const src =
        \\class Node {
        \\    int value
        \\    [Node] kids
        \\    add(Node kid) {
        \\        append(kids, kid);
        \\    }
        \\    int get() {
        \\        value;
        \\    }
        \\}
        \\Node make() {
        \\    n := Node{ value: 1 };
        \\    n;
        \\}
        \\main {
        \\    root := Node{ value: 1 };
        \\    kid := Node{ value: 2 };
        \\    root.add(kid);
        \\    print(root.get());
        \\    m := make();
        \\    print(m.value);
        \\}
        \\
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    check.check(file, .{}, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    apply(file);
    const main_body = file.findFn("main").?.body;
    // root is freed; kid was given to `add`, which keeps it
    try T.expect(main_body[1] == .@"defer");
    try T.expect(main_body[2] == .bind and u.eql(main_body[2].bind.name, "kid"));
    try T.expect(main_body[3] != .@"defer");
    // make() returns its object: not freed there
    const make_body = file.findFn("make").?.body;
    try T.expect(make_body[1] != .@"defer");
}
