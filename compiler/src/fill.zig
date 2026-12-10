//! `@` lines: prose the AI writes as **Yum code** (SPEC.md 5.1d).
//!
//! A `|` line is a hole in the compiled program that the AI fills with target
//! code. An `@` line is one step earlier: the AI writes Yum for it, and yumc
//! then checks and compiles that Yum itself, like code you wrote by hand.
//!
//!   - Inside a function, `@ text` becomes statements.
//!   - At the top level, `@ text` becomes declarations (functions, types,
//!     constants, globals).
//!
//! What the AI wrote is kept in `yum.fill`, next to `yum.lock`. Each file is
//! parsed, then `expand` puts the stored code where its `@` line was, before
//! imports are resolved and anything is checked: from there on the program is
//! plain Yum. An `@` line without stored code stays in the tree (as an
//! `ast.Intent` with `fill` set) until `yumc build` asks the AI for it.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const backend = @import("backend.zig");
const Config = @import("config.zig").Config;

pub const path = "yum.fill";

/// One `@` line of the program.
pub const Site = struct {
    /// The file it is in, as project.load names it.
    file: []const u8,
    /// The function it is in; "" at the top level.
    func: []const u8,
    text: []const u8,
    /// The line as the diagnostics count it (every file has its own range).
    line: u32,
    col: u32,
    /// The Yum code written for it; null when there is none yet.
    code: ?[]const u8 = null,
    /// Why `code` could not be used, when yumc could tell before checking.
    problem: ?[]const u8 = null,
};

/// The `@` lines of the program that was loaded last (project.load).
pub var sites: std.ArrayList(Site) = .empty;

const Entry = struct {
    file: []const u8,
    func: []const u8,
    text: []const u8,
    code: []const u8,
    used: bool = false,
};

var entries: []Entry = &.{};
var loaded = false;
/// `yumc build --force`: every `@` line is written again.
var forget_all = false;
/// `yumc build --redo=NAME`: the `@` lines of these functions are written again.
var forget_fns: []const []const u8 = &.{};

/// Have these written again by the next `ask`, whatever `yum.fill` holds.
pub fn forget(all: bool, fns: []const []const u8) void {
    forget_all = all;
    forget_fns = fns;
}

/// Called by project.load before the first file is parsed.
pub fn begin() void {
    sites = .empty;
    if (!loaded) {
        entries = readStore(u.readFileOrNull(path) orelse "");
        loaded = true;
    }
    for (entries) |*e| e.used = false;
}

// ---- yum.fill ----------------------------------------------------------------------

const header =
    \\# Yum code the AI wrote for the `@` lines (SPEC.md 5.1d). Written by yumc; commit it.
    \\# yumc compiles what is here. An `@` line is written again when its text changes,
    \\# when this code no longer compiles, or with `yumc build --redo=NAME` / `--force`.
    \\# One entry: `@ file | function (- at the top level) | text`, the code, `@end`.
    \\
;

fn readStore(text: []const u8) []Entry {
    var out: std.ArrayList(Entry) = .empty;
    var cur: ?Entry = null;
    var code: u.Str = .empty;
    for (u.splitLines(text)) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (cur) |*e| {
            if (u.eql(u.trim(line), "@end")) {
                e.code = std.mem.trim(u8, code.items, "\n");
                u.append(Entry, &out, e.*);
                cur = null;
                continue;
            }
            u.putf(&code, "{s}\n", .{line});
            continue;
        }
        if (!u.startsWith(line, "@ ")) continue;
        const rest = line[2..];
        const a = std.mem.indexOf(u8, rest, " | ") orelse continue;
        const b = std.mem.indexOfPos(u8, rest, a + 3, " | ") orelse continue;
        const func = u.trim(rest[a + 3 .. b]);
        cur = .{ .file = u.trim(rest[0..a]), .func = if (u.eql(func, "-")) "" else func, .text = u.trim(rest[b + 3 ..]), .code = "" };
        code = .empty;
    }
    return out.items;
}

fn storeText() []const u8 {
    var out: u.Str = .empty;
    u.put(&out, header);
    for (sites.items) |s| {
        const code = s.code orelse continue;
        u.putf(&out, "\n@ {s} | {s} | {s}\n{s}\n@end\n", .{ s.file, if (s.func.len == 0) "-" else s.func, s.text, code });
    }
    return out.items;
}

