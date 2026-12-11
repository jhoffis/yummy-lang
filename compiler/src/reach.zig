//! Which functions the program can ever run (SPEC.md section 8.5).
//!
//! A function no one calls is reported (W120) and left out of the generated
//! code, so it costs neither tokens nor a place in the program. What counts
//! as a call: a call in code, and a function's name in prose or `explicit`
//! code (the AI or the raw code may call it). The roots are `main`, every
//! function of a library (`kind = lib`: they are its exports), functions
//! with laws (`yumc test` runs those) and `extern` declarations.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const Walk = struct {
    file: ast.File,
    live: []bool,
    queue: std.ArrayList(usize) = .empty,

    fn mark(w: *Walk, i: usize) void {
        if (w.live[i]) return;
        w.live[i] = true;
        u.append(usize, &w.queue, i);
    }

    fn name(w: *Walk, n: []const u8) void {
        for (w.file.fns, 0..) |f, i| if (u.eql(f.name, n)) w.mark(i);
    }

    /// Every function whose name (or, for a method, its own name) is a word of `text`.
    fn words(w: *Walk, text: []const u8) void {
        for (w.file.fns, 0..) |f, i| {
            if (w.live[i]) continue;
            if (hasWord(text, f.name) or (f.method != null and hasWord(text, f.method.?))) w.mark(i);
        }
    }

    fn expr(w: *Walk, e: ast.Expr) void {
        switch (e.kind) {
            .call => w.call(e.call.?.*),
            .struct_lit => for (e.fields) |fi| w.expr(fi.value),
            .list => for (e.items) |it| w.expr(it),
            .binary, .unary, .index, .field => {
                if (e.lhs) |l| w.expr(l.*);
                if (e.rhs) |r| w.expr(r.*);
            },
            .string, .int, .float, .boolean, .null_lit, .ident => {},
        }
    }

    fn call(w: *Walk, c: ast.Call) void {
        w.name(c.name);
        // `hero.heal(5)` before the checker turned it into `Hero_heal(hero, 5)`
        if (c.recv) |rv| {
            w.expr(rv.*);
            if (std.mem.lastIndexOfScalar(u8, c.name, '.')) |dot| w.method(c.name[dot + 1 ..]);
        }
        for (c.args) |a| w.expr(a);
    }

    fn method(w: *Walk, m: []const u8) void {
        for (w.file.fns, 0..) |f, i| if (f.method) |fm| if (u.eql(fm, m)) w.mark(i);
    }

    fn cond(w: *Walk, c: ast.Cond) void {
        switch (c) {
            .expr => |e| w.expr(e),
            .prose => |t| w.words(t),
        }
    }

    fn block(w: *Walk, stmts: []const ast.Stmt) void {
        for (stmts) |s| switch (s) {
            .@"while" => |x| {
                w.cond(x.cond);
                w.block(x.body);
            },
            .@"for" => |x| {
                w.expr(x.iter);
                if (x.range_end) |e| w.expr(e);
                w.block(x.body);
            },
            .@"break", .@"continue", .attr => {},
            .intent => |it| {
                w.words(it.text);
                w.block(it.children);
            },
            .hint => |h| w.words(h.text),
            .explicit => |x| w.words(x.raw),
            .ret => |r| if (r.value) |v| w.expr(v),
            .call => |c| w.call(c),
            .@"defer" => |d| w.block(d.body),
            .law => |l| if (l.expr) |e| {
                w.expr(e);
                if (l.given) |g| w.expr(g);
            } else w.words(l.text),
            .bind => |b| w.expr(b.value),
            .@"if" => |x| {
                w.cond(x.cond);
                if (x.unless) |c| w.cond(c);
                w.block(x.then);
                if (x.else_body) |eb| w.block(eb);
            },
            .assign => |a| {
                w.expr(a.target);
                w.expr(a.value);
            },
            .match => |m| {
                w.expr(m.value);
                for (m.cases) |c| w.block(c.body);
            },
        };
    }
};

fn hasLaw(stmts: []const ast.Stmt) bool {
    for (stmts) |s| switch (s) {
        .law => return true,
        .@"while" => |x| if (hasLaw(x.body)) return true,
        .@"for" => |x| if (hasLaw(x.body)) return true,
        .intent => |x| if (hasLaw(x.children)) return true,
        .@"if" => |x| if (hasLaw(x.then) or (x.else_body != null and hasLaw(x.else_body.?))) return true,
        else => {},
    };
    return false;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const before_ok = at == 0 or !u.isIdentChar(text[at - 1]);
        const end = at + word.len;
        const after_ok = end >= text.len or !u.isIdentChar(text[end]);
        if (before_ok and after_ok) return true;
        from = at + 1;
    }
    return false;
}

/// For each function of `file`: can the program ever run it? With `lib`,
/// every function is an export and so a root.
pub fn liveFns(file: ast.File, lib: bool) []bool {
    const live = u.gpa.alloc(bool, file.fns.len) catch u.oom();
    @memset(live, false);
    var w: Walk = .{ .file = file, .live = live };
    for (file.fns, 0..) |f, i| {
        if (lib or f.is_extern or u.eql(f.name, "main") or hasLaw(f.body)) w.mark(i);
    }
    while (w.queue.pop()) |i| w.block(file.fns[i].body);
    return live;
}

/// `file` with only the functions the program can run.
pub fn prune(file: ast.File, lib: bool) ast.File {
    const live = liveFns(file, lib);
    var fns: std.ArrayList(ast.Fn) = .empty;
    for (file.fns, 0..) |f, i| if (live[i]) u.append(ast.Fn, &fns, f);
    var out = file;
    out.fns = fns.items;
    return out;
}

test "reachable functions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const src =
        \\int used() {
        \\    <- 1;
        \\}
        \\int viaProse() {
        \\    <- 2;
        \\}
        \\int dead() {
        \\    <- deadToo();
        \\}
        \\int deadToo() {
        \\    <- 3;
        \\}
        \\int tested(int x) {
        \\    law tested(x) == x
        \\    <- x;
        \\}
        \\main {
        \\    print(used());
        \\    | print what viaProse gives
        \\}
        \\
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    const live = liveFns(file, false);
    try T.expect(live[0] and live[1] and !live[2] and !live[3] and live[4] and live[5]);
    // in a library every function is an export
    for (liveFns(file, true)) |l| try T.expect(l);
}
