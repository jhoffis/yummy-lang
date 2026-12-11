//! `$name` references in prose (SPEC.md 5.1c).
//!
//! A `$` before a name in a `|` line, `§` hint, prose condition, prose law or
//! description points at exactly that parameter, local, global, constant,
//! function or type: `| move $player toward $target.pos`. yumc checks that it
//! exists (E041) and that its fields do (E042), and tells the AI what each one
//! is in the compiled code. `$$` is a plain `$`, and a `$` that isn't followed
//! by a letter or `_` (`$5`) is just text.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const emit = @import("emit.zig");
const emit_c = @import("emit_c.zig");

/// One `$name` or `$name.field.field` in a text.
pub const Ref = struct {
    /// Offset of the `$`.
    start: usize,
    /// Length including the `$`.
    len: usize,
    /// The name after the `$`.
    root: []const u8,
    /// Field names after the root (`$p.pos.q` gives `pos`, `q`).
    path: []const []const u8,

    /// `name.field` as written, without the `$`.
    pub fn written(r: Ref, text: []const u8) []const u8 {
        return text[r.start + 1 .. r.start + r.len];
    }
};

fn identEnd(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and u.isIdentChar(text[i])) i += 1;
    return i;
}

/// Every reference in `text`, in order.
pub fn scan(text: []const u8) []const Ref {
    var out: std.ArrayList(Ref) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '$') {
            i += 1;
            continue;
        }
        if (i + 1 < text.len and text[i + 1] == '$') {
            i += 2; // `$$` is a plain `$`
            continue;
        }
        if (codeAt(text, i)) |c| {
            i = c.start + c.len; // `$( code )`: code, not a reference
            continue;
        }
        if (i + 1 >= text.len or !u.isIdentStart(text[i + 1])) {
            i += 1; // `$5`, `$ `: just text
            continue;
        }
        const root_end = identEnd(text, i + 1);
        var path: std.ArrayList([]const u8) = .empty;
        var end = root_end;
        // `.field` continues the reference; a `.` that ends the sentence doesn't
        while (end + 1 < text.len and text[end] == '.' and u.isIdentStart(text[end + 1])) {
            const fe = identEnd(text, end + 1);
            u.append([]const u8, &path, text[end + 1 .. fe]);
            end = fe;
        }
        u.append(Ref, &out, .{ .start = i, .len = end - i, .root = text[i + 1 .. root_end], .path = path.items });
        i = end;
    }
    return out.items;
}

/// One `$( code )` in a text: Yum code inside prose, which the program must
/// run at that point exactly as written (SPEC.md 5.1e). yumc checks it and the
/// AI translates it as it is; the prose around it says what else happens.
pub const Code = struct {
    /// Offset of the `$`.
    start: usize,
    /// Length from the `$` through the closing `)` (to the end of the text
    /// when it is never closed).
    len: usize,
    closed: bool,

    /// The code between the parentheses.
    pub fn code(c: Code, text: []const u8) []const u8 {
        const end = if (c.closed) c.start + c.len - 1 else c.start + c.len;
        return u.trim(text[c.start + 2 .. end]);
    }

    /// Offset of the code itself in the text.
    pub fn codeStart(c: Code, text: []const u8) usize {
        var k = c.start + 2;
        while (k < text.len and (text[k] == ' ' or text[k] == '\t')) k += 1;
        return k;
    }
};

/// The `$( ... )` that starts at `i`, or null. Parentheses inside it are
/// counted, except inside its strings.
fn codeAt(text: []const u8, i: usize) ?Code {
    if (i + 1 >= text.len or text[i] != '$' or text[i + 1] != '(') return null;
    var depth: usize = 0;
    var k = i + 1;
    var quote: u8 = 0;
    while (k < text.len) : (k += 1) {
        const ch = text[k];
        if (quote != 0) {
            if (ch == '\\') k += 1 else if (ch == quote) quote = 0;
            continue;
        }
        switch (ch) {
            '"', '\'' => quote = ch,
            '(' => depth += 1,
            ')' => {
                depth -= 1;
                if (depth == 0) return .{ .start = i, .len = k + 1 - i, .closed = true };
            },
            else => {},
        }
    }
    return .{ .start = i, .len = text.len - i, .closed = false };
}