/// The stored code for an `@` line. Several lines with the same text in one
/// function take the entries in the order they are written.
fn lookup(file: []const u8, func: []const u8, text: []const u8) ?[]const u8 {
    for (entries) |*e| {
        if (e.used or !u.eql(e.file, file) or !u.eql(e.func, func) or !u.eql(e.text, text)) continue;
        e.used = true;
        if (forget_all) return null;
        for (forget_fns) |n| if (u.eql(n, func)) return null;
        return e.code;
    }
    return null;
}

// ---- putting the code where the `@` line was -----------------------------------------

/// Replace the `@` lines of one parsed file by their stored Yum code. A line
/// without code, or whose code can't be used, stays as it is.
pub fn expand(f: *ast.File, file_path: []const u8, d: *ast.Diags) void {
    var fns: std.ArrayList(ast.Fn) = .empty;
    var lets: std.ArrayList(ast.Let) = .empty;
    var types: std.ArrayList(ast.TypeDecl) = .empty;
    var consts: std.ArrayList(ast.Const) = .empty;
    for (f.fills) |it| {
        var site: Site = .{ .file = file_path, .func = "", .text = it.text, .line = it.line, .col = it.col };
        site.code = lookup(file_path, "", it.text);
        if (site.code) |code| {
            if (declarations(code, &site)) |pf| {
                for (pf.fns) |x| u.append(ast.Fn, &fns, x);
                for (pf.lets) |x| u.append(ast.Let, &lets, x);
                for (pf.types) |x| u.append(ast.TypeDecl, &types, x);
                for (pf.consts) |x| u.append(ast.Const, &consts, x);
            } else d.err("E048", it.line, it.col, u.fmt("the Yum code written for this `@` line can't be used: {s}", .{site.problem.?}));
        }
        u.append(Site, &sites, site);
    }
    for (f.fns) |*fun| fun.body = expandBlock(fun.body, file_path, fun.name, d);
    if (fns.items.len + lets.items.len + types.items.len + consts.items.len == 0) return;
    f.fns = std.mem.concat(u.gpa, ast.Fn, &.{ f.fns, fns.items }) catch u.oom();
    f.lets = std.mem.concat(u.gpa, ast.Let, &.{ f.lets, lets.items }) catch u.oom();
    f.types = std.mem.concat(u.gpa, ast.TypeDecl, &.{ f.types, types.items }) catch u.oom();
    f.consts = std.mem.concat(u.gpa, ast.Const, &.{ f.consts, consts.items }) catch u.oom();
}

fn expandBlock(stmts: []const ast.Stmt, file_path: []const u8, func: []const u8, d: *ast.Diags) []ast.Stmt {
    var out: std.ArrayList(ast.Stmt) = .empty;
    for (stmts) |s0| {
        var s = s0;
        switch (s) {
            .intent => |*it| {
                if (it.fill) {
                    var site: Site = .{ .file = file_path, .func = func, .text = it.text, .line = it.line, .col = it.col };
                    site.code = lookup(file_path, func, it.text);
                    var done = false;
                    if (site.code) |code| {
                        if (statements(code, &site)) |body| {
                            for (body) |b| u.append(ast.Stmt, &out, b);
                            done = true;
                        } else d.err("E048", it.line, it.col, u.fmt("the Yum code written for this `@` line can't be used: {s}", .{site.problem.?}));
                    }
                    u.append(Site, &sites, site);
                    if (done) continue;
                } else it.children = expandBlock(it.children, file_path, func, d);
            },
            .@"if" => |*x| {
                x.then = expandBlock(x.then, file_path, func, d);
                if (x.else_body) |eb| x.else_body = expandBlock(eb, file_path, func, d);
            },
            .@"while" => |*x| x.body = expandBlock(x.body, file_path, func, d),
            .@"for" => |*x| x.body = expandBlock(x.body, file_path, func, d),
            .@"defer" => |*x| x.body = expandBlock(x.body, file_path, func, d),
            .match => |*m| {
                const cases = u.gpa.dupe(ast.Case, m.cases) catch u.oom();
                for (cases) |*cs| cs.body = expandBlock(cs.body, file_path, func, d);
                m.cases = cases;
            },
            else => {},
        }
        u.append(ast.Stmt, &out, s);
    }
    return out.items;
}

