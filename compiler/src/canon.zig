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
    u.putf(&s, "fn {s}(", .{f.name});
    for (f.params, 0..) |prm, i| {
        if (i > 0) u.put(&s, ", ");
        u.putf(&s, "{s}: {s}", .{ prm.name, prm.ty });
    }
    u.put(&s, ")");
    if (f.ret_type) |t| u.putf(&s, " -> {s}", .{t});
    return s.items;
}

pub const Printer = struct {
    out: u.Str = .empty,
    filler: []const []const u8,
    /// Prefix each line with its source line number (`L12`), for the AI prompt.
    numbered: bool,

    fn lineStart(pr: *Printer, line: u32, depth: usize) void {
        if (pr.numbered) {
            if (line > 0) u.putf(&pr.out, "L{d: <4}", .{line}) else u.put(&pr.out, "     ");
        }
        for (0..depth) |_| u.put(&pr.out, "    ");
    }

    pub fn fnDecl(pr: *Printer, f: ast.Fn) void {
        pr.lineStart(f.line, 0);
        u.putf(&pr.out, "{s} {{\n", .{signature(f)});
        pr.block(f.body, 1);
        pr.lineStart(0, 0);
        u.put(&pr.out, "}\n");
    }

    pub fn let(pr: *Printer, l: ast.Let) void {
        pr.lineStart(l.line, 0);
        u.putf(&pr.out, "let {s}: {s}", .{ l.name, l.ty });
        if (l.value) |v| u.putf(&pr.out, " = {s}", .{v.text});
        if (l.desc) |d| u.putf(&pr.out, " | {s}", .{stripFiller(d, pr.filler)});
        u.put(&pr.out, "\n");
    }

    pub fn attr(pr: *Printer, a: ast.Attr, depth: usize) void {
        pr.lineStart(a.line, depth);
        u.putf(&pr.out, "~ {s}: {s}\n", .{ a.key, a.value });
    }

    fn block(pr: *Printer, stmts: []const ast.Stmt, depth: usize) void {
        for (stmts) |s| pr.stmt(s, depth);
    }

    fn ifStmt(pr: *Printer, f: ast.If, depth: usize, start_line: bool) void {
        if (start_line) pr.lineStart(f.line, depth);
        switch (f.cond) {
            .expr => |e| u.putf(&pr.out, "if {s} {{\n", .{e.text}),
            .prose => |t| u.putf(&pr.out, "if | {s} {{\n", .{stripFiller(t, pr.filler)}),
        }
        pr.block(f.then, depth + 1);
        if (f.else_body) |eb| {
            if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) {
                pr.lineStart(eb[0].@"if".line, depth);
                u.put(&pr.out, "} else ");
                pr.ifStmt(eb[0].@"if", depth, false);
                return;
            }
            pr.lineStart(0, depth);
            u.put(&pr.out, "} else {\n");
            pr.block(eb, depth + 1);
        }
        pr.lineStart(0, depth);
        u.put(&pr.out, "}\n");
    }

    fn stmt(pr: *Printer, s: ast.Stmt, depth: usize) void {
        switch (s) {
            .intent => |it| {
                pr.lineStart(it.line, depth);
                u.putf(&pr.out, "| {s}", .{stripFiller(it.text, pr.filler)});
                if (it.has_block) {
                    u.put(&pr.out, " {\n");
                    pr.block(it.children, depth + 1);
                    pr.lineStart(0, depth);
                    u.put(&pr.out, "}");
                }
                u.put(&pr.out, "\n");
            },
            .explicit => |e| {
                pr.lineStart(e.line, depth);
                if (e.lang) |l| u.putf(&pr.out, "explicit {s} {{", .{l}) else u.put(&pr.out, "explicit {");
                u.putf(&pr.out, "{s}}}\n", .{e.raw});
            },
            .ret => |r| {
                pr.lineStart(r.line, depth);
                if (r.value) |v| u.putf(&pr.out, "< {s}\n", .{v.text}) else u.put(&pr.out, "<\n");
            },
            .call => |c| {
                pr.lineStart(c.line, depth);
                u.put(&pr.out, c.name);
                u.put(&pr.out, "(");
                for (c.args, 0..) |a, i| {
                    if (i > 0) u.put(&pr.out, ", ");
                    u.put(&pr.out, a.text);
                }
                u.put(&pr.out, ")\n");
            },
            .attr => |a| pr.attr(a, depth),
            .law => |l| {
                pr.lineStart(l.line, depth);
                u.putf(&pr.out, "law {s}\n", .{l.text});
            },
            .@"if" => |f| pr.ifStmt(f, depth, true),
            .bind => |b| {
                pr.lineStart(b.line, depth);
                if (b.mutable) u.put(&pr.out, "var ");
                if (b.ty) |t| u.putf(&pr.out, "{s}: {s} = {s}\n", .{ b.name, t, b.value.text }) else u.putf(&pr.out, "{s} = {s}\n", .{ b.name, b.value.text });
            },
            .@"while" => |w| {
                pr.lineStart(w.line, depth);
                switch (w.cond) {
                    .expr => |e| u.putf(&pr.out, "while {s} {{\n", .{e.text}),
                    .prose => |t| u.putf(&pr.out, "while | {s} {{\n", .{stripFiller(t, pr.filler)}),
                }
                pr.block(w.body, depth + 1);
                pr.lineStart(0, depth);
                u.put(&pr.out, "}\n");
            },
            .@"for" => |f| {
                pr.lineStart(f.line, depth);
                if (f.range_end) |e| u.putf(&pr.out, "for {s} in {s}..{s} {{\n", .{ f.name, f.iter.text, e.text }) else u.putf(&pr.out, "for {s} in {s} {{\n", .{ f.name, f.iter.text });
                pr.block(f.body, depth + 1);
                pr.lineStart(0, depth);
                u.put(&pr.out, "}\n");
            },
            .@"break" => |j| {
                pr.lineStart(j.line, depth);
                u.put(&pr.out, "break\n");
            },
            .@"continue" => |j| {
                pr.lineStart(j.line, depth);
                u.put(&pr.out, "continue\n");
            },
            .assign => |a| {
                pr.lineStart(a.line, depth);
                u.putf(&pr.out, "{s} {s} {s}\n", .{ a.target.text, a.op, a.value.text });
            },
            .match => |m| {
                pr.lineStart(m.line, depth);
                u.putf(&pr.out, "match {s} {{\n", .{m.value.text});
                for (m.cases) |cs| {
                    pr.lineStart(cs.line, depth + 1);
                    if (cs.bind) |b| u.putf(&pr.out, "{s}({s}) {{\n", .{ cs.name, b }) else u.putf(&pr.out, "{s} {{\n", .{cs.name});
                    pr.block(cs.body, depth + 2);
                    pr.lineStart(0, depth + 1);
                    u.put(&pr.out, "}\n");
                }
                pr.lineStart(0, depth);
                u.put(&pr.out, "}\n");
            },
        }
    }
};