/// Every `$( code )` in `text`, in order.
pub fn scanCode(text: []const u8) []const Code {
    var out: std.ArrayList(Code) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '$' and i + 1 < text.len and text[i + 1] == '$') {
            i += 2; // `$$(` is a plain `$(`
            continue;
        }
        if (codeAt(text, i)) |c| {
            u.append(Code, &out, c);
            i = c.start + c.len;
            continue;
        }
        i += 1;
    }
    return out.items;
}

/// True if the text has a `$` reference or a `$$`.
pub fn has(text: []const u8) bool {
    return std.mem.indexOfScalar(u8, text, '$') != null;
}

/// The text as the AI reads it: `$name.field` becomes `` `name.field` ``
/// (backticks mean "a real name" in every prompt) and `$$` becomes `$`.
pub fn plain(text: []const u8) []const u8 {
    if (!has(text)) return text;
    var s: u.Str = .empty;
    var i: usize = 0;
    for (pieces(text)) |p| {
        putUnescaped(&s, text[i..p.start]);
        u.putf(&s, "`{s}`", .{p.shown});
        i = p.start + p.len;
    }
    putUnescaped(&s, text[i..]);
    return s.items;
}

/// A `$name` or a `$( code )`, with what the AI reads for it.
const Piece = struct { start: usize, len: usize, shown: []const u8 };

/// The references and the code in `text`, in order.
fn pieces(text: []const u8) []const Piece {
    var out: std.ArrayList(Piece) = .empty;
    const rs = scan(text);
    const cs = scanCode(text);
    var a: usize = 0;
    var b: usize = 0;
    while (a < rs.len or b < cs.len) {
        if (b >= cs.len or (a < rs.len and rs[a].start < cs[b].start)) {
            u.append(Piece, &out, .{ .start = rs[a].start, .len = rs[a].len, .shown = rs[a].written(text) });
            a += 1;
        } else {
            u.append(Piece, &out, .{ .start = cs[b].start, .len = cs[b].len, .shown = cs[b].code(text) });
            b += 1;
        }
    }
    return out.items;
}

fn putUnescaped(
s: *u.Str, part: []const u8) void {
    var i: usize = 0;
    while (i < part.len) : (i += 1) {
        if (part[i] == '$' and i + 1 < part.len and part[i + 1] == '$') i += 1;
        s.append(u.gpa, part[i]) catch u.oom();
    }
}

/// The text with every reference replaced by spaces (same length, so columns
/// still match), for the checks that read prose as words (spelling, filler).
pub fn blank(text: []const u8) []const u8 {
    if (!has(text)) return text;
    const out = u.dupe(text);
    for (pieces(text)) |p| @memset(out[p.start .. p.start + p.len], ' ');
    return out;
}

// ---- what a name is ------------------------------------------------------------

pub const Kind = enum {
    local,
    param,
    global,
    constant,
    function,
    type,

    pub fn word(k: Kind) []const u8 {
        return switch (k) {
            .local => "local",
            .param => "parameter",
            .global => "global",
            .constant => "constant",
            .function => "function",
            .type => "type",
        };
    }
};

/// What the root of a reference names. `ty` is its Yum type (null when not
/// known yet, or for a function or type).
pub const Target = struct {
    kind: Kind,
    name: []const u8,
    ty: ?[]const u8 = null,
};

/// A name visible everywhere: a global, constant, function or type.
pub fn global(file: ast.File, name: []const u8) ?Target {
    if (file.findLet(name)) |l| return .{ .kind = .global, .name = name, .ty = l.ty };
    if (ast.findConst(file, name)) |k| return .{ .kind = .constant, .name = name, .ty = if (k.ty.len > 0) k.ty else null };
    if (file.findFn(name) != null) return .{ .kind = .function, .name = name };
    if (ast.findType(file, name) != null) return .{ .kind = .type, .name = name };
    return null;
}

/// The result of following `.field.field` from a target.
pub const Walk = struct {
    /// Yum type at the end of the path, or null when it can't be known.
    ty: ?[]const u8,
    /// The path ends in an enum value or union variant (`$Color.red`).
    variant: bool = false,
    /// The field that doesn't exist, with a message for E042.
    bad: ?usize = null,
    msg: []const u8 = "",
};