fn firstError(d: ast.Diags) ?ast.Diag {
    for (d.list.items) |x| if (x.severity == .err) return x;
    return null;
}

const only_code = "it must be plain Yum code: no `|`, `@`, `§` or `~` lines, no `explicit` blocks and no prose conditions or laws";

/// The statements `code` is, placed on the `@` line. Null (and `site.problem`)
/// when it isn't statements and nothing else.
fn statements(code: []const u8, site: *Site) ?[]ast.Stmt {
    var d: ast.Diags = .{};
    const pf = parser.parse("fill", u.fmt("yum_fill {{\n{s}\n}}\n", .{code}), &d);
    if (firstError(d)) |e| {
        site.problem = u.fmt("line {d} of it: {s}", .{ @max(e.line, 2) - 1, e.msg });
        return null;
    }
    if (pf.fns.len != 1 or pf.lets.len + pf.types.len + pf.consts.len + pf.imports.len + pf.attrs.len + pf.fills.len != 0) {
        site.problem = "inside a function it must be statements only; functions and types are declared by an `@` line at the top level";
        return null;
    }
    const body = pf.fns[0].body;
    var w: Walk = .{ .line = site.line, .col = site.col };
    walk([]ast.Stmt, @constCast(&body), &w);
    if (w.prose) {
        site.problem = only_code;
        return null;
    }
    return body;
}

/// The declarations `code` is, placed on the `@` line.
fn declarations(code: []const u8, site: *Site) ?ast.File {
    var d: ast.Diags = .{};
    var pf = parser.parse("fill", code, &d);
    if (firstError(d)) |e| {
        site.problem = u.fmt("line {d} of it: {s}", .{ e.line, e.msg });
        return null;
    }
    if (pf.imports.len + pf.attrs.len + pf.fills.len != 0) {
        site.problem = "at the top level it must be declarations only (functions, types, constants, globals): no `import`, `~` or `@` lines";
        return null;
    }
    if (pf.fns.len + pf.lets.len + pf.types.len + pf.consts.len == 0) {
        site.problem = "it declares nothing";
        return null;
    }
    var w: Walk = .{ .line = site.line, .col = site.col };
    walk([]ast.Fn, &pf.fns, &w);
    walk([]ast.Let, &pf.lets, &w);
    walk([]ast.TypeDecl, &pf.types, &w);
    walk([]ast.Const, &pf.consts, &w);
    if (w.prose) {
        site.problem = only_code;
        return null;
    }
    return pf;
}

const Walk = struct {
    line: u32,
    col: u32,
    /// Something in it is not code.
    prose: bool = false,
};

/// Go through everything under `v`: move it to the `@` line (the code has no
/// lines of its own in the source, so diagnostics point at the line that asked
/// for it), and note anything that is left to the AI.
fn walk(comptime T: type, v: *T, w: *Walk) void {
    if (T == ast.Intent or T == ast.Hint or T == ast.Explicit or T == ast.Attr) w.prose = true;
    if (T == ast.Cond) {
        if (v.* == .prose) w.prose = true;
    }
    if (T == ast.Law) {
        if (v.expr == null) w.prose = true;
    }
    switch (@typeInfo(T)) {
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, FieldType| {
            const is_line = comptime (std.mem.eql(u8, name, "line") or std.mem.eql(u8, name, "end_line"));
            const is_col = comptime std.mem.eql(u8, name, "col");
            if (FieldType == u32 and is_line) {
                @field(v, name) = w.line;
            } else if (FieldType == u32 and is_col) {
                @field(v, name) = w.col;
            } else walk(FieldType, &@field(v, name), w);
        },
        .@"union" => |info| {
            if (info.tag_type == null) return;
            switch (v.*) {
                inline else => |*x| walk(@TypeOf(x.*), x, w),
            }
        },
        .optional => |info| {
            if (v.*) |*x| walk(info.child, x, w);
        },
        .pointer => |info| switch (info.size) {
            .one => walk(info.child, @constCast(v.*), w),
            .slice => {
                if (info.child == u8) return;
                for (@constCast(v.*)) |*x| walk(info.child, x, w);
            },
            else => {},
        },
        else => {},
    }
}

// ---- asking the AI -------------------------------------------------------------------

