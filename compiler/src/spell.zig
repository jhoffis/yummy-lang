//! W110: likely typos in prose (`|` lines, prose conditions and laws, `~`
//! values, `let` descriptions).
//!
//! No system dictionary is needed. A word is flagged only if it is unknown
//! AND one letter away from a known word, so names and jargon ("Diablo",
//! "voxel") stay quiet while "pritn", "enemis" and "terain" are caught.
//! Known words: the built-in list (words.txt), every identifier in the file,
//! the `words` key in .yumconfig, and inflections of all of these.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

const builtin_words = @embedFile("words.txt");

pub const Speller = struct {
    known: std.StringHashMap(void),
    /// Known words, for suggestions (the map's keys, plus nothing else).
    list: std.ArrayList([]const u8) = .empty,

    pub fn init(file: ast.File, extra: []const []const u8) Speller {
        var s: Speller = .{ .known = std.StringHashMap(void).init(u.gpa) };
        var it = std.mem.tokenizeAny(u8, builtin_words, " \t\r\n");
        while (it.next()) |w| s.add(w);
        for (extra) |w| s.add(w);
        for (file.fns) |f| {
            s.addIdent(f.name);
            for (f.params) |p| s.addIdent(p.name);
        }
        for (file.lets) |l| s.addIdent(l.name);
        return s;
    }

    fn add(s: *Speller, w: []const u8) void {
        const lower = std.ascii.allocLowerString(u.gpa, w) catch u.oom();
        const gop = s.known.getOrPut(lower) catch u.oom();
        if (!gop.found_existing) u.append([]const u8, &s.list, lower);
    }

    /// `greeting_count` makes `greeting` and `count` known too.
    fn addIdent(s: *Speller, name: []const u8) void {
        s.add(name);
        var parts = std.mem.tokenizeScalar(u8, name, '_');
        while (parts.next()) |part| if (part.len > 1) s.add(part);
    }

    fn has(s: *const Speller, w: []const u8) bool {
        return s.known.contains(w);
    }

    /// Known as written or as an inflection of a known word.
    pub fn isKnown(s: *const Speller, w: []const u8) bool {
        if (s.has(w)) return true;
        const suffixes = [_]struct { []const u8, []const u8 }{
            .{ "'s", "" },  .{ "s", "" },    .{ "es", "" },   .{ "ies", "y" }, .{ "ied", "y" }, .{ "ier", "y" },
            .{ "iest", "y" }, .{ "ily", "y" }, .{ "ed", "" },   .{ "ed", "e" },  .{ "d", "" },    .{ "ing", "" },
            .{ "ing", "e" }, .{ "er", "" },   .{ "er", "e" },  .{ "ers", "" },  .{ "est", "" },  .{ "ly", "" },
            .{ "ness", "" }, .{ "ful", "" },  .{ "less", "" }, .{ "able", "" }, .{ "able", "e" }, .{ "ment", "" },
            .{ "ion", "" },  .{ "ion", "e" }, .{ "al", "" },   .{ "y", "" },    .{ "y", "e" },   .{ "ish", "" },
            .{ "ize", "" },  .{ "ise", "" },  .{ "ity", "" },  .{ "ic", "" },
        };
        for (suffixes) |sf| {
            if (w.len <= sf[0].len + 1 or !std.mem.endsWith(u8, w, sf[0])) continue;
            const stem = w[0 .. w.len - sf[0].len];
            if (s.has(u.fmt("{s}{s}", .{ stem, sf[1] }))) return true;
            // running -> run, bigger -> big
            if (sf[1].len == 0 and stem.len > 2 and stem[stem.len - 1] == stem[stem.len - 2] and s.has(stem[0 .. stem.len - 1])) return true;
        }
        const prefixes = [_][]const u8{ "un", "re", "non", "pre", "over", "under", "sub", "super", "multi", "auto" };
        for (prefixes) |pf| {
            if (w.len > pf.len + 2 and u.startsWith(w, pf) and s.isKnown(w[pf.len..])) return true;
        }
        return false;
    }

    /// The known word `w` is most likely a misspelling of, or null.
    pub fn suggest(s: *const Speller, w: []const u8) ?[]const u8 {
        if (w.len < 4 or s.isKnown(w)) return null;
        var best: ?[]const u8 = null;
        for (s.list.items) |k| {
            if (k.len + 1 < w.len or k.len > w.len + 1) continue;
            if (!oneEdit(w, k)) continue;
            // prefer the candidate sharing the first letter
            if (best == null or (best.?[0] != w[0] and k[0] == w[0])) best = k;
        }
        if (best) |b| return b;
        // also try inflected forms: "enemis" -> "enemies" via "enemy"
        for (s.list.items) |k| {
            if (k.len < 3) continue;
            const forms = [_][]const u8{ pluralY(k), if (pluralY(k).len > 0) "" else u.fmt("{s}s", .{k}), u.fmt("{s}es", .{k}), u.fmt("{s}ed", .{k}), u.fmt("{s}ing", .{k}) };
            for (forms) |form| if (form.len > 0 and oneEdit(w, form)) return form;
        }
        return null;
    }
};

