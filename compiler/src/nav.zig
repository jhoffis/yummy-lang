//! Navigation for editors: where a name is declared (`yumc def`) and where it
//! is used (`yumc refs`). No AI, no build: the checker's view of the project.
//!
//! A position is `file.yum:LINE:COL` (both from 1). The answers are lines of
//! `path:line:col: text`, the format editors read as a quickfix list.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");

pub const Pos = struct { path: []const u8, line: u32, col: u32 };

/// `file.yum:12:5` (the column may be left out).
pub fn parsePos(text: []const u8) ?Pos {
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var rest = text;
    // from the right: a path may hold a `:`
    while (n < 2) : (n += 1) {
        const at = std.mem.lastIndexOfScalar(u8, rest, ':') orelse break;
        _ = std.fmt.parseInt(u32, rest[at + 1 ..], 10) catch break;
        parts[n] = rest[at + 1 ..];
        rest = rest[0..at];
    }
    if (n == 0 or rest.len == 0) return null;
    const line = std.fmt.parseInt(u32, parts[n - 1], 10) catch return null;
    const col = if (n == 2) std.fmt.parseInt(u32, parts[0], 10) catch 1 else 1;
    return .{ .path = rest, .line = line, .col = @max(col, 1) };
}

pub const Place = struct {
    /// Line in the numbering of the whole project.
    line: u32,
    /// Column from 0.
    col: u32,
};

/// Marks which bytes of the project's lines are code (not a comment, a string
/// or prose), so that a word in a sentence is not taken for a name.
const Code = struct {
    lines: []const []const u8,
    in_block: []const bool,

    fn init(lines: []const []const u8) Code {
        const in_block = u.gpa.alloc(bool, lines.len) catch u.oom();
        var open = false;
        for (lines, 0..) |l, i| {
            in_block[i] = open;
            var k: usize = 0;
            var in_str = false;
            while (k < l.len) : (k += 1) {
                if (open) {
                    if (l[k] == '*' and k + 1 < l.len and l[k + 1] == '/') {
                        open = false;
                        k += 1;
                    }
                } else if (in_str) {
                    if (l[k] == '\\') k += 1 else if (l[k] == '"') in_str = false;
                } else if (l[k] == '"') {
                    in_str = true;
                } else if (l[k] == '/' and k + 1 < l.len and l[k + 1] == '*') {
                    open = true;
                    k += 1;
                } else if (l[k] == '/' and k + 1 < l.len and l[k + 1] == '/' and (k == 0 or l[k - 1] == ' ' or l[k - 1] == '\t')) break;
            }
        }
        return .{ .lines = lines, .in_block = in_block };
    }

    /// Where the code of line `i` ends, and whether byte `at` is inside it.
    fn isCode(c: Code, i: usize, at: usize) bool {
        const l = c.lines[i];
        var open = c.in_block[i];
        var in_str = false;
        var k: usize = 0;
        // a prose line: `| text`, or the text after `|` that ends a declaration
        const t = u.trim(l);
        if (!open and t.len > 0 and (t[0] == '|' or t[0] == '~')) return false;
        while (k < l.len) : (k += 1) {
            if (open) {
                if (l[k] == '*' and k + 1 < l.len and l[k + 1] == '/') {
                    open = false;
                    k += 1;
                }
                if (k >= at) return false;
                continue;
            }
            if (in_str) {
                if (k == at) return false;
                if (l[k] == '\\') k += 1 else if (l[k] == '"') in_str = false;
                continue;
            }
            if (l[k] == '"') {
                in_str = true;
            } else if (l[k] == '/' and k + 1 < l.len and l[k + 1] == '*') {
                open = true;
                k += 1;
                continue;
            } else if (l[k] == '/' and k + 1 < l.len and l[k + 1] == '/' and (k == 0 or l[k - 1] == ' ' or l[k - 1] == '\t')) return false;
            if (k == at) return true;
        }
        return false;
    }
};

/// The name at column `col` (from 0) of `line`, and where it starts.
fn wordAt(line: []const u8, col: usize) ?struct { start: usize, text: []const u8 } {
    if (line.len == 0) return null;
    var at = @min(col, line.len - 1);
    // just behind a name counts (the cursor after the last letter)
    if (!u.isIdentChar(line[at])) {
        if (at == 0 or !u.isIdentChar(line[at - 1])) return null;
        at -= 1;
    }
    var s = at;
    while (s > 0 and u.isIdentChar(line[s - 1])) s -= 1;
    var e = at + 1;
    while (e < line.len and u.isIdentChar(line[e])) e += 1;
    if (!u.isIdentStart(line[s])) return null;
    return .{ .start = s, .text = line[s..e] };
}

