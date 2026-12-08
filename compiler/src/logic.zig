//! Contradiction finding (SPEC.md 6.1), all deterministic and free.
//!
//! - Conditions: `x > 5 and x < 3` can never be true; `x > 5 or x <= 5` is
//!   always true; in `if x > 10 {} else if x > 20 {}` the second branch can
//!   never run. Done with intervals over comparisons against literals.
//! - Laws: `law f(x) > 5` and `law f(x) < 3` can't both hold.
//! - Prose: mutually exclusive terms in one scope (2D and 3D, fullscreen and
//!   windowed) and a statement next to its own negation ("play music" /
//!   "never play music").
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

// ---- intervals --------------------------------------------------------------------

pub const Interval = struct {
    lo: f64 = -std.math.inf(f64),
    lo_in: bool = false,
    hi: f64 = std.math.inf(f64),
    hi_in: bool = false,

    pub fn isEmpty(i: Interval) bool {
        if (i.lo > i.hi) return true;
        if (i.lo == i.hi) return !(i.lo_in and i.hi_in);
        return false;
    }

    fn meet(a: Interval, b: Interval) Interval {
        var r = a;
        if (b.lo > r.lo or (b.lo == r.lo and !b.lo_in)) {
            r.lo = b.lo;
            r.lo_in = b.lo_in;
        }
        if (b.hi < r.hi or (b.hi == r.hi and !b.hi_in)) {
            r.hi = b.hi;
            r.hi_in = b.hi_in;
        }
        return r;
    }

    /// a ⊆ b
    fn within(a: Interval, b: Interval) bool {
        if (a.isEmpty()) return true;
        const lo_ok = a.lo > b.lo or (a.lo == b.lo and (b.lo_in or !a.lo_in));
        const hi_ok = a.hi < b.hi or (a.hi == b.hi and (b.hi_in or !a.hi_in));
        return lo_ok and hi_ok;
    }

    pub fn describe(i: Interval) []const u8 {
        if (i.lo == i.hi) return u.fmt("== {d}", .{i.lo});
        if (std.math.isInf(i.lo)) return u.fmt("{s} {d}", .{ if (i.hi_in) "<=" else "<", i.hi });
        if (std.math.isInf(i.hi)) return u.fmt("{s} {d}", .{ if (i.lo_in) ">=" else ">", i.lo });
        return u.fmt("in {s}{d}, {d}{s}", .{ if (i.lo_in) "[" else "(", i.lo, i.hi, if (i.hi_in) "]" else ")" });
    }
};

/// A comparison of some expression (by its text) against a number.
pub const Atom = struct { key: []const u8, iv: Interval };

/// Tells whether an expression is an integer, so `x > 5 and x < 6` is empty.
pub const IsInt = *const fn (ctx: *anyopaque, e: ast.Expr) bool;

pub const Ctx = struct {
    ptr: *anyopaque,
    is_int: IsInt,
};

fn number(e: ast.Expr) ?f64 {
    switch (e.kind) {
        .int, .float => return std.fmt.parseFloat(f64, e.text) catch null,
        .unary => if (u.eql(e.op, "-")) {
            if (number(e.lhs.?.*)) |v| return -v;
        },
        else => {},
    }
    return null;
}

fn flip(op: []const u8) []const u8 {
    if (u.eql(op, "<")) return ">";
    if (u.eql(op, ">")) return "<";
    if (u.eql(op, "<=")) return ">=";
    if (u.eql(op, ">=")) return "<=";
    return op;
}