/// How many `@` lines have no Yum code yet.
pub fn pending() usize {
    var n: usize = 0;
    for (sites.items) |s| {
        if (s.code == null) n += 1;
    }
    return n;
}

/// The errors on the line of an `@` that has code: its code doesn't compile.
fn errorsOf(s: Site, d: ast.Diags) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (s.code == null) return out.items;
    for (d.list.items) |x| {
        if (x.severity == .err and x.line == s.line) u.append([]const u8, &out, u.fmt("{s}: {s}", .{ x.code, x.msg }));
    }
    return out.items;
}

/// How many `@` lines have Yum code that doesn't compile.
pub fn broken(d: ast.Diags) usize {
    var n: usize = 0;
    for (sites.items) |s| {
        if (errorsOf(s, d).len > 0) n += 1;
    }
    return n;
}

/// Is there something for the AI to write? Not while the source has a syntax
/// error of its own: that is fixed by hand, and asking first would be waste.
pub fn wanted(d: ast.Diags) bool {
    if (pending() + broken(d) == 0) return false;
    for (d.list.items) |x| {
        if (x.severity != .err or !(u.eql(x.code, "E001") or u.eql(x.code, "E034"))) continue;
        var on_site = false;
        for (sites.items) |s| {
            if (s.line == x.line) on_site = true;
        }
        if (!on_site) return false;
    }
    return true;
}

fn where(s: Site) []const u8 {
    const src = ast.sourceOf(s.line);
    return u.fmt("{s}:{d}", .{ s.file, if (src) |x| s.line - x.base else s.line });
}