fn stripCanFail(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

fn fieldNames(td: ast.TypeDecl) []const u8 {
    var s: u.Str = .empty;
    for (td.fields, 0..) |f, i| u.putf(&s, "{s}`{s}`", .{ if (i == 0) "" else ", ", f.name });
    return s.items;
}

/// Follow `path` from `t`. A type name (`$Color.red`) starts at the type itself.
pub fn walk(file: ast.File, t: Target, path: []const []const u8) Walk {
    if (path.len == 0) return .{ .ty = t.ty };
    if (t.kind == .function) return .{ .ty = null, .bad = 0, .msg = u.fmt("`{s}` is a function: it has no fields", .{t.name}) };
    if (t.kind == .type) {
        const td = ast.findType(file, t.name).?;
        if (td.kind != .@"enum" and td.kind != .@"union") return .{ .ty = null, .bad = 0, .msg = u.fmt("`{s}` is a type, not a value: name a variable of it instead", .{t.name}) };
        if (td.field(path[0]) == null) return .{ .ty = null, .bad = 0, .msg = u.fmt("`{s}` has no value `{s}`; its values are {s}", .{ t.name, path[0], fieldNames(td.*) }) };
        if (path.len > 1) return .{ .ty = null, .bad = 1, .msg = u.fmt("`{s}.{s}` is a {s} value: it has no fields", .{ t.name, path[0], @tagName(td.kind) }) };
        return .{ .ty = t.name, .variant = true };
    }
    var ty = t.ty orelse return .{ .ty = null };
    for (path, 0..) |name, i| {
        var b = stripCanFail(ty);
        if (b.len > 1 and b[0] == '?') b = b[1..]; // prose may talk about the value inside
        if (ast.pointee(b)) |p| b = p; // `$p.hp` on a pointer: the field of what it points at
        if (u.eql(b, "?")) return .{ .ty = null }; // a parameter whose type isn't known yet
        if ((b.len > 0 and b[0] == '[') or u.eql(b, "str")) {
            if (u.eql(name, "len")) {
                if (i + 1 < path.len) return .{ .ty = null, .bad = i + 1, .msg = "`len` is a number: it has no fields" };
                return .{ .ty = "int" };
            }
            return .{ .ty = null, .bad = i, .msg = u.fmt("a `{s}` has no field `{s}`; it only has `len`", .{ b, name }) };
        }
        const td = ast.findType(file, b) orelse return .{ .ty = null, .bad = i, .msg = u.fmt("a `{s}` has no fields, so `.{s}` means nothing", .{ b, name }) };
        if (td.kind != .@"struct") return .{ .ty = null, .bad = i, .msg = u.fmt("`{s}` is {s}, not a struct: it has no field `{s}`", .{ b, if (td.kind == .@"enum") "an enum" else if (td.kind == .@"union") "a union" else "a type from C", name }) };
        const f = td.field(name) orelse return .{ .ty = null, .bad = i, .msg = u.fmt("`{s}` has no field `{s}`; its fields are {s}", .{ b, name, fieldNames(td.*) }) };
        ty = f.ty orelse return .{ .ty = null };
    }
    return .{ .ty = ty };
}

// ---- telling the AI what a reference is --------------------------------------------

pub const Lang = enum { zig, c };

fn typeName(file: ast.File, lang: Lang, t: []const u8) []const u8 {
    return switch (lang) {
        .zig => emit.zigType(t),
        .c => emit_c.cType(file, t),
    };
}

fn identIn(lang: Lang, name: []const u8) []const u8 {
    return switch (lang) {
        .zig => emit.ident(name),
        .c => emit_c.ident(name),
    };
}

/// One line for the AI: what `$text` is in the compiled code. Null for a
/// reference that doesn't resolve (the checker has already reported it).
pub fn describe(file: ast.File, lang: Lang, t: Target, path: []const []const u8) ?[]const u8 {
    const w = walk(file, t, path);
    if (w.bad != null) return null;
    var written: u.Str = .empty;
    u.put(&written, t.name);
    for (path) |p| u.putf(&written, ".{s}", .{p});
    const name = identIn(lang, t.name);
    const what: []const u8 = switch (t.kind) {
        .function => blk: {
            const f = file.findFn(t.name).?;
            break :blk u.fmt("function `{s}`", .{switch (lang) {
                .zig => emit.signature(file, f.*),
                .c => emit_c.signature(file, f.*),
            }});
        },
        .type => if (w.variant) switch (lang) {
            .zig => u.fmt("value `{s}.{s}` of the type `{s}`", .{ name, identIn(lang, path[0]), name }),
            .c => u.fmt("value `{s}_{s}` of the type `{s}`", .{ t.name, path[0], name }),
        } else u.fmt("type `{s}`", .{name}),
        else => if (t.ty) |ty| u.fmt("{s} `{s}: {s}`", .{ t.kind.word(), name, typeName(file, lang, ty) }) else u.fmt("{s} `{s}`", .{ t.kind.word(), name }),
    };
    if (path.len == 0 or w.variant) return u.fmt("`{s}` is the {s}", .{ written.items, what });
    var access: u.Str = .empty;
    u.put(&access, name);
    for (path) |p| u.putf(&access, ".{s}", .{identIn(lang, p)});
    const end = if (w.ty) |ty| u.fmt(": {s}", .{typeName(file, lang, ty)}) else "";
    return u.fmt("`{s}` is `{s}{s}`, a field of the {s}", .{ written.items, access.items, end, what });
}

// ---- help for messages -------------------------------------------------------------

/// Where `name` is declared in `stmts` (a binding, a loop variable, an `if`
/// or `while` binding, a `match` payload), or null.
pub fn declLine(stmts: []const ast.Stmt, name: []const u8) ?u32 {
    for (stmts) |s| switch (s) {
        .bind => |b| if (u.eql(b.name, name)) return b.line,
        .@"for" => |f| {
            if (u.eql(f.name, name)) return f.line;
            if (declLine(f.body, name)) |l| return l;
        },
        .@"while" => |w| {
            if (w.bind) |b| if (u.eql(b, name)) return w.line;
            if (declLine(w.body, name)) |l| return l;
        },
        .@"if" => |f| {
            if (f.bind) |b| if (u.eql(b, name)) return f.line;
            if (declLine(f.then, name)) |l| return l;
            if (f.else_body) |eb| if (declLine(eb, name)) |l| return l;
        },
        .match => |m| for (m.cases) |cs| {
            if (cs.bind) |b| if (u.eql(b, name)) return cs.line;
            if (declLine(cs.body, name)) |l| return l;
        },
        .intent => |it| if (declLine(it.children, name)) |l| return l,
        else => {},
    };
    return null;
}

/// Edit distance, for "did you mean".
pub fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > 64 or b.len > 64) return 99;
    var row: [65]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 0..) |ca, i| {
        var prev = row[0];
        row[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cur = row[j + 1];
            const cost: usize = if (std.ascii.toLower(ca) == std.ascii.toLower(cb)) 0 else 1;
            row[j + 1] = @min(@min(row[j + 1] + 1, row[j] + 1), prev + cost);
            prev = cur;
        }
    }
    return row[b.len];
}

