//! Canonical form of Yum source (SPEC.md section 8, steps 2-3).
//! Comments are gone and filler words are stripped, so editing either one
//! does not change a function's hash and does not trigger regeneration.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const Config = @import("config.zig").Config;

pub const default_filler = [_][]const u8{
    "just",     "basically", "really", "actually", "simply", "very",  "please",
    "kind of",  "sort of",   "literally", "totally", "quite", "maybe",
};

pub const vague_words = [_][]const u8{ "stuff", "things", "somehow", "etc", "whatever", "something" };

pub const WordHit = struct { start: usize, len: usize, word: []const u8 };

fn lowerEql(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Find whole-word (or two-word) matches of `words` in `text`, skipping
/// anything inside backticks.
pub fn findWords(text: []const u8, words: []const []const u8) []WordHit {
    var hits: std.ArrayList(WordHit) = .empty;
    var i: usize = 0;
    var in_tick = false;
    while (i < text.len) {
        if (text[i] == '`') {
            in_tick = !in_tick;
            i += 1;
            continue;
        }
        if (in_tick or !std.ascii.isAlphabetic(text[i]) or (i > 0 and std.ascii.isAlphanumeric(text[i - 1]))) {
            i += 1;
            continue;
        }
        var matched = false;
        for (words) |w| {
            if (i + w.len > text.len) continue;
            if (!lowerEql(text[i .. i + w.len], w)) continue;
            if (i + w.len < text.len and std.ascii.isAlphanumeric(text[i + w.len])) continue;
            u.append(WordHit, &hits, .{ .start = i, .len = w.len, .word = w });
            i += w.len;
            matched = true;
            break;
        }
        if (!matched) {
            while (i < text.len and std.ascii.isAlphanumeric(text[i])) i += 1;
        }
    }
    return hits.toOwnedSlice(u.gpa) catch u.oom();
}

pub fn fillerList(cfg: Config) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (default_filler) |w| u.append([]const u8, &list, w);
    for (cfg.filler) |w| u.append([]const u8, &list, w);
    // longest first, so "kind of" wins over "kind"
    std.mem.sort([]const u8, list.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return a.len > b.len;
        }
    }.lt);
    return list.items;
}

/// Remove filler words and collapse runs of spaces.
pub fn stripFiller(text: []const u8, filler: []const []const u8) []const u8 {
    const hits = findWords(text, filler);
    var out: u.Str = .empty;
    var pos: usize = 0;
    for (hits) |h| {
        u.put(&out, text[pos..h.start]);
        pos = h.start + h.len;
    }
    u.put(&out, text[pos..]);
    // collapse whitespace
    var clean: u.Str = .empty;
    var last_space = true;
    for (out.items) |ch| {
        const sp = ch == ' ' or ch == '\t';
        if (sp and last_space) continue;
        clean.append(u.gpa, if (sp) ' ' else ch) catch u.oom();
        last_space = sp;
    }
    return u.trim(clean.items);
}

pub fn signature(f: ast.Fn) []const u8 {
    var s: u.Str = .empty;
    if (f.ret_type) |t| u.putf(&s, "{s} ", .{t});
    u.putf(&s, "{s}(", .{f.name});
    for (f.params, 0..) |prm, i| {
        if (i > 0) u.put(&s, ", ");
        u.putf(&s, "{s} {s}", .{ prm.ty, prm.name });
        // a plain parameter (and a method's `self`) adds nothing, so their hashes stay
        const is_self = i == 0 and f.method != null;
        if (prm.default) |dv| {
            u.putf(&s, " {s} {s}", .{ if (prm.is_const) "::" else ":=", dv.text });
        } else if (prm.is_const and !is_self) u.put(&s, "::");
    }
    u.put(&s, ")");
    return s.items;
}

fn condText(c: ast.Cond, filler: []const []const u8) []const u8 {
    return switch (c) {
        .expr => |e| e.text,
        .prose => |t| u.fmt("| {s}", .{stripFiller(t, filler)}),
    };
}