const system_prompt =
    \\You write Yum code. Yum is a small, strictly typed, C-like language. The compiler
    \\yumc compiles exactly what you write, so it must be valid Yum and nothing else.
    \\
    \\You get a Yum project and a list of FILLs. Each FILL is an `@` line: a request in
    \\plain language, to be replaced by Yum code that does what it says.
    \\
    \\- A FILL of kind "statements" is inside a function. Write the statements that take
    \\  the place of the line. They see the function's parameters, the locals declared
    \\  above the line, and every global, constant, type and function of the project.
    \\  Statements only: no function or type declarations.
    \\- A FILL of kind "declarations" is at the top level. Write functions, structs,
    \\  enums, unions, constants or globals. No `import`. Write `main` only if asked to.
    \\
    \\Reply with exactly this for every FILL, and nothing else (no Markdown fences):
    \\
    \\=== FILL 1
    \\<Yum code>
    \\=== END
    \\
    \\Rules:
    \\- Plain code only. Never write a `|`, `@`, `§` or `~` line, `explicit` or `law`.
    \\  `//` comments are fine.
    \\- Use what the project already has; call its functions instead of rewriting them.
    \\- Do exactly what the text asks, no more.
    \\- The compiler is strict. An unused local, an ignored return value, a reused name
    \\  and a type mismatch are all errors.
    \\
    \\Yum in short:
    \\
    \\Statements end with `;`. Blocks use `{ }` and take no `;`. `else` goes on the line
    \\of the closing brace: `} else {`, `} else if x {`. Conditions take no parentheses.
    \\
    \\Types: `int` (any integer), `i8 i16 i32 i64 u8 u16 u32 u64`, `float`, `bool`,
    \\`str`, `[T]` (a list), `?T` (may be `null`), `!T` (a return type: can fail), and
    \\the names of structs, enums and unions.
    \\
    \\Functions: the return type comes first and is left out when nothing is returned.
    \\    int add(int a, int b) {
    \\        return a + b;
    \\    }
    \\    greet(str who) {
    \\        print("Hello,", who);
    \\    }
    \\`return;` leaves a function that returns nothing. A function with a return type
    \\must return a value on every path. A value alone on a line does nothing.
    \\A function that calls one returning `!T` must return `!T` itself.
    \\
    \\Locals: `x := 3;` (type inferred), `int x = 3;`, `limit :: 10;` (a constant).
    \\Assign with `=`, `+=`, `-=`, `*=`, `/=`, `%=`, `x++;`, `x--;`. Parameters,
    \\constants and loop variables can't be assigned: copy first (`n := param;`).
    \\A name can't be reused or shadowed: not another local, parameter, global,
    \\function or type. Every local must be used. A call whose value is not used is an
    \\error: bind it, or discard it with `_ = f();`.
    \\
    \\Control flow:
    \\    if hp <= 0 { ... } else if hp < 10 { ... } else { ... }
    \\    if value := maybe { ... }        // maybe is a ?T; value is the T inside
    \\    while hp > 0 { ... }             // `while true {` until `break;`
    \\    for item in list { ... }
    \\    for i in 0..n { ... }            // 0 to n - 1
    \\    for 3 { ... }                    // repeat; no loop variable
    \\    break;  continue;
    \\    match loot {                     // an enum or union value; every variant, or `else`
    \\        coins(n) { gold += n; }      // binds a union variant's value
    \\        nothing { }
    \\        else { }
    \\    }
    \\A loop variable must be used; if it isn't needed write `for n {`.
    \\
    \\Operators: `+ - * / %`, `== != < <= > >=`, `and` / `&&`, `or` / `||`, `not` / `!`,
    \\`& ^ << >>` (put them in parentheses next to other operators), `a orelse b` (the
    \\value of a `?T`, or `b`; in parentheses next to other operators). `|` is not an
    \\operator. Comparisons don't chain. Nothing converts by itself: `float(i)`,
    \\`int(f)`, `str(x)`; `int` and `float` don't mix, except an integer literal where
    \\a float is wanted. `+` joins two `str`: `"hp: " + str(hp)`. `==` works on
    \\numbers, bool, str and enums, not on structs, unions or lists.
    \\
    \\Declarations (top level):
    \\    MAX_HP :: 100;                   // constant; `int MAX_HP :: 100;`
    \\    int turns = 0;                   // global variable
    \\    enum Color { red, green }
    \\    struct Hero {
    \\        str name
    \\        int hp = MAX_HP              // fields: one per line, no `;`
    \\        [Item] bag
    \\    }
    \\    union Loot {
    \\        int coins
    \\        nothing
    \\    }
    \\Values: `Hero{ name: "Ayla", hp: 3 }` (fields with a default may be left out),
    \\`hero.name`, `Color.red`, `Loot.coins(25)`, `Loot.nothing`, `[1, 2, 3]`, `[]`
    \\(needs a declared type: `[int] xs = [];`), `xs[i]`, `null` (`?int x = null;`).
    \\Something from a file imported as `abc` is written `abc.name`.
    \\
    \\Builtins:
    \\- `print(a, b, ...)`: str, numbers, bool and enum values, separated by spaces.
    \\- `len(x)` or `x.len` (list or str), `min(a, b)`, `max(a, b)`, `abs(x)`,
    \\  `assert(cond)`, `float(i)`, `int(f)`, `str(x)`.
    \\- Lists: `append(list, v)`, `insert(list, i, v)`, `remove(list, i)`, `pop(list)`,
    \\  `clear(list)`, `reverse(list)`, `sort(list)`, `contains(list, v)` (bool),
    \\  `find(list, v)` (`?int`). Those that change the list need a local or global
    \\  list, not a parameter.
    \\- Text: `contains(s, part)`, `starts_with(s, part)`, `ends_with(s, part)`,
    \\  `find(s, part)` (`?int`), `slice(s, from, to)`, `split(s, sep)` (`[str]`),
    \\  `join(parts, sep)`, `trim(s)`, `upper(s)`, `lower(s)`, `replace(s, old, new)`,
    \\  `repeat(s, n)`, `to_int(s)` (`?int`), `to_float(s)` (`?float`).
    \\- Files (those marked `!` can fail): `read_file(path)` (`!str`),
    \\  `write_file(path, text)` (`!void`), `append_file(path, text)` (`!void`),
    \\  `delete_file(path)` (`!void`), `file_exists(path)` (bool),
    \\  `list_folder(path)` (`![str]`), `make_folder(path)` (`!void`),
    \\  `delete_folder(path)` (`!void`).
    \\
;

/// The `@` lines the AI is asked about now: those without code, and those
/// whose code doesn't compile.
fn targets(d: ast.Diags) []const usize {
    var out: std.ArrayList(usize) = .empty;
    for (sites.items, 0..) |s, i| {
        if (s.code == null or errorsOf(s, d).len > 0) u.append(usize, &out, i);
    }
    return out.items;
}