/// The closest of `names` to `name`, if it is close enough to be a typo.
pub fn closest(name: []const u8, names: []const []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_d: usize = if (name.len <= 3) 1 else 2;
    for (names) |n| {
        if (u.eql(n, name)) continue;
        const d = distance(name, n);
        if (d <= best_d and (best == null or d < best_d)) {
            best = n;
            best_d = d;
        }
    }
    return best;
}

test "scan, plain and blank" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const text = "move $player to $target.pos.q. costs $5, or $$HOME";
    const rs = scan(text);
    try T.expectEqual(@as(usize, 2), rs.len);
    try T.expectEqualStrings("player", rs[0].root);
    try T.expectEqual(@as(usize, 0), rs[0].path.len);
    try T.expectEqualStrings("target", rs[1].root);
    try T.expectEqual(@as(usize, 2), rs[1].path.len);
    try T.expectEqualStrings("q", rs[1].path[1]);
    try T.expectEqualStrings("target.pos.q", rs[1].written(text));
    try T.expectEqualStrings("move `player` to `target.pos.q`. costs $5, or $HOME", plain(text));
    const b = blank(text);
    try T.expectEqual(text.len, b.len);
    try T.expect(std.mem.indexOf(u8, b, "player") == null);
    try T.expectEqualStrings("hi", plain("hi"));
    try T.expectEqual(@as(usize, 3), distance("plyer", "player") + distance("kitten", "sitten") + 1);
    try T.expectEqualStrings("player", closest("plyer", &.{ "enemy", "player" }).?);
    try T.expect(closest("xyz", &.{ "enemy", "player" }) == null);
}