/// The canonical text of a program: what yumc hashes, compares and shows the
/// AI. It is the source made compact, because the AI doesn't need what only
/// helps a person: comments and filler words are gone, every statement is on
/// one line however many lines it took to write, there are no `;` and no
/// indentation. Blocks keep their braces, each numbered with its depth by
/// yumc (`{2` ... `}2`), so the AI never has to count braces.
pub const Printer = struct {
    out: u.Str = .empty,
    filler: []const []const u8,
    /// Mark each prose line with its source line number (`L12`), for the AI
    /// prompt. Code lines get no number: nothing refers to them.
    numbered: bool,

    /// The line number when `prose_line` is one (0 = a code line).
    fn lineStart(pr: *Printer, prose_line: u32) void {
        if (pr.numbered and prose_line > 0) u.putf(&pr.out, "L{d} ", .{prose_line});
    }

    /// `{N` that opens a block whose statements are at depth `n`.
    fn open(pr: *Printer, n: usize) void {
        u.putf(&pr.out, " {{{d}\n", .{n});
    }

    /// `}N` on a line of its own.
    fn close(pr: *Printer, n: usize) void {
        pr.lineStart(0);
        u.putf(&pr.out, "}}{d}\n", .{n});
    }

    pub fn fnDecl(pr: *Printer, f: ast.Fn) void {
        u.put(&pr.out, signature(f));
        pr.open(1);
        pr.block(f.body, 1);
        pr.close(1);
    }

    pub fn let(pr: *Printer, l: ast.Let) void {
        pr.lineStart(if (l.desc != null) l.line else 0);
        u.putf(&pr.out, "{s} {s}", .{ l.ty, l.name });
        if (l.value) |v| u.putf(&pr.out, " = {s}", .{v.text});
        if (l.desc) |d| u.putf(&pr.out, " | {s}", .{stripFiller(d, pr.filler)});
        u.put(&pr.out, "\n");
    }

    pub fn attr(pr: *Printer, a: ast.Attr) void {
        pr.lineStart(a.line);
        u.putf(&pr.out, "~ {s}: {s}\n", .{ a.key, a.value });
    }

    fn block(pr: *Printer, stmts: []const ast.Stmt, depth: usize) void {
        for (stmts) |s| pr.stmt(s, depth);
    }

    /// `if` at nesting depth `depth`; its blocks hold statements at `depth + 1`.
    /// `unless` belongs to the first `if` of a chain and ends the last block.
    fn ifStmt(pr: *Printer, f: ast.If, depth: usize, start_line: bool, unless: ?ast.Cond) void {
        const n = depth + 1;
        if (start_line) pr.lineStart(if (f.cond == .prose) f.line else 0);
        if (f.bind) |name| u.putf(&pr.out, "if {s} := {s}", .{ name, condText(f.cond, pr.filler) }) else u.putf(&pr.out, "if {s}", .{condText(f.cond, pr.filler)});
        pr.open(n);
        pr.block(f.then, n);
        if (f.else_body) |eb| {
            if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) {
                pr.lineStart(if (eb[0].@"if".cond == .prose) eb[0].@"if".line else 0);
                u.putf(&pr.out, "}}{d} else ", .{n});
                pr.ifStmt(eb[0].@"if", depth, false, unless);
                return;
            }
            pr.lineStart(0);
            u.putf(&pr.out, "}}{d} else", .{n});
            pr.open(n);
            pr.block(eb, n);
        }
        if (unless) |un| {
            pr.lineStart(if (un == .prose) f.line else 0);
            u.putf(&pr.out, "}}{d} unless {s}\n", .{ n, condText(un, pr.filler) });
        } else pr.close(n);
    }

    fn stmt(pr: *Printer, s: ast.Stmt, depth: usize) void {
        switch (s) {
            .@"defer" => |d| {
                if (d.auto) return;
                pr.lineStart(0);
                u.put(&pr.out, "defer");
                pr.open(depth + 1);
                pr.block(d.body, depth + 1);
                pr.close(depth + 1);
            },
            .intent => |it| {
                pr.lineStart(it.line);
                u.putf(&pr.out, "{s} {s}", .{ if (it.fill) "@" else "|", stripFiller(it.text, pr.filler) });
                if (it.has_block) {
                    pr.open(depth + 1);
                    pr.block(it.children, depth + 1);
                    pr.close(depth + 1);
                } else u.put(&pr.out, "\n");
            },
            .hint => |h| {
                pr.lineStart(0);
                u.putf(&pr.out, "§ {s}\n", .{stripFiller(h.text, pr.filler)});
            },
            .explicit => |e| {
                // raw code keeps its own braces, unnumbered: it is not Yum
                pr.lineStart(0);
                if (e.lang) |l| u.putf(&pr.out, "explicit {s} {{", .{l}) else u.put(&pr.out, "explicit {");
                u.putf(&pr.out, "{s}}}\n", .{e.raw});
            },
            .ret => |r| {
                pr.lineStart(0);
                // the AI reads the words: `<- v` is `return v`, `X` is `break`, `U` is `continue`
                if (r.value) |v| u.putf(&pr.out, "return {s}\n", .{v.text}) else u.put(&pr.out, "return\n");
            },
            .call => |c| {
                pr.lineStart(0);
                u.put(&pr.out, c.name);
                u.put(&pr.out, "(");
                for (c.args, 0..) |a, i| {
                    if (i > 0) u.put(&pr.out, ", ");
                    u.put(&pr.out, a.text);
                }
                u.put(&pr.out, ")\n");
            },
            .attr => |a| pr.attr(a),
            .law => |l| {
                pr.lineStart(if (l.expr == null) l.line else 0);
                u.putf(&pr.out, "law {s}\n", .{l.text});
            },
            .@"if" => |f| pr.ifStmt(f, depth, true, f.unless),
            .bind => |b| {
                pr.lineStart(0);
                if (b.ty) |t| u.putf(&pr.out, "{s} ", .{t});
                if (b.zero) {
                    // `Type name;`: starts at the zero value
                    u.putf(&pr.out, "{s}\n", .{b.name});
                } else {
                    const op = if (b.is_const) "::" else if (b.ty != null or b.isDiscard()) "=" else ":=";
                    u.putf(&pr.out, "{s} {s} {s}\n", .{ b.name, op, b.value.text });
                }
            },
            .@"while" => |w| {
                pr.lineStart(if (w.cond == .prose) w.line else 0);
                if (w.bind) |name| u.putf(&pr.out, "while {s} := {s}", .{ name, condText(w.cond, pr.filler) }) else u.putf(&pr.out, "while {s}", .{condText(w.cond, pr.filler)});
                pr.open(depth + 1);
                pr.block(w.body, depth + 1);
                pr.close(depth + 1);
            },
            .@"for" => |f| {
                pr.lineStart(0);
                if (f.range_end) |e| {
                    if (u.eql(f.name, "_") and u.eql(f.iter.text, "0")) {
                        u.putf(&pr.out, "for {s}", .{e.text});
                    } else u.putf(&pr.out, "for {s} in {s}..{s}", .{ f.name, f.iter.text, e.text });
                } else if (f.index) |ix| {
                    u.putf(&pr.out, "for {s}, {s} in {s}", .{ ix, f.name, f.iter.text });
                } else u.putf(&pr.out, "for {s} in {s}", .{ f.name, f.iter.text });
                pr.open(depth + 1);
                pr.block(f.body, depth + 1);
                pr.close(depth + 1);
            },
            .@"break" => {
                pr.lineStart(0);
                u.put(&pr.out, "break\n");
            },
            .@"continue" => {
                pr.lineStart(0);
                u.put(&pr.out, "continue\n");
            },
            .assign => |a| {
                pr.lineStart(0);
                u.putf(&pr.out, "{s} {s} {s}\n", .{ a.target.text, a.op, a.value.text });
            },
            .match => |m| {
                pr.lineStart(0);
                u.putf(&pr.out, "match {s}", .{m.value.text});
                pr.open(depth + 1);
                for (m.cases) |cs| {
                    pr.lineStart(0);
                    if (cs.bind) |b| u.putf(&pr.out, "{s}({s})", .{ cs.name, b }) else u.put(&pr.out, cs.name);
                    pr.open(depth + 2);
                    pr.block(cs.body, depth + 2);
                    pr.close(depth + 2);
                }
                pr.close(depth + 1);
            },
        }
    }
};