/// A line of Yum split into its indentation, its code and its `//` comment.
const Parts = struct { indent: []const u8, code: []const u8, rest: []const u8 };
fn parts(line: []const u8) Parts {
    const body = std.mem.trimStart(u8, line, " \t");
    const end = std.mem.indexOf(u8, body, "//") orelse body.len;
    const code = std.mem.trimEnd(u8, body[0..end], " \t");
    return .{ .indent = line[0 .. line.len - body.len], .code = code, .rest = body[code.len..] };
}

/// The AI reads and writes the words it knows: `<- v;` is shown as
/// `return v;`, `<-` as `return;`, `X` as `break;` and `U` as `continue;`.
fn toWords(line: []const u8) []const u8 {
    const p = parts(line);
    const word = if (u.eql(p.code, "X")) "break;" else if (u.eql(p.code, "U")) "continue;" else if (u.eql(p.code, "<-")) "return;" else {
        if (!u.startsWith(p.code, "<-")) return line;
        return u.fmt("{s}return {s}{s}", .{ p.indent, u.trim(p.code[2..]), p.rest });
    };
    return u.fmt("{s}{s}{s}", .{ p.indent, word, p.rest });
}

/// The other way, for the code the AI wrote.
fn fromWords(line: []const u8) []const u8 {
    const p = parts(line);
    const bare = std.mem.trimEnd(u8, p.code, " \t;");
    const sym = if (u.eql(bare, "break")) "X" else if (u.eql(bare, "continue")) "U" else if (u.eql(bare, "return")) "<-" else {
        if (!u.startsWithWord(p.code, "return")) return line;
        return u.fmt("{s}<- {s}{s}", .{ p.indent, u.trim(p.code["return".len..]), p.rest });
    };
    return u.fmt("{s}{s}{s}", .{ p.indent, sym, p.rest });
}

fn indented(out: *u.Str, code: []const u8) void {
    for (u.splitLines(code)) |l| u.putf(out, "    {s}\n", .{toWords(l)});
}

fn prompt(file: ast.File, d: ast.Diags, want: []const usize) []const u8 {
    var out: u.Str = .empty;
    u.put(&out, "# The project\n");
    for (ast.sources) |s| {
        u.putf(&out, "\n## {s}\n", .{s.path});
        for (file.lines[s.base .. s.base + s.count], 1..) |l, n| u.putf(&out, "{d:>4}  {s}\n", .{ n, toWords(std.mem.trimEnd(u8, l, " \t\r")) });
    }
    var shown = false;
    for (sites.items, 0..) |s, i| {
        if (std.mem.indexOfScalar(usize, want, i) != null) continue;
        if (!shown) u.put(&out, "\n# `@` lines that already have their code (part of the project)\n");
        shown = true;
        u.putf(&out, "\n{s}: @ {s}\n", .{ where(s), s.text });
        indented(&out, s.code.?);
    }
    u.put(&out, "\n# To write\n");
    for (want, 1..) |i, n| {
        const s = sites.items[i];
        if (s.func.len == 0) {
            u.putf(&out, "\n## FILL {d}: {s}, at the top level (declarations)\n", .{ n, where(s) });
        } else u.putf(&out, "\n## FILL {d}: {s}, in the function `{s}` (statements)\n", .{ n, where(s), s.func });
        u.putf(&out, "@ {s}\n", .{s.text});
        const errs = errorsOf(s, d);
        if (errs.len == 0) continue;
        u.put(&out, "\nThe code below was written for it, and the compiler rejects it. Write it again so that it compiles:\n");
        indented(&out, s.code.?);
        u.put(&out, "The compiler says:\n");
        for (errs) |e| u.putf(&out, "- {s}\n", .{e});
    }
    return out.items;
}

/// The code of each FILL in the reply; null where the reply has none.
fn parseReply(reply: []const u8, n: usize) []?[]const u8 {
    const out = u.gpa.alloc(?[]const u8, n) catch u.oom();
    @memset(out, null);
    var cur: ?usize = null;
    var buf: u.Str = .empty;
    for (u.splitLines(reply)) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        const t = u.trim(line);
        if (u.startsWith(t, "```")) continue;
        if (!u.startsWith(t, "=== FILL") and !u.startsWith(t, "=== END")) {
            if (cur != null) u.putf(&buf, "{s}\n", .{fromWords(line)});
            continue;
        }
        keep(out, cur, buf.items);
        buf = .empty;
        cur = null;
        if (u.startsWith(t, "=== FILL")) {
            const num = std.mem.trim(u8, t["=== FILL".len..], " \t=:");
            const k = std.fmt.parseInt(usize, num, 10) catch 0;
            if (k > 0) cur = k - 1;
        }
    }
    // a reply that was not closed with `=== END`
    keep(out, cur, buf.items);
    return out;
}