test "$( code ) in prose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const text = "fight $foe with $( hit(&me.hp, \")\") ) then $$(not code) $(open";
    const cs = scanCode(text);
    try T.expectEqual(@as(usize, 2), cs.len);
    try T.expectEqualStrings("hit(&me.hp, \")\")", cs[0].code(text));
    try T.expect(cs[0].closed);
    try T.expect(!cs[1].closed);
    try T.expectEqualStrings("open", cs[1].code(text));
    // names inside the code are not `$` references
    try T.expectEqual(@as(usize, 1), scan(text).len);
    try T.expectEqualStrings("fight `foe` with `hit(&me.hp, \")\")` then $(not code) `open`", plain(text));
    const b = blank(text);
    try T.expectEqual(text.len, b.len);
    try T.expect(std.mem.indexOf(u8, b, "hit") == null);
}

test "walk fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const src =
        \\struct Hex {
        \\    int q
        \\    int r
        \\}
        \\struct Player {
        \\    str name
        \\    Hex pos
        \\    [int] items
        \\}
        \\enum Color { red, green }
        \\Player hero | the one you play
        \\main {
        \\    | move $hero
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    const hero = global(file, "hero").?;
    try T.expectEqual(Kind.global, hero.kind);
    try T.expectEqualStrings("int", walk(file, hero, &.{ "pos", "q" }).ty.?);
    try T.expectEqualStrings("int", walk(file, hero, &.{ "items", "len" }).ty.?);
    try T.expectEqual(@as(?usize, 1), walk(file, hero, &.{ "pos", "z" }).bad);
    try T.expectEqual(@as(?usize, 1), walk(file, hero, &.{ "name", "first" }).bad);
    const color = global(file, "Color").?;
    try T.expect(walk(file, color, &.{"red"}).variant);
    try T.expectEqual(@as(?usize, 0), walk(file, color, &.{"blue"}).bad);
    try T.expectEqualStrings("`hero.pos.q` is `hero.pos.q: i64`, a field of the global `hero: Player`", describe(file, .zig, hero, &.{ "pos", "q" }).?);
    try T.expectEqualStrings("`Color.red` is the value `Color.red` of the type `Color`", describe(file, .zig, color, &.{"red"}).?);
    try T.expectEqualStrings("`Color.red` is the value `Color_red` of the type `Color`", describe(file, .c, color, &.{"red"}).?);
}

test "the checker: E041, E042, W117" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const parser = @import("parser.zig");
    const check = @import("check.zig");
    const src =
        \\struct Hex {
        \\    int q
        \\    int r
        \\}
        \\walk(Hex at, int max_steps) {
        \\    | go from $at.q by $max_steps
        \\    | log $at.z and $plyer
        \\    | use $later and max_steps; costs $5 or $$HOME
        \\    later := 1;
        \\    print(later);
        \\}
        \\int twice(int n) {
        \\    k := n * 2;
        \\    law | $k is even
        \\    <- k;
        \\}
        \\main {
        \\    walk(Hex{ q: 1, r: 2 }, 3);
        \\    _ = twice(2);
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    check.check(file, .{}, &d);
    var e041: usize = 0;
    var e042: usize = 0;
    var w117: usize = 0;
    for (d.list.items) |x| {
        if (u.eql(x.code, "E041")) e041 += 1;
        if (u.eql(x.code, "E042")) e042 += 1;
        if (u.eql(x.code, "W117")) w117 += 1;
    }
    // $plyer, $later (declared after), $k (a local in a law)
    try T.expectEqual(@as(usize, 3), e041);
    // $at.z
    try T.expectEqual(@as(usize, 1), e042);
    // the bare max_steps
    try T.expectEqual(@as(usize, 1), w117);
    try T.expectEqual(@as(usize, 4), d.errorCount());
}
