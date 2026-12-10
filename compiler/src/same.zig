//! "Is this change essentially the same?" (SPEC.md 8.2): the cheapest checks
//! that let yumc skip the AI for a changed function.
//!
//! A function's canonical text is compared with the text it had when its code
//! was last generated (not the last build, so small edits can't pile up into a
//! real change unnoticed). The verdict:
//!
//!   same     code structure identical, prose differs only in case, punctuation,
//!            plurals, filler or obvious typos; or only expression laws changed
//!            (yumc writes those tests itself). Keep the generated code.
//!   unsure   code structure identical, but some prose was reworded. A tiny
//!            triage call to a cheap model decides (see gen.zig).
//!   changed  anything else: regenerate.
const std = @import("std");
const u = @import("util.zig");

pub const Verdict = enum { same, unsure, changed };

/// One reworded prose line, for the triage prompt.
pub const Pair = struct { old: []const u8, new: []const u8 };

pub const Result = struct {
    verdict: Verdict,
    pairs: []const Pair = &.{},
};

/// Compare canonical function texts (canon.fnText, not numbered).
pub fn compare(old: []const u8, new: []const u8) Result {
    if (u.eql(old, new)) return .{ .verdict = .same };
    const a = significant(old);
    const b = significant(new);
    if (a.len != b.len) return .{ .verdict = .changed };
    var pairs: std.ArrayList(Pair) = .empty;
    for (a, b) |la, lb| {
        if (u.eql(la, lb)) continue;
        const pa = split(la);
        const pb = split(lb);
        // the code part (block depths, keywords, calls, `~ key:`) must be identical
        if (!u.eql(pa.code, pb.code) or !u.eql(pa.tail, pb.tail)) return .{ .verdict = .changed };
        if (pa.prose.len == 0 and pb.prose.len == 0) return .{ .verdict = .changed };
        if (cosmetic(pa.prose, pb.prose)) continue;
        u.append(Pair, &pairs, .{ .old = u.trim(la), .new = u.trim(lb) });
    }
    if (pairs.items.len == 0) return .{ .verdict = .same };
    return .{ .verdict = .unsure, .pairs = pairs.items };
}

/// Lines that matter to the generated code. Expression laws are dropped: yumc
/// turns them into tests itself, so changing one never needs the AI.
fn significant(text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (u.splitLines(text)) |line| {
        const t = u.trim(line);
        if (t.len == 0) continue;
        if (u.startsWith(t, "law ") and !u.startsWith(t, "law |")) continue;
        u.append([]const u8, &out, line);
    }
    return out.items;
}

const Parts = struct { code: []const u8, prose: []const u8, tail: []const u8 };

/// Split a canonical line into its code prefix, its prose and a trailing ` {`.
fn split(line: []const u8) Parts {
    var body = line;
    var tail: []const u8 = "";
    // a block opener ends in ` {N` (N = the depth yumc numbered it with)
    var k = body.len;
    while (k > 0 and std.ascii.isDigit(body[k - 1])) k -= 1;
    if (k < body.len and k >= 2 and body[k - 1] == '{' and body[k - 2] == ' ') {
        tail = body[k - 2 ..];
        body = body[0 .. k - 2];
    }
    const t = u.trim(body);
    // `§ text`: the whole note is prose
    if (u.startsWith(t, "§ ")) {
        const at = std.mem.indexOf(u8, body, "§ ").? + 3;
        return .{ .code = body[0..at], .prose = body[at..], .tail = tail };
    }
    // `~ key: value`: the value is the vibe, written in prose
    if (u.startsWith(t, "~ ")) {
        if (std.mem.indexOfScalar(u8, body, ':')) |c| return .{ .code = body[0 .. c + 1], .prose = body[c + 1 ..], .tail = tail };
    }
    // `| text`, `if | text`, `} else if | text`, `} unless | text`, `law | text`,
    // `int x | text` (but not the `||` operator)
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, body, from, "| ")) |bar| {
        from = bar + 1;
        if (bar > 0 and body[bar - 1] == '|') continue;
        if (inString(body, bar)) continue;
        return .{ .code = body[0 .. bar + 2], .prose = body[bar + 2 ..], .tail = tail };
    }
    return .{ .code = body, .prose = "", .tail = tail };
}

fn inString(s: []const u8, at: usize) bool {
    var in_str = false;
    var i: usize = 0;
    while (i < at) : (i += 1) {
        if (in_str and s[i] == '\\') {
            i += 1;
        } else if (s[i] == '"') in_str = !in_str;
    }
    return in_str;
}

// ---- prose normalisation -------------------------------------------------------

/// Words that never change what code does when added or removed.
const noise = [_][]const u8{
    "a",    "an",   "the",    "please", "just",   "simply",  "basically", "really",
    "very", "kind", "sort",   "of",     "some",   "then",    "now",       "also",
    "that", "you",  "we",     "i",      "to",     "be",      "is",        "are",
    "it",   "its",  "this",   "so",     "do",     "does",    "go",        "ahead",
    "make", "sure", "quite",
};

/// Words that are never typos of each other or noise, whatever their spelling.
fn isNumberish(w: []const u8) bool {
    for (w) |ch| if (std.ascii.isDigit(ch)) return true;
    return false;
}