pub fn typeText(t: ast.TypeDecl) []const u8 {
    var s: u.Str = .empty;
    u.putf(&s, "{s} {s} {{1\n", .{ @tagName(t.kind), t.name });
    for (t.fields) |f| {
        if (f.ty) |ty| u.putf(&s, "{s} ", .{ty});
        u.put(&s, f.name);
        if (f.default) |d| u.putf(&s, " = {s}", .{d.text});
        if (f.desc) |d| u.putf(&s, " | {s}", .{d});
        u.put(&s, "\n");
    }
    u.put(&s, "}1\n");
    return s.items;
}

pub fn constText(k: ast.Const) []const u8 {
    return u.fmt("{s} {s} :: {s}\n", .{ k.ty, k.name, k.value.text });
}

pub fn fnText(f: ast.Fn, filler: []const []const u8, numbered: bool) []const u8 {
    var pr: Printer = .{ .filler = filler, .numbered = numbered };
    pr.fnDecl(f);
    return pr.out.items;
}

/// The whole program in canonical form (lets, file attributes, functions).
pub fn fileText(file: ast.File, filler: []const []const u8, numbered: bool) []const u8 {
    var pr: Printer = .{ .filler = filler, .numbered = numbered };
    for (file.attrs) |a| pr.attr(a);
    for (file.consts) |k| u.put(&pr.out, constText(k));
    for (file.types) |t| if (!t.anon) u.put(&pr.out, typeText(t));
    for (file.lets) |l| pr.let(l);
    for (file.fills) |f| u.putf(&pr.out, "@ {s}\n", .{stripFiller(f.text, filler)});
    if (file.attrs.len + file.lets.len + file.types.len + file.consts.len > 0) u.put(&pr.out, "\n");
    for (file.fns, 0..) |f, i| {
        if (i > 0) u.put(&pr.out, "\n");
        pr.fnDecl(f);
    }
    return pr.out.items;
}