fn keep(out: []?[]const u8, cur: ?usize, text: []const u8) void {
    const c = cur orelse return;
    const code = std.mem.trim(u8, text, "\n");
    if (c < out.len and u.trim(code).len > 0) out[c] = u.dupe(code);
}

fn label(want: []const usize) []const u8 {
    return u.fmt("writing Yum for {d} `@` line(s)", .{want.len});
}

/// `yumc build --dry-run`: what would be sent.
pub fn dryRun(cfg: Config, file: ast.File, d: ast.Diags) void {
    const want = targets(d);
    const user = prompt(file, d, want);
    u.print("{s} dry run: {s} would go to {s} first (~{s} tokens, of which ~{s} are the description of Yum). Their code is then compiled by yumc; run the build to see what the `|` lines cost.\n\n{s}\n", .{
        u.cyan("yumc:"),
        label(want),
        cfg.model,
        backend.kilo((system_prompt.len + user.len) / 4),
        backend.kilo(system_prompt.len / 4),
        user,
    });
}

/// Ask the AI for the Yum code of every `@` line that needs it, and write
/// `yum.fill`. The program must be loaded again afterwards. `again` is false
/// for the first try of a build.
pub fn ask(cfg: Config, file: ast.File, d: ast.Diags, again: bool) !void {
    const want = targets(d);
    if (want.len == 0) return;
    const effort = if (again or u.eql(cfg.first_effort, "off")) cfg.effort else cfg.first_effort;
    const reply = try backend.generate(cfg, .{
        .model = cfg.model,
        .effort = effort,
        .system = system_prompt,
        .user = prompt(file, d, want),
        .label = if (again) u.fmt("{s} again (the first try didn't compile)", .{label(want)}) else label(want),
    });
    const codes = parseReply(reply, want.len);
    var got: usize = 0;
    for (want, codes) |i, code| if (code) |c| {
        sites.items[i].code = c;
        got += 1;
    };
    try u.writeFile(path, storeText());
    // the next load reads what was written, and nothing is forgotten twice
    loaded = false;
    forget(false, &.{});
    u.print("{s} the AI wrote Yum for {d} of {d} `@` line(s); it is kept in {s}\n", .{ u.cyan("yumc:"), got, want.len, path });
}

/// After a failed build: show the code of the `@` lines the errors are in,
/// since the source only shows the prose.
pub fn explain(d: ast.Diags) void {
    for (sites.items) |s| {
        const code = s.code orelse {
            u.print("{s} {s}: no Yum code was written for `@ {s}`\n", .{ u.red("error:"), where(s), s.text });
            continue;
        };
        if (errorsOf(s, d).len == 0) continue;
        u.print("{s} the Yum code for the `@` line at {s} (in {s}) is:\n", .{ u.cyan("yumc:"), where(s), path });
        for (u.splitLines(code)) |l| u.print("    {s}\n", .{u.dim(l)});
    }
}

// ---- tests ---------------------------------------------------------------------------

test "the store is read back as it was written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    sites = .empty;
    u.append(Site, &sites, .{ .file = "my lib/a.yum", .func = "main", .text = "print 1 to 3 | twice", .line = 4, .col = 5, .code = "for i in 1..4 {\n    print(i);\n}" });
    u.append(Site, &sites, .{ .file = "a.yum", .func = "", .text = "a struct", .line = 9, .col = 1, .code = "struct P {\n    int x\n}" });
    u.append(Site, &sites, .{ .file = "a.yum", .func = "f", .text = "not written yet", .line = 12, .col = 5 });
    const got = readStore(storeText());
    try T.expectEqual(@as(usize, 2), got.len);
    try T.expectEqualStrings("my lib/a.yum", got[0].file);
    try T.expectEqualStrings("main", got[0].func);
    try T.expectEqualStrings("print 1 to 3 | twice", got[0].text);
    try T.expectEqualStrings("for i in 1..4 {\n    print(i);\n}", got[0].code);
    try T.expectEqualStrings("", got[1].func);
    try T.expectEqualStrings("struct P {\n    int x\n}", got[1].code);
}