/// Every place `name` stands as a whole word in the code of line `i`.
fn occurrences(code: Code, i: usize, name: []const u8, out: *std.ArrayList(Place)) void {
    const l = code.lines[i];
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, l, from, name)) |at| {
        from = at + name.len;
        if (at > 0 and u.isIdentChar(l[at - 1])) continue;
        if (from < l.len and u.isIdentChar(l[from])) continue;
        // in prose a name counts when it stands in backticks
        const ticked = at > 0 and l[at - 1] == '`' and from < l.len and l[from] == '`';
        if (!code.isCode(i, at) and !ticked) continue;
        u.append(Place, out, .{ .line = @intCast(i + 1), .col = @intCast(at) });
    }
}

fn after(l: []const u8, at: usize) []const u8 {
    return u.trim(l[@min(at, l.len)..]);
}

/// Is the word at `p` being declared there as a local (`x := 1`, `x :: 1`,
/// `int x = 1`, `for x in xs`)?
fn declaresLocal(l: []const u8, p: Place, name: []const u8) bool {
    const rest = after(l, p.col + name.len);
    if (u.startsWith(rest, ":=") or u.startsWith(rest, "::")) return true;
    const before = u.trimRight(l[0..p.col]);
    if (std.mem.endsWith(u8, before, "for") and u.startsWith(rest, "in ")) return true;
    if (rest.len > 0 and rest[0] == '=' and !u.startsWith(rest, "==") and before.len > 0) {
        const last = before[before.len - 1];
        // a type stands before it: `int x = 1`, `[int] xs = []`, `?Hero h = null`
        return (u.isIdentChar(last) or last == ']') and !std.mem.endsWith(u8, before, "return");
    }
    return false;
}

const Found = struct {
    places: []const Place,
    /// A local or a parameter: only the lines `first..last` can mention it.
    first: u32 = 0,
    last: u32 = 0,
};

fn placeOf(code: Code, line: u32, name: []const u8) Place {
    var list: std.ArrayList(Place) = .empty;
    if (line >= 1 and line <= code.lines.len) occurrences(code, line - 1, name, &list);
    return if (list.items.len > 0) list.items[0] else .{ .line = line, .col = 0 };
}

/// The declaration(s) of the name at line `gline` (project numbering), column `col`.
fn resolve(file: ast.File, code: Code, gline: u32, col: u32) ?struct { name: []const u8, found: Found } {
    if (gline == 0 or gline > code.lines.len) return null;
    const l = code.lines[gline - 1];
    const w = wordAt(l, col) orelse return null;
    const name = w.text;
    var places: std.ArrayList(Place) = .empty;
    const is_field = w.start > 0 and l[w.start - 1] == '.';

    if (!is_field) for (file.fns) |f| {
        if (gline < f.line or gline > f.end_line) continue;
        // the latest declaration above the cursor wins (a name can be bound again in another block)
        var best: ?Place = null;
        var i: u32 = f.line;
        while (i <= gline) : (i += 1) {
            var occ: std.ArrayList(Place) = .empty;
            occurrences(code, i - 1, name, &occ);
            for (occ.items) |p| if (declaresLocal(code.lines[i - 1], p, name)) {
                best = p;
            };
        }
        if (best == null) for (f.params) |p| if (u.eql(p.name, name)) {
            best = placeOf(code, p.line, name);
            // the name of the function may be the same word: take the one in the parameter list
            var occ: std.ArrayList(Place) = .empty;
            occurrences(code, p.line - 1, name, &occ);
            for (occ.items) |o| if (o.col + 1 >= p.col) {
                best = o;
                break;
            };
        };
        if (best) |b| {
            u.append(Place, &places, b);
            return .{ .name = name, .found = .{ .places = places.items, .first = f.line, .last = f.end_line } };
        }
    };

    if (!is_field) {
        for (file.fns) |f| if (u.eql(f.name, name)) u.append(Place, &places, placeOf(code, f.line, name));
        for (file.types) |t| if (u.eql(t.name, name)) u.append(Place, &places, placeOf(code, t.line, name));
        for (file.consts) |c| if (u.eql(c.name, name)) u.append(Place, &places, placeOf(code, c.line, name));
        for (file.lets) |g| if (u.eql(g.name, name)) u.append(Place, &places, placeOf(code, g.line, name));
    }
    if (places.items.len == 0) {
        // a field, an enum value or a union variant: `hero.hp`, `Dir.north`
        var owner: ?[]const u8 = null;
        if (is_field) if (wordAt(l, w.start -| 2)) |o| {
            owner = o.text;
        };
        for (file.types) |t| {
            if (owner) |o| if (ast_isType(file, o) and !u.eql(t.name, o)) continue;
            for (t.fields) |fl| if (u.eql(fl.name, name)) u.append(Place, &places, placeOf(code, fl.line, name));
        }
    }
    if (places.items.len == 0) return null;
    return .{ .name = name, .found = .{ .places = places.items } };
}