/// Names of the functions `stmts` call directly (and laws mention), deduplicated.
pub fn collectCallees(stmts: []const ast.Stmt, out: *std.ArrayList([]const u8)) void {
    for (stmts) |s| switch (s) {
        .call => |c| collectCall(c, out),
        .bind => |b| collectExpr(b.value, out),
        .ret => |r| if (r.value) |v| collectExpr(v, out),
        .intent => |it| collectCallees(it.children, out),
        .@"defer" => |d| collectCallees(d.body, out),
        .law => |l| if (l.expr) |e| collectExpr(e, out),
        .assign => |a| {
            collectExpr(a.target, out);
            collectExpr(a.value, out);
        },
        .match => |m| {
            collectExpr(m.value, out);
            for (m.cases) |cs| collectCallees(cs.body, out);
        },
        .@"while" => |w| {
            if (w.cond == .expr) collectExpr(w.cond.expr, out);
            collectCallees(w.body, out);
        },
        .@"for" => |f| {
            collectExpr(f.iter, out);
            if (f.range_end) |e| collectExpr(e, out);
            collectCallees(f.body, out);
        },
        .@"if" => |f| {
            if (f.cond == .expr) collectExpr(f.cond.expr, out);
            collectCallees(f.then, out);
            if (f.else_body) |eb| collectCallees(eb, out);
            if (f.unless) |un| if (un == .expr) collectExpr(un.expr, out);
        },
        else => {},
    };
}

fn collectCall(c: ast.Call, out: *std.ArrayList([]const u8)) void {
    addUnique(out, c.name);
    for (c.args) |a| collectExpr(a, out);
}

fn collectExpr(e: ast.Expr, out: *std.ArrayList([]const u8)) void {
    if (e.call) |c| collectCall(c.*, out);
    if (e.lhs) |l| collectExpr(l.*, out);
    if (e.rhs) |r| collectExpr(r.*, out);
    for (e.fields) |f| collectExpr(f.value, out);
    for (e.items) |it| collectExpr(it, out);
}

fn addUnique(list: *std.ArrayList([]const u8), name: []const u8) void {
    for (list.items) |n| if (u.eql(n, name)) return;
    u.append([]const u8, list, name);
}