test "an `@` line becomes its Yum code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const src =
        \\@ a function that doubles a number
        \\main {
        \\    n := 2;
        \\    if n > 1 {
        \\        @ print n doubled
        \\    }
        \\    @ say goodbye
        \\    @ something nobody wrote
        \\}
    ;
    var stored = [_]Entry{
        .{ .file = "t.yum", .func = "", .text = "a function that doubles a number", .code = "int twice(int x) {\n    <- x * 2;\n}" },
        .{ .file = "t.yum", .func = "main", .text = "print n doubled", .code = "d := twice(n);\nprint(d);" },
        .{ .file = "t.yum", .func = "main", .text = "say goodbye", .code = "| say goodbye" },
    };
    entries = &stored;
    loaded = true;
    forget(false, &.{});
    begin();
    var d: ast.Diags = .{};
    var f = parser.parse("t.yum", src, &d);
    try T.expectEqual(@as(usize, 0), d.errorCount());
    try T.expectEqual(@as(usize, 1), f.fills.len);
    expand(&f, "t.yum", &d);

    try T.expectEqual(@as(usize, 4), sites.items.len);
    try T.expectEqual(@as(usize, 1), pending());
    // the function is there, on the line that asked for it
    try T.expectEqual(@as(usize, 2), f.fns.len);
    try T.expectEqualStrings("twice", f.fns[1].name);
    try T.expectEqual(@as(u32, 1), f.fns[1].line);
    // the statements took the place of the line
    const then = f.fns[0].body[1].@"if".then;
    try T.expectEqual(@as(usize, 2), then.len);
    try T.expectEqualStrings("d", then[0].bind.name);
    try T.expectEqual(@as(u32, 5), then[0].bind.line);
    try T.expectEqual(@as(u32, 5), then[1].call.line);
    // prose is not Yum code: the line stays, with an error
    try T.expectEqual(@as(usize, 1), d.errorCount());
    try T.expectEqualStrings("E048", d.list.items[0].code);
    try T.expect(f.fns[0].body[2].intent.fill);
    try T.expectEqual(@as(usize, 1), broken(d));
    // and the one without code is still an `@` line
    try T.expect(f.fns[0].body[3].intent.fill);

    // --redo=main: the lines of main are asked for again
    forget(false, &.{"main"});
    begin();
    var d2: ast.Diags = .{};
    var f2 = parser.parse("t.yum", src, &d2);
    expand(&f2, "t.yum", &d2);
    try T.expectEqual(@as(usize, 3), pending());
    try T.expectEqual(@as(usize, 2), f2.fns.len);
    forget(false, &.{});
    loaded = false;
    entries = &.{};
}

test "the reply is split into its fills" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const reply =
        \\=== FILL 1
        \\```yum
        \\for 3 {
        \\    print("hi");
        \\}
        \\```
        \\=== END
        \\
        \\=== FILL 3 ===
        \\x := 1;
        \\print(x);
    ;
    const got = parseReply(reply, 3);
    try T.expectEqualStrings("for 3 {\n    print(\"hi\");\n}", got[0].?);
    try T.expect(got[1] == null);
    try T.expectEqualStrings("x := 1;\nprint(x);", got[2].?);
}

test "the AI reads and writes words for `<-`, `X` and `U`" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    try T.expectEqualStrings("    return a + b;", toWords("    <- a + b;"));
    try T.expectEqualStrings("    return; // done", toWords("    <- // done"));
    try T.expectEqualStrings("        break;", toWords("        X"));
    try T.expectEqualStrings("continue;", toWords("U"));
    try T.expectEqualStrings("    X := 3;", toWords("    X := 3;"));
    try T.expectEqualStrings("    <- a + b;", fromWords("    return a + b;"));
    try T.expectEqualStrings("    <- \"http://x\";", fromWords("    return \"http://x\";"));
    try T.expectEqualStrings("    <-", fromWords("    return;"));
    try T.expectEqualStrings("    X // leave", fromWords("    break; // leave"));
    try T.expectEqualStrings("    U", fromWords("    continue;"));
    try T.expectEqualStrings("    returned := 1;", fromWords("    returned := 1;"));
}