/// `expr op number` (either way round) as an interval for expr.
fn atom(ctx: Ctx, e: ast.Expr) ?Atom {
    if (e.kind != .binary) return null;
    var op = e.op;
    var subject = e.lhs.?.*;
    var c = number(e.rhs.?.*);
    if (c == null) {
        c = number(e.lhs.?.*);
        subject = e.rhs.?.*;
        op = flip(op);
    }
    const v = c orelse return null;
    if (number(subject) != null) return null;
    const int = ctx.is_int(ctx.ptr, subject) and v == @floor(v);
    var iv: Interval = .{};
    if (u.eql(op, "<")) {
        iv = if (int) .{ .hi = v - 1, .hi_in = true } else .{ .hi = v };
    } else if (u.eql(op, "<=")) {
        iv = .{ .hi = v, .hi_in = true };
    } else if (u.eql(op, ">")) {
        iv = if (int) .{ .lo = v + 1, .lo_in = true } else .{ .lo = v };
    } else if (u.eql(op, ">=")) {
        iv = .{ .lo = v, .lo_in = true };
    } else if (u.eql(op, "==")) {
        iv = .{ .lo = v, .lo_in = true, .hi = v, .hi_in = true };
    } else return null;
    return .{ .key = subject.text, .iv = iv };
}

/// The atoms of a pure `and` chain, or null if it contains anything else.
fn conjunction(ctx: Ctx, e: ast.Expr, out: *std.ArrayList(Atom)) bool {
    if (e.kind == .binary and u.eql(e.op, "and")) return conjunction(ctx, e.lhs.?.*, out) and conjunction(ctx, e.rhs.?.*, out);
    const a = atom(ctx, e) orelse return false;
    u.append(Atom, out, a);
    return true;
}

/// Meet atoms by key; the first key whose interval is empty, if any.
fn emptyKey(atoms: []const Atom) ?[]const u8 {
    for (atoms, 0..) |a, i| {
        var iv = a.iv;
        for (atoms[0..i]) |b| if (u.eql(a.key, b.key)) {
            iv = iv.meet(b.iv);
        };
        if (iv.isEmpty()) return a.key;
    }
    return null;
}

pub const Truth = enum { unknown, always_false, always_true };

/// Constant truth of a condition, where it can be decided.
pub fn truth(ctx: Ctx, e: ast.Expr) Truth {
    if (e.kind == .boolean) return if (u.eql(e.text, "true")) .always_true else .always_false;
    // two numbers: 1 > 2
    if (e.kind == .binary and number(e.lhs.?.*) != null and number(e.rhs.?.*) != null) {
        const a = number(e.lhs.?.*).?;
        const b = number(e.rhs.?.*).?;
        const op = e.op;
        const r = if (u.eql(op, "<")) a < b else if (u.eql(op, "<=")) a <= b else if (u.eql(op, ">")) a > b else if (u.eql(op, ">=")) a >= b else if (u.eql(op, "==")) a == b else if (u.eql(op, "!=")) a != b else return .unknown;
        return if (r) .always_true else .always_false;
    }
    var atoms: std.ArrayList(Atom) = .empty;
    if (conjunction(ctx, e, &atoms) and atoms.items.len > 1 and emptyKey(atoms.items) != null) return .always_false;
    // x > 5 or x <= 5: the two sides cover everything
    if (e.kind == .binary and u.eql(e.op, "or")) {
        const a = atom(ctx, e.lhs.?.*) orelse return .unknown;
        const b = atom(ctx, e.rhs.?.*) orelse return .unknown;
        if (u.eql(a.key, b.key) and covers(&.{ a.iv, b.iv }, .{}, ctx.is_int(ctx.ptr, e.lhs.?.*.lhs.?.*))) return .always_true;
    }
    return .unknown;
}

/// Do the intervals together cover `target`?
fn covers(ivs: []const Interval, target: Interval, int: bool) bool {
    // sweep from target.lo upwards
    var at = target.lo;
    var at_in = target.lo_in; // is `at` itself still uncovered?
    var progress = true;
    while (progress) {
        progress = false;
        for (ivs) |iv| {
            if (iv.isEmpty()) continue;
            // does iv start at or before `at` (allowing integer gaps of 0)?
            const starts = iv.lo < at or (iv.lo == at and (iv.lo_in or !at_in)) or
                (int and !std.math.isInf(at) and iv.lo_in and iv.lo == at + 1 and !at_in);
            const extends = iv.hi > at or (iv.hi == at and iv.hi_in and at_in);
            if (starts and extends) {
                at = iv.hi;
                at_in = !iv.hi_in;
                progress = true;
                if (at > target.hi or (at == target.hi and (!at_in or !target.hi_in))) return true;
                if (std.math.isInf(at) and at > 0) return true;
            }
        }
    }
    return false;
}