pub fn typeText(t: ast.TypeDecl) []const u8 {
    var s: u.Str = .empty;
    u.putf(&s, "{s} {s} {{\n", .{ @tagName(t.kind), t.name });
    for (t.fields) |f| {
        u.putf(&s, "    {s}", .{f.name});
        if (f.ty) |ty| u.putf(&s, ": {s}", .{ty});
        if (f.default) |d| u.putf(&s, " = {s}", .{d.text});
        if (f.desc) |d| u.putf(&s, " | {s}", .{d});
        u.put(&s, "\n");
    }
    u.put(&s, "}\n");
    return s.items;
}

pub fn constText(k: ast.Const) []const u8 {
    return u.fmt("const {s}: {s} = {s}\n", .{ k.name, k.ty, k.value.text });
}

pub fn fnText(f: ast.Fn, filler: []const []const u8, numbered: bool) []const u8 {
    var pr: Printer = .{ .filler = filler, .numbered = numbered };
    pr.fnDecl(f);
    return pr.out.items;
}

/// The whole program in canonical form (lets, file attributes, functions).
pub fn fileText(file: ast.File, filler: []const []const u8, numbered: bool) []const u8 {
    var pr: Printer = .{ .filler = filler, .numbered = numbered };
    for (file.attrs) |a| pr.attr(a, 0);
    for (file.consts) |k| {
        pr.lineStart(k.line, 0);
        u.put(&pr.out, constText(k));
    }
    for (file.types) |t| {
        pr.lineStart(t.line, 0);
        u.put(&pr.out, typeText(t));
    }
    for (file.lets) |l| pr.let(l);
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