/// Hash that decides whether a function must be regenerated.
pub fn fnHash(file: ast.File, f: ast.Fn, cfg: Config, filler: []const []const u8) []const u8 {
    return u.hash(u.fmt("{s}\n{s}", .{ fnText(f, filler, false), ctxText(file, f, cfg) }));
}

/// Hash of everything outside a function that its code depends on.
pub fn ctxHash(file: ast.File, f: ast.Fn, cfg: Config) []const u8 {
    return u.hash(ctxText(file, f, cfg));
}

fn ctxText(file: ast.File, f: ast.Fn, cfg: Config) []const u8 {
    var s: u.Str = .empty;
    u.put(&s, "--attrs--\n");
    for (file.attrs) |a| u.putf(&s, "{s}: {s}\n", .{ a.key, a.value });
    u.put(&s, "--lets--\n");
    for (file.lets) |l| u.putf(&s, "{s}: {s} | {s}\n", .{ l.name, l.ty, l.desc orelse "" });
    // types and constants the function mentions (by name), with their dependencies
    if (file.types.len + file.consts.len > 0) {
        u.put(&s, "--types--\n");
        for (referencedTypes(file, fnText(f, &.{}, false))) |t| u.put(&s, typeText(t));
        for (file.consts) |k| if (mentionsWord(fnText(f, &.{}, false), k.name)) u.put(&s, constText(k));
    }
    u.put(&s, "--callees--\n");
    var callees: std.ArrayList([]const u8) = .empty;
    collectCallees(f.body, &callees);
    for (callees.items) |name| {
        if (file.findFn(name)) |cf| u.putf(&s, "{s}\n", .{signature(cf.*)});
    }
    u.putf(&s, "--target--\n{s}\n", .{cfg.target});
    for (cfg.deps) |d| u.putf(&s, "{s},", .{d});
    return s.items;
}

test "filler stripping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const f = [_][]const u8{ "kind of", "just", "really" };
    try std.testing.expectEqualStrings("make a big enemy", stripFiller("just make a really kind of big enemy", &f));
    try std.testing.expectEqualStrings("adjust `just` it", stripFiller("adjust `just` it", &f));
}

test "numbered blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const parser = @import("parser.zig");
    const src =
        \\main {
        \\    // gone
        \\    n := 3;
        \\    print(
        \\        n
        \\    );
        \\    for i in 0..n {
        \\        if i > 1 {
        \\            print(i);
        \\        } else if | it is late {
        \\            X
        \\        } else {
        \\            U
        \\        } unless | it is night
        \\    }
        \\    | loop for ever {
        \\        § be gentle
        \\        n++;
        \\    }
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try std.testing.expectEqual(@as(usize, 0), d.list.items.len);
    const want =
        \\main() {1
        \\n := 3
        \\print(n)
        \\for i in 0..n {2
        \\if i > 1 {3
        \\print(i)
        \\}3 else if | it is late {3
        \\break
        \\}3 else {3
        \\continue
        \\}3 unless | it is night
        \\}2
        \\| loop for ever {2
        \\§ be gentle
        \\n += 1
        \\}2
        \\}1
        \\
    ;
    try std.testing.expectEqualStrings(want, fnText(file.fns[0], &.{}, false));
}

pub fn mentionsWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        const left = at == 0 or !u.isIdentChar(text[at - 1]);
        const right = end >= text.len or !u.isIdentChar(text[end]);
        if (left and right) return true;
        from = at + 1;
    }
    return false;
}

/// Types named in `text`, plus the types their fields use, transitively.
pub fn referencedTypes(file: ast.File, text: []const u8) []const ast.TypeDecl {
    var out: std.ArrayList(ast.TypeDecl) = .empty;
    var seen = u.gpa.alloc(bool, file.types.len) catch u.oom();
    @memset(seen, false);
    var pending: std.ArrayList([]const u8) = .empty;
    u.append([]const u8, &pending, text);
    while (pending.items.len > 0) {
        const t = pending.pop().?;
        for (file.types, 0..) |td, i| {
            if (seen[i] or !mentionsWord(t, td.name)) continue;
            seen[i] = true;
            u.append(ast.TypeDecl, &out, td);
            u.append([]const u8, &pending, typeText(td));
        }
    }
    return out.items;
}