/// For an if / else-if chain on the same expression: the index of the first
/// branch that can never run because earlier branches already cover it.
pub fn deadBranch(ctx: Ctx, conds: []const ast.Expr) ?usize {
    var earlier: std.ArrayList(Interval) = .empty;
    var key: ?[]const u8 = null;
    var int = false;
    for (conds, 0..) |c, i| {
        const a = atom(ctx, c) orelse return null;
        if (key) |k| {
            if (!u.eql(k, a.key)) return null;
        } else {
            key = a.key;
            int = ctx.is_int(ctx.ptr, if (number(c.lhs.?.*) == null) c.lhs.?.* else c.rhs.?.*);
        }
        if (earlier.items.len > 0 and covers(earlier.items, a.iv, int)) return i;
        u.append(Interval, &earlier, a.iv);
    }
    return null;
}

/// Laws (without `given`) that can't all hold: returns two conflicting ones.
pub fn conflictingLaws(ctx: Ctx, laws: []const ast.Law) ?[2]ast.Law {
    var atoms: std.ArrayList(Atom) = .empty;
    var owners: std.ArrayList(ast.Law) = .empty;
    for (laws) |l| {
        if (l.given != null) continue;
        const e = l.expr orelse continue;
        var mine: std.ArrayList(Atom) = .empty;
        if (!conjunction(ctx, e, &mine)) continue;
        for (mine.items) |a| {
            for (atoms.items, owners.items) |b, owner| {
                if (u.eql(a.key, b.key) and a.iv.meet(b.iv).isEmpty() and owner.line != l.line) return .{ owner, l };
            }
        }
        for (mine.items) |a| {
            u.append(Atom, &atoms, a);
            u.append(ast.Law, &owners, l);
        }
    }
    return null;
}

// ---- prose ------------------------------------------------------------------------

/// Terms that exclude each other. Spaces and hyphens are interchangeable.
const exclusive = [_][]const []const u8{
    &.{ "2d", "3d" },
    &.{ "fullscreen", "windowed" },
    &.{ "singleplayer", "single player", "multiplayer" },
    &.{ "first person", "third person" },
    &.{ "top down", "side scrolling", "side scroller" },
    &.{ "turn based", "real time", "realtime" },
    &.{ "pixel art", "photorealistic" },
    &.{ "monochrome", "black and white", "colorful", "colourful", "full color" },
    &.{ "dark mode", "light mode" },
    &.{ "dark theme", "light theme" },
    &.{ "portrait", "landscape" },
    &.{ "offline", "online" },
    &.{ "ascending", "descending" },
    &.{ "synchronous", "asynchronous" },
    &.{ "mutable", "immutable" },
    &.{ "case sensitive", "case insensitive" },
    &.{ "silent", "loud" },
    &.{ "single threaded", "multithreaded", "multi threaded" },
};

/// Lowercase words, hyphens split, punctuation and backticks kept out.
fn norm(text: []const u8) []const u8 {
    var out: u.Str = .empty;
    var space = true;
    for (text) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '\'') {
            out.append(u.gpa, std.ascii.toLower(ch)) catch u.oom();
            space = false;
        } else if (!space) {
            out.append(u.gpa, ' ') catch u.oom();
            space = true;
        }
    }
    return u.trim(out.items);
}

fn hasPhrase(normed: []const u8, phrase: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, normed, from, phrase)) |at| {
        const end = at + phrase.len;
        const left_ok = at == 0 or normed[at - 1] == ' ';
        const right_ok = end == normed.len or normed[end] == ' ';
        if (left_ok and right_ok) return true;
        from = at + 1;
    }
    return false;
}

/// One piece of prose in a scope: a `|` line or a `~` value.
pub const Claim = struct {
    text: []const u8,
    line: u32,
    col: u32,
    /// Attribute key, for `~` claims; a deeper attribute with the same key overrides.
    attr_key: ?[]const u8 = null,
};