fn words(text: []const u8) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: u.Str = .empty;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        const ch: u8 = if (i < text.len) text[i] else ' ';
        // backticked names and numbers are kept whole and exact
        if (ch == '`') {
            const end = std.mem.indexOfScalarPos(u8, text, i + 1, '`') orelse text.len;
            flush(&out, &cur);
            u.append([]const u8, &out, text[i..@min(end + 1, text.len)]);
            i = end;
            continue;
        }
        const decimal_point = ch == '.' and cur.items.len > 0 and i + 1 < text.len and std.ascii.isDigit(text[i + 1]);
        if (std.ascii.isAlphanumeric(ch) or ch == '_' or decimal_point or ch >= 0x80) {
            cur.append(u.gpa, std.ascii.toLower(ch)) catch u.oom();
        } else {
            flush(&out, &cur);
        }
    }
    return out.items;
}

fn flush(out: *std.ArrayList([]const u8), cur: *u.Str) void {
    if (cur.items.len == 0) return;
    var w: []const u8 = u.dupe(cur.items);
    cur.clearRetainingCapacity();
    for (noise) |n| if (u.eql(w, n)) return;
    // crude singular: enemies -> enemi, enemy -> enemi; walls -> wall
    if (!isNumberish(w)) {
        if (std.mem.endsWith(u8, w, "ies") and w.len > 4) {
            w = u.fmt("{s}i", .{w[0 .. w.len - 3]});
        } else if (std.mem.endsWith(u8, w, "y") and w.len > 3) {
            w = u.fmt("{s}i", .{w[0 .. w.len - 1]});
        } else if (std.mem.endsWith(u8, w, "es") and w.len > 4 and (std.mem.endsWith(u8, w, "shes") or std.mem.endsWith(u8, w, "ches") or std.mem.endsWith(u8, w, "xes") or std.mem.endsWith(u8, w, "sses"))) {
            w = w[0 .. w.len - 2];
        } else if (w[w.len - 1] == 's' and w.len > 3 and w[w.len - 2] != 's') {
            w = w[0 .. w.len - 1];
        }
    }
    u.append([]const u8, out, w);
}

/// True if two prose texts say the same thing up to cosmetics.
pub fn cosmetic(a: []const u8, b: []const u8) bool {
    const wa = words(a);
    const wb = words(b);
    if (wa.len != wb.len) return false;
    for (wa, wb) |x, y| {
        if (u.eql(x, y)) continue;
        if (!typo(x, y)) return false;
    }
    return true;
}

/// A typo fix: one inserted, deleted or swapped letter in a word of 4+ letters,
/// or one replaced letter in a word of 7+ letters. Numbers and backticked names
/// must match exactly. Deliberately conservative: "fast" vs "last" is not a typo.
fn typo(a: []const u8, b: []const u8) bool {
    if (isNumberish(a) or isNumberish(b)) return false;
    if ((a.len > 0 and a[0] == '`') or (b.len > 0 and b[0] == '`')) return false;
    const short = @min(a.len, b.len);
    const long = @max(a.len, b.len);
    if (long - short > 1) return false;
    if (a.len == b.len) {
        // one transposition of neighbours
        var diff: [3]usize = undefined;
        var n: usize = 0;
        for (a, b, 0..) |x, y, i| if (x != y) {
            if (n == 3) return false;
            diff[n] = i;
            n += 1;
        };
        if (n == 2 and diff[1] == diff[0] + 1 and a[diff[0]] == b[diff[1]] and a[diff[1]] == b[diff[0]]) return short >= 4;
        if (n == 1) return short >= 7;
        return false;
    }
    // one insertion/deletion
    if (short < 4) return false;
    const s = if (a.len < b.len) a else b;
    const l = if (a.len < b.len) b else a;
    var i: usize = 0;
    while (i < s.len and s[i] == l[i]) i += 1;
    return std.mem.eql(u8, s[i..], l[i + 1 ..]);
}

test "essentially the same" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    try T.expect(cosmetic("make the player", "Make player."));
    try T.expect(cosmetic("spawn enemies", "spawn enemy"));
    try T.expect(cosmetic("fight the enemis", "fight enemies"));
    try T.expect(cosmetic("palyer jumps", "player jumps"));
    try T.expect(!cosmetic("spawn 3 enemies", "spawn 5 enemies"));
    try T.expect(!cosmetic("move fast", "move last"));
    try T.expect(!cosmetic("make terrain", "make lava terrain"));
    try T.expect(!cosmetic("print `name`", "print `game`"));
    try T.expect(!cosmetic("player can jump", "player can't jump"));

    const old = "game() {1\n~ style: 3D\n| make player\n§ keep it short\nlaw add(1, 2) == 3\n}1\n";
    try T.expectEqual(Verdict.same, compare(old, "game() {1\n~ style: 3d\n| Make the player.\n§ Keep it short!\nlaw add(2, 1) == 3\n}1\n").verdict);
    try T.expectEqual(Verdict.unsure, compare(old, "game() {1\n~ style: 3D\n| create the hero\n§ keep it short\nlaw add(1, 2) == 3\n}1\n").verdict);
    try T.expectEqual(Verdict.unsure, compare(old, "game() {1\n~ style: 3D\n| make player\n§ keep it long\nlaw add(1, 2) == 3\n}1\n").verdict);
    try T.expectEqual(Verdict.changed, compare(old, "game() {1\n~ style: 3D\n| make player\n| make terrain\n}1\n").verdict);
    try T.expectEqual(Verdict.changed, compare(old, "game(int x) {1\n~ style: 3D\n| make player\n}1\n").verdict);
    try T.expectEqual(Verdict.unsure, compare(old, "game() {1\n~ style: 2D pixel art\n| make player\n§ keep it short\nlaw add(1, 2) == 3\n}1\n").verdict);
}