fn pluralY(k: []const u8) []const u8 {
    if (k[k.len - 1] != 'y') return "";
    return u.fmt("{s}ies", .{k[0 .. k.len - 1]});
}

/// One inserted, deleted, swapped (neighbours) or, in words of 5+ letters,
/// replaced letter.
pub fn oneEdit(a: []const u8, b: []const u8) bool {
    if (u.eql(a, b)) return false;
    if (a.len == b.len) {
        var first: ?usize = null;
        var count: usize = 0;
        for (a, b, 0..) |x, y, i| if (x != y) {
            count += 1;
            if (first == null) first = i;
        };
        if (count == 1) return a.len >= 5;
        const i = first.?;
        return count == 2 and i + 1 < a.len and a[i] == b[i + 1] and a[i + 1] == b[i];
    }
    const s = if (a.len < b.len) a else b;
    const l = if (a.len < b.len) b else a;
    if (l.len - s.len != 1) return false;
    var i: usize = 0;
    while (i < s.len and s[i] == l[i]) i += 1;
    return std.mem.eql(u8, s[i..], l[i + 1 ..]);
}

pub const Hit = struct { start: usize, len: usize, suggestion: []const u8 };

/// Likely typos in prose text. Backticked names, numbers, ALLCAPS and
/// words with digits are skipped.
pub fn check(s: *const Speller, text: []const u8) []const Hit {
    var hits: std.ArrayList(Hit) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];
        if (ch == '`') {
            i = (std.mem.indexOfScalarPos(u8, text, i + 1, '`') orelse text.len) + 1;
            continue;
        }
        if (ch == '"') {
            i = (std.mem.indexOfScalarPos(u8, text, i + 1, '"') orelse text.len) + 1;
            continue;
        }
        if (!std.ascii.isAlphanumeric(ch) and ch != '\'') {
            i += 1;
            continue;
        }
        const start = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '\'' or text[i] == '_')) i += 1;
        const word = std.mem.trim(u8, text[start..i], "'");
        if (word.len < 4) continue;
        var digits = false;
        var upper: usize = 0;
        for (word) |c| {
            if (std.ascii.isDigit(c) or c == '_') digits = true;
            if (std.ascii.isUpper(c)) upper += 1;
        }
        if (digits or upper == word.len) continue;
        const lower = std.ascii.allocLowerString(u.gpa, word) catch u.oom();
        if (s.suggest(lower)) |sug| u.append(Hit, &hits, .{ .start = start, .len = word.len, .suggestion = sug });
    }
    return hits.items;
}

test "typos" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const file: ast.File = .{ .path = "t.yum", .source = "", .lines = &.{}, .fns = &.{}, .lets = &.{}, .attrs = &.{} };
    const sp = Speller.init(file, &.{"voxel"});
    const T = std.testing;
    try T.expectEqualStrings("print", sp.suggest("pritn").?);
    try T.expectEqualStrings("terrain", sp.suggest("terain").?);
    try T.expectEqualStrings("enemies", sp.suggest("enemis").?);
    try T.expectEqualStrings("player", sp.suggest("palyer").?);
    try T.expect(sp.suggest("diablo") == null);
    try T.expect(sp.suggest("voxels") == null);
    try T.expect(sp.suggest("running") == null);
    try T.expect(sp.suggest("enemies") == null);
    try T.expect(sp.suggest("restarting") == null);
    try T.expect(sp.suggest("zorblax") == null);
    const hits = check(&sp, "Make teh palyer jump over `pritn` and \"terain\"");
    try T.expectEqual(@as(usize, 1), hits.len);
    try T.expectEqualStrings("player", hits[0].suggestion);
}