pub const ProseConflict = struct { a: Claim, b: Claim, why: []const u8 };

const negators = [_][]const u8{ "never ", "don't ", "dont ", "do not ", "no ", "not ", "without ", "avoid ", "disable " };
const prose_noise = [_][]const u8{ "the", "a", "an", "any", "ever", "always", "please", "also", "just" };

fn content(normed: []const u8) []const u8 {
    var out: u.Str = .empty;
    var it = std.mem.tokenizeScalar(u8, normed, ' ');
    while (it.next()) |w| {
        var skip = false;
        for (prose_noise) |n| if (u.eql(w, n)) {
            skip = true;
        };
        if (skip) continue;
        if (out.items.len > 0) u.put(&out, " ");
        u.put(&out, w);
    }
    return out.items;
}

/// Contradictions among the claims of one scope.
pub fn proseConflicts(claims: []const Claim) []const ProseConflict {
    var out: std.ArrayList(ProseConflict) = .empty;
    for (claims, 0..) |b, j| {
        const nb = norm(b.text);
        for (claims[0..j]) |a| {
            if (a.line == b.line) continue;
            if (a.attr_key != null and b.attr_key != null) continue; // attrs vs attrs: E017 / overrides
            const na = norm(a.text);
            // exclusive terms
            group: for (exclusive) |g| {
                for (g, 0..) |ta, ia| {
                    if (!hasPhrase(na, norm(ta))) continue;
                    for (g, 0..) |tb, ib| {
                        if (ia == ib or same(g, ia, ib)) continue;
                        if (hasPhrase(nb, norm(tb)) and !hasPhrase(nb, norm(ta)) and !hasPhrase(na, norm(tb))) {
                            u.append(ProseConflict, &out, .{ .a = a, .b = b, .why = u.fmt("`{s}` and `{s}` exclude each other", .{ ta, tb }) });
                            break :group;
                        }
                    }
                }
            }
            // "X" next to "never X"
            if (negationOf(na, nb) or negationOf(nb, na)) {
                u.append(ProseConflict, &out, .{ .a = a, .b = b, .why = "one says to do what the other forbids" });
            }
        }
    }
    return out.items;
}

/// Spelling variants inside a group ("single player" / "singleplayer") aren't conflicts.
fn same(g: []const []const u8, i: usize, j: usize) bool {
    const a = std.mem.replaceOwned(u8, u.gpa, norm(g[i]), " ", "") catch u.oom();
    const b = std.mem.replaceOwned(u8, u.gpa, norm(g[j]), " ", "") catch u.oom();
    return u.eql(a, b);
}

/// Is `neg` "never/don't/no ... " + exactly `pos`?
fn negationOf(neg: []const u8, pos: []const u8) bool {
    const p = content(pos);
    if (p.len == 0) return false;
    for (negators) |n| {
        if (!u.startsWith(neg, n)) continue;
        const rest = content(neg[n.len..]);
        if (u.eql(rest, p)) return true;
    }
    return false;
}

test "contradictions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const c = [_]Claim{
        .{ .text = "3D but like Diablo", .line = 1, .col = 1, .attr_key = "style" },
        .{ .text = "make a 2D map", .line = 2, .col = 1 },
        .{ .text = "play music", .line = 3, .col = 1 },
        .{ .text = "never play the music", .line = 4, .col = 1 },
        .{ .text = "switch between 2D and 3D", .line = 5, .col = 1 },
        .{ .text = "open in fullscreen", .line = 6, .col = 1 },
        .{ .text = "make player", .line = 7, .col = 1 },
    };
    const r = proseConflicts(&c);
    try T.expectEqual(@as(usize, 2), r.len);
    try T.expectEqual(@as(u32, 2), r[0].b.line);
    try T.expectEqual(@as(u32, 4), r[1].b.line);
    try T.expect(!negationOf("no enemies spawn", "enemies"));
    try T.expect(negationOf("don't show cursor", "show the cursor"));
}