fn ast_isType(file: ast.File, name: []const u8) bool {
    for (file.types) |t| if (u.eql(t.name, name)) return true;
    return false;
}

fn show(code: Code, p: Place) void {
    const src = ast.sourceOf(p.line);
    const path = if (src) |s| s.path else "?";
    const local = if (src) |s| p.line - s.base else p.line;
    var out: u.Str = .empty;
    u.putf(&out, "{s}:{d}:{d}: {s}\n", .{ path, local, p.col + 1, u.trim(code.lines[p.line - 1]) });
    std.Io.File.stdout().writeStreamingAll(u.io, out.items) catch {};
}

/// The project line of `pos`, or null when the file is not part of the project.
fn projectLine(pos: Pos) ?u32 {
    const want = strip(pos.path);
    for (ast.sources) |s| {
        const have = strip(s.path);
        const same = u.eql(have, want) or std.mem.endsWith(u8, want, u.fmt("/{s}", .{have})) or std.mem.endsWith(u8, have, u.fmt("/{s}", .{want}));
        if (same and pos.line >= 1 and pos.line <= s.count) return s.base + pos.line;
    }
    return null;
}

fn strip(path: []const u8) []const u8 {
    return if (u.startsWith(path, "./")) path[2..] else path;
}

pub const Mode = enum { def, refs };

/// Prints the answer; false when there is none.
pub fn run(file: ast.File, pos: Pos, mode: Mode) bool {
    const code = Code.init(file.lines);
    const gline = projectLine(pos) orelse {
        u.print("{s} {s} is not part of this program (line {d})\n", .{ u.red("error:"), pos.path, pos.line });
        return false;
    };
    const r = resolve(file, code, gline, pos.col - 1) orelse {
        u.print("{s} no declaration found for the name at {s}:{d}:{d}\n", .{ u.red("error:"), pos.path, pos.line, pos.col });
        return false;
    };
    if (mode == .def) {
        for (r.found.places) |p| show(code, p);
        return true;
    }
    const local = r.found.first != 0;
    const first: u32 = if (local) r.found.first else 1;
    const last: u32 = if (local) r.found.last else @intCast(code.lines.len);
    var all: std.ArrayList(Place) = .empty;
    var i = first;
    while (i <= last) : (i += 1) occurrences(code, i - 1, r.name, &all);
    for (all.items) |p| {
        // a local of the same name in another function is another thing
        if (!local) if (resolve(file, code, p.line, p.col)) |other| {
            if (other.found.first != 0) continue;
        };
        show(code, p);
    }
    return true;
}

test "positions" {
    const p = parsePos("lib/a.yum:12:5").?;
    try std.testing.expectEqualStrings("lib/a.yum", p.path);
    try std.testing.expectEqual(@as(u32, 12), p.line);
    try std.testing.expectEqual(@as(u32, 5), p.col);
    try std.testing.expectEqual(@as(u32, 1), parsePos("a.yum:3").?.col);
    try std.testing.expect(parsePos("a.yum") == null);
}

test "a word in a comment or a string is not code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const lines = [_][]const u8{ "x := hp + 1; // hp again", "print(\"hp\", hp);", "| raise hp a little" };
    const code = Code.init(&lines);
    var out: std.ArrayList(Place) = .empty;
    for (0..lines.len) |i| occurrences(code, i, "hp", &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(@as(u32, 5), out.items[0].col);
    try std.testing.expectEqual(@as(u32, 12), out.items[1].col);
    try std.testing.expect(declaresLocal(lines[0], .{ .line = 1, .col = 0 }, "x"));
}
