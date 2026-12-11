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
const canon = @import("canon.zig");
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
    /// The last line of the code right below the `@` line that it changes
    /// (ast.Intent.this_end); 0 when there is none.
    this_end: u32 = 0,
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
    ast.filled_lines = .empty;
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
                u.append(u32, &ast.filled_lines, it.line);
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
                    var site: Site = .{ .file = file_path, .func = func, .text = it.text, .line = it.line, .col = it.col, .this_end = it.this_end };
                    site.code = lookup(file_path, func, it.text);
                    var done = false;
                    if (site.code) |code| {
                        if (statements(code, &site)) |body| {
                            u.append(u32, &ast.filled_lines, it.line);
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

/// What a request holds, so the system prompt explains only that: a rule
/// about something the request can't use is paid for and never read. A second
/// try (the first didn't compile) gets everything.
const Needs = struct {
    /// FILLs inside a function
    stmts: bool = false,
    /// FILLs at the top level: they may declare anything
    decls: bool = false,
    /// a FILL that rewrites the code below it
    about: bool = false,
    mood: bool = false,
    /// `$name` in a text
    refs: bool = false,
    /// function bodies shown as `{ ... }`
    cut: bool = false,
    /// the project has structs, enums, unions or classes
    types: bool = false,
    /// ... enums or unions: `match`
    variants: bool = false,
    /// ... classes: objects
    objects: bool = false,
    imports: bool = false,
    /// the text is about files
    files: bool = false,

    const everything: Needs = .{ .refs = true, .stmts = true, .decls = true, .about = true, .mood = true, .cut = true, .types = true, .variants = true, .objects = true, .imports = true, .files = true };

    fn of(file: ast.File, want: []const usize, user: []const u8, again: bool) Needs {
        // code that was rejected: the whole description, whatever it may have missed
        for (want) |i| if (sites.items[i].code != null) return everything;
        if (again) return everything;
        var n: Needs = .{};
        for (want) |i| {
            const s = sites.items[i];
            if (s.func.len == 0) n.decls = true else n.stmts = true;
            if (s.this_end > s.line) n.about = true;
            if (std.mem.indexOfScalar(u8, s.text, '$') != null) n.refs = true;
        }
        n.mood = std.mem.indexOf(u8, user, "\nMood") != null;
        n.cut = std.mem.indexOf(u8, user, cut_body) != null;
        n.imports = ast.sources.len > 1;
        for (file.types) |t| {
            if (t.anon) continue;
            n.types = true;
            if (t.kind == .@"enum" or t.kind == .@"union") n.variants = true;
            if (t.kind == .class) n.objects = true;
        }
        // new types can only come from a FILL at the top level
        if (n.decls) {
            n.types = true;
            n.variants = true;
            n.objects = true;
        }
        const lower = std.ascii.allocLowerString(u.gpa, user) catch u.oom();
        for (file_words) |w| if (canon.mentionsWord(lower, w)) {
            n.files = true;
        };
        if (std.mem.indexOf(u8, user, "_file(") != null or std.mem.indexOf(u8, user, "_folder(") != null) n.files = true;
        return n;
    }
};

/// Words that mean the code may want the file builtins.
const file_words = [_][]const u8{
    "file",   "files",  "folder", "folders",   "directory", "disk",  "save",  "saves", "saved", "load", "loads",
    "loaded", "read",   "reads",  "write",     "writes",    "store", "stored", "log",  "path",  "persist",
    "export", "import", "txt",    "highscore", "highscores",
};

/// What a function body that the FILLs don't need is shown as.
const cut_body = "{ ... }";

/// The rules for writing Yum, and the part of Yum this request can use.
fn systemPrompt(n: Needs) []const u8 {
    var s: u.Str = .empty;
    u.put(&s,
        \\You write Yum code. Yum is a small, strictly typed, C-like language. The compiler
        \\yumc compiles exactly what you write, so it must be valid Yum and nothing else.
        \\
        \\You get a Yum project and FILLs: requests in plain language, each marked in the
        \\code by a `>>> FILL n: text` line. You write the Yum code that does what it says.
        \\
    );
    if (n.stmts) u.put(&s,
        \\- A FILL inside a function is statements, which take the place of its line. They
        \\  see the function's parameters, the locals declared above the line, and every
        \\  global, constant, type and function of the project (in a method: the class's
        \\  fields and methods by their bare names). No function or type declarations.
        \\
    );
    if (n.about) u.put(&s,
        \\- Code between the line and `<<< FILL n` is what the FILL is about ("make this
        \\  faster"): what you write replaces the line and that code. Write the whole new
        \\  version: change what the text asks and keep the rest.
        \\
    );
    if (n.decls) u.put(&s,
        \\- A FILL at the top level is declarations: functions, structs, enums, unions,
        \\  classes, constants or globals. No `import`. Write `main` only if asked to.
        \\
    );
    u.put(&s,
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
        \\
    );
    if (n.refs) u.put(&s, "- `$name` in a FILL's text is that exact variable, function or type of the project.\n");
    if (n.cut) u.putf(&s, "- `{s}` is a function body left out to save space; you never need it.\n", .{cut_body});
    if (n.mood) u.put(&s,
        \\- When a FILL has a Mood, write it in that mood: names, messages and flavour fit
        \\  it (the text still decides what it does).
        \\
    );
    u.put(&s,
        \\- Errors: a type mismatch, an ignored return value, an unknown name, and a local
        \\  or parameter with the name of another local, parameter, global, function, type
        \\  or (in a method) member. Warnings (avoid them): an unused local or parameter
    );
    u.put(&s, if (n.decls) ",\n  a method that never uses its object.\n" else ".\n");
    u.put(&s,
        \\
        \\Yum in short:
        \\
        \\Statements end with `;`. Blocks use `{ }` and take no `;`. `else` goes on the line
        \\of the closing brace: `} else {`, `} else if x {`. Conditions take no parentheses.
        \\
        \\Types: `int` (any integer), `i8 i16 i32 i64 u8 u16 u32 u64`, `float`, `bool`,
        \\`str`, `[T]` (a list), `?T` (may be `null`), `!T` (a return type: can fail), and
        \\the names of structs, enums, unions and classes.
        \\
        \\
    );
    if (n.decls) u.put(&s,
        \\Functions: the return type comes first and is left out when nothing is returned;
        \\`?` lets yumc work it out from what is returned.
        \\    int add(int a, int b) {
        \\        return a + b;
        \\    }
        \\    ? twice(int x) {
        \\        x * 2;                       // the last line of a function returns its value
        \\    }
        \\    greet(str who, int times := 1) { // a default: calls may leave it out
        \\        for times {
        \\            print("Hello,", who);
        \\        }
        \\    }
        \\Parameters are copies the function may change (`int x`); `int x::` can't be
        \\changed. Defaults come last: `int x := 2` (changeable) or `int x :: 2`.
        \\`return;` leaves a function that returns nothing. A function with a return type
        \\returns a value on every path (`return v;`, or its value on the last line). A value
        \\alone on any other line is an error. A function that calls one returning `!T` must
        \\return `!T` itself.
        \\
        \\
    ) else u.put(&s,
        \\Functions: the return type comes first (`int add(int a, int b) {`); without one
        \\nothing is returned, and `return;` leaves it. With one, every path returns a value:
        \\`return v;`, or the value alone on the function's last line. A value alone on any
        \\other line is an error. A parameter written `int x::` can't be changed. Only a
        \\function that returns `!T` may call one that returns `!T`.
        \\
        \\
    );
    u.put(&s,
        \\Locals: `x := 3;` (type inferred), `int x = 3;`, `int x;` (starts at its zero
        \\value: 0, "", false, an empty list), `limit :: 10;` (a constant). Assign with
        \\`=`, `+=`, `-=`, `*=`, `/=`, `%=`, `x++;`, `x--;`. Constants and loop variables
        \\can't be assigned. `_ = f();` throws a value away. A call whose value is not used
        \\is an error: bind it, return it or throw it away.
        \\
        \\Control flow:
        \\    if hp <= 0 { ... } else if hp < 10 { ... } else { ... }
        \\    if value := maybe { ... }        // maybe is a ?T; value is the T inside
        \\    while hp > 0 { ... }             // `while true {` until `break;`
        \\    for item in list { ... }
        \\    for i, item in list { ... }      // i counts from 0
        \\    for i in 0..n { ... }            // 0 to n - 1
        \\    for 3 { ... }                    // repeat; no loop variable
        \\    break;  continue;
        \\
    );
    if (n.objects) u.put(&s, "    defer free node;                 // runs where the block ends\n");
    if (n.variants) u.put(&s,
        \\    match loot {                     // an enum or union value; every variant, or `else`
        \\        coins(n) {                   // binds a union variant's value
        \\            gold += n;
        \\        }
        \\        else {
        \\        }
        \\    }
        \\A case's block is never on one line: `{` ends the case line and `}` has a line of its own.
        \\
    );
    u.put(&s,
        \\
        \\Operators: `+ - * / %`, `== != < <= > >=`, `and` / `&&`, `or` / `||`, `not` / `!`,
        \\`& ^ << >>` (put them in parentheses next to other operators), `a orelse b` (the
        \\value of a `?T`, or `b`; in parentheses next to other operators). `|` is not an
        \\operator. Comparisons don't chain. `int` and `float` don't mix (convert with
        \\`float(i)` / `int(f)`), except an integer literal where a float is wanted. Two
        \\different sized integers mix as a type that holds both (`i32(x)` says which).
        \\`==` works on numbers, bool, str, enums and objects (the same object), not on
        \\structs, unions or lists.
        \\
        \\Text: `"..."` or `'...'` (`\n`, `\t`, `\"`, `\'`); a string may go on over several
        \\lines. Values written next to each other are joined into one string, with nothing
        \\added between them, and numbers, bools and enums are written as text:
        \\    print(hero.name " has " hp " hp");       // Ayla has 30 hp
        \\    line := 'it said "run"' "!";
        \\`a + b` also joins two `str`, and `str(x)` turns a value into text.
        \\
        \\
    );
    if (n.decls) u.put(&s,
        \\Declarations (top level):
        \\    MAX_HP :: 100;                   // constant; `int MAX_HP :: 100;`
        \\    int turns = 0;                   // global variable
        \\    enum Color { red, green }
        \\    struct Hero {
        \\        str name
        \\        int hp = MAX_HP              // fields: one per line or comma separated, no `;`
        \\        [Item] bag                   // lists start empty
        \\    }
        \\    struct Rect { int w, h }         // `h` is an int too
        \\    union Loot {
        \\        int coins
        \\        nothing
        \\    }
        \\    class Monster {                  // a struct with methods; its values are objects
        \\        str name
        \\        int hp
        \\        priv RAGE :: 3               // a class constant (`Monster.RAGE` outside); `priv`: only its methods
        \\        hit(int dmg) {
        \\            hp -= dmg;               // bare names are its fields and methods (self.hp)
        \\        }
        \\        bool dead() {
        \\            hp <= 0;
        \\        }
        \\    }
        \\
    );
    u.put(&s, "Values: ");
    if (n.types) u.put(&s, "`Hero{ name: \"Ayla\", hp: 3 }` or by place `Rect{ 3, 4 }` (left-out fields\ntake their default or zero value), `hero.name`,\n");
    if (n.variants) u.put(&s, "`Color.red` (an enum), `Loot.coins(25)` and `Loot.nothing` (a union),\n");
    u.put(&s,
        \\`[1, 2, 3]`, `[]` (needs a declared type: `[int] xs = [];`),
        \\`xs[i]`, `null` (`?int x = null;`). A record is a struct made on the spot:
        \\`r := {23, name: "x"};`, read as `r.name` or by place `r[0]`, `r[1]`.
        \\
    );
    if (n.imports) u.put(&s, "Something from a file imported as `abc` is written `abc.name`.\n");
    if (n.objects) u.put(&s,
        \\
        \\Objects (values of a class): `m := Monster{ name: "slime", hp: 9 };` makes one;
        \\`m.hit(3)` calls a method. Passing or storing an object shares it (it is a
        \\reference). An object that never leaves its block is freed by itself when the
        \\block ends; `free m;` frees one by hand and `destroy m;` frees it and every
        \\object it reaches.
        \\
    );
    u.put(&s,
        \\
        \\Builtins:
        \\- `print(a, b, ...)`: str, numbers, bool and enum values, separated by spaces.
        \\- `input("> ")`: shows the text, waits for the player to type a line and returns
        \\  it (a `str`, without the line break; "" when there is no more input).
        \\  `input()` shows nothing. Turn it into a number with `to_int(s)` (`?int`).
        \\- `len(x)` or `x.len` (list or str), `min(a, b)`, `max(a, b)`, `abs(x)`,
        \\  `assert(cond)`, `float(i)`, `int(f)`, `str(x)`, `i32(x)` and the other sizes.
        \\- Lists: `append(list, v)`, `insert(list, i, v)`, `remove(list, i)`, `pop(list)`,
        \\  `clear(list)`, `reverse(list)`, `sort(list)`, `contains(list, v)` (bool),
        \\  `find(list, v)` (`?int`).
        \\- Text: `contains(s, part)`, `starts_with(s, part)`, `ends_with(s, part)`,
        \\  `find(s, part)` (`?int`), `slice(s, from, to)`, `split(s, sep)` (`[str]`),
        \\  `join(parts, sep)`, `trim(s)`, `upper(s)`, `lower(s)`, `replace(s, old, new)`,
        \\  `repeat(s, n)`, `to_int(s)` (`?int`), `to_float(s)` (`?float`).
        \\
    );
    if (n.files) u.put(&s,
        \\- Files (those marked `!` can fail): `read_file(path)` (`!str`),
        \\  `write_file(path, text)` (`!void`), `append_file(path, text)` (`!void`),
        \\  `delete_file(path)` (`!void`), `file_exists(path)` (bool),
        \\  `list_folder(path)` (`![str]`), `make_folder(path)` (`!void`),
        \\  `delete_folder(path)` (`!void`).
        \\
    );
    return s.items;
}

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

/// How one line of a source file is shown to the AI.
const Shown = struct {
    /// Not shown: a body that was left out, the rest of an `@ ( ... )`.
    skip: bool = false,
    /// Shown in place of the line (may be several lines).
    sub: ?[]const u8 = null,
    /// A line added under it.
    after: ?[]const u8 = null,
};

fn indentOf(line: []const u8) []const u8 {
    return line[0 .. line.len - std.mem.trimStart(u8, line, " \t").len];
}

/// The last line of the `@` at `view[at]`: itself, or where its `( ... )` closes.
fn textEnd(view: []const []const u8, at: usize) usize {
    const t = u.trim(view[at]);
    const rest = if (t.len > 0) u.trim(t[1..]) else t;
    if (rest.len == 0 or rest[0] != '(') return at;
    var depth: i64 = 0;
    var k = at;
    while (k < view.len) : (k += 1) {
        for (if (k == at) rest else view[k]) |ch| {
            if (ch == '(') depth += 1 else if (ch == ')') depth -= 1;
        }
        if (depth <= 0) break;
    }
    return @min(k, view.len - 1);
}

/// The lines of code an `@` line changes (0-based, in its file); null when it changes none.
const Span = struct { from: usize, to: usize };
fn aboutSpan(s: Site, src: ast.Source, view: []const []const u8) ?Span {
    if (s.this_end <= s.line) return null;
    const from = textEnd(view, s.line - src.base - 1) + 1;
    const to = @min(@as(usize, s.this_end - src.base - 1), view.len - 1);
    return if (from <= to) .{ .from = from, .to = to } else null;
}

fn collectBinds(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Bind)) void {
    for (stmts) |st| switch (st) {
        .bind => |b| if (!b.isDiscard()) u.append(ast.Bind, out, b),
        .intent => |it| collectBinds(it.children, out),
        .@"if" => |x| {
            collectBinds(x.then, out);
            if (x.else_body) |eb| collectBinds(eb, out);
        },
        .@"while" => |x| collectBinds(x.body, out),
        .@"for" => |x| collectBinds(x.body, out),
        .@"defer" => |x| collectBinds(x.body, out),
        .match => |m| for (m.cases) |cs| collectBinds(cs.body, out),
        else => {},
    };
}

fn mentioned(view: []const []const u8, from: usize, to: usize, name: []const u8, except: usize) bool {
    var k = from;
    while (k <= to and k < view.len) : (k += 1) {
        if (k != except and canon.mentionsWord(view[k], name)) return true;
    }
    return false;
}

fn putNames(out: *u.Str, names: []const []const u8) void {
    for (names, 0..) |n, i| u.putf(out, "{s}`{s}`", .{ if (i > 0) ", " else "", n });
}

/// What the rest of the function expects of the code a FILL rewrites: the
/// locals only that code uses (dropping one leaves it unused), and the locals
/// it declares that the code after it needs.
fn aboutNotes(out: *u.Str, file: ast.File, s: Site, src: ast.Source, view: []const []const u8, span: Span) void {
    const f = file.findFn(s.func) orelse return;
    if (f.line <= src.base or f.end_line < f.line) return;
    const f_from: usize = f.line - src.base - 1;
    const f_to: usize = @min(@as(usize, f.end_line - src.base - 1), view.len - 1);
    var binds: std.ArrayList(ast.Bind) = .empty;
    collectBinds(f.body, &binds);
    var only: std.ArrayList([]const u8) = .empty;
    var needed: std.ArrayList([]const u8) = .empty;
    for (binds.items) |b| {
        if (b.line <= src.base) continue;
        const at: usize = b.line - src.base - 1;
        if (at < span.from) {
            if (!mentioned(view, span.from, span.to, b.name, at)) continue;
            const before = mentioned(view, f_from, span.from - 1, b.name, at);
            const later = mentioned(view, span.to + 1, f_to, b.name, at);
            if (!before and !later) u.append([]const u8, &only, b.name);
        } else if (at <= span.to) {
            if (mentioned(view, span.to + 1, f_to, b.name, at)) u.append([]const u8, &needed, b.name);
        }
    }
    if (only.items.len > 0) {
        u.put(out, "Nothing else in the function uses ");
        putNames(out, only.items);
        u.put(out, ": a local your version leaves unused is a warning.\n");
    }
    if (needed.items.len > 0) {
        u.put(out, "The code after it uses ");
        putNames(out, needed.items);
        u.put(out, ", declared in the code you rewrite: keep declaring them.\n");
    }
}

/// The request: the project, with every `@` line to write marked where it is
/// (`>>> FILL n`), then what there is to say about each. The code is sent
/// once, without comments, line numbers or empty lines in a row, and a
/// function that no FILL is in or names is its signature only.
fn prompt(file: ast.File, d: ast.Diags, want: []const usize) []const u8 {
    var out: u.Str = .empty;
    var notes: u.Str = .empty;
    // the words the FILLs use: a function they name is shown whole
    var words: u.Str = .empty;
    for (want) |i| u.putf(&words, "{s}\n", .{sites.items[i].text});
    for (ast.sources) |src| {
        const view = parser.codeView(file.lines[src.base .. src.base + src.count]);
        for (want) |i| {
            const s = sites.items[i];
            if (s.line <= src.base or s.line > src.base + src.count) continue;
            if (aboutSpan(s, src, view)) |sp| for (view[sp.from .. sp.to + 1]) |l| u.putf(&words, "{s}\n", .{l});
        }
    }
    u.put(&out, "# The project\n");
    for (ast.sources) |src| {
        const view = parser.codeView(file.lines[src.base .. src.base + src.count]);
        if (view.len == 0) continue;
        const shown = u.gpa.alloc(Shown, view.len) catch u.oom();
        @memset(shown, .{});
        for (file.fns) |f| {
            if (f.line <= src.base or f.line > src.base + src.count or f.end_line > src.base + src.count) continue;
            const at: usize = f.line - src.base - 1;
            // `? name(...)`: the return type yumc worked out
            var sig = view[at];
            const body = std.mem.trimStart(u8, sig, " \t");
            if (f.ret_type) |rt| if (!u.eql(rt, "?") and u.startsWith(body, "? ")) {
                sig = u.fmt("{s}{s}{s}", .{ indentOf(sig), rt, body[1..] });
                shown[at].sub = sig;
            };
            if (f.is_extern or f.end_line <= f.line) continue;
            var near = canon.mentionsWord(words.items, f.method orelse f.name);
            for (want) |i| {
                const s = sites.items[i];
                if (s.line >= f.line and s.line <= f.end_line) near = true;
            }
            if (near) continue;
            const end: usize = f.end_line - src.base - 1;
            // the signature may go over several lines: up to the one that opens the body
            var open = at;
            while (open < end and !u.endsWith(view[open], "{")) open += 1;
            if (open >= end) continue;
            shown[open].sub = u.fmt("{s} ... }}", .{if (open == at) sig else view[open]});
            for (shown[open + 1 .. end + 1]) |*x| x.skip = true;
        }
        for (sites.items, 0..) |s, i| {
            if (s.line <= src.base or s.line > src.base + src.count) continue;
            const at: usize = s.line - src.base - 1;
            const indent = indentOf(view[at]);
            const text_end = textEnd(view, at);
            const span = aboutSpan(s, src, view);
            for (shown[at + 1 .. text_end + 1]) |*x| x.skip = true;
            const n = if (std.mem.indexOfScalar(usize, want, i)) |k| k + 1 else {
                // it has its code: that is what the program is here
                const code = s.code orelse continue;
                shown[at].sub = reindent(code, indent);
                if (span) |sp| for (shown[sp.from .. sp.to + 1]) |*x| {
                    x.skip = true;
                };
                continue;
            };
            shown[at].sub = u.fmt("{s}>>> FILL {d}: {s}", .{ indent, n, s.text });
            if (span) |sp| shown[sp.to].after = u.fmt("{s}<<< FILL {d}", .{ indent, n });

            // where it is and what it replaces is in the code; this is the rest
            var note: u.Str = .empty;
            if (span) |sp| aboutNotes(&note, file, s, src, view, sp);
            const moods = moodsFor(file, s);
            if (moods.len > 0) {
                u.put(&note, "Mood (the `~` lines above it in its scope; what you write, and any text it shows, must fit it):\n");
                for (moods) |m| u.putf(&note, "~ {s} {s}\n", .{ m.key, m.value });
            }
            const errs = errorsOf(s, d);
            if (errs.len > 0) {
                u.put(&note, "The code below was written for it, and the compiler rejects it. Write it again so that it compiles:\n");
                indented(&note, s.code.?);
                u.put(&note, "The compiler says:\n");
                for (errs) |e| u.putf(&note, "- {s}\n", .{e});
            }
            if (note.items.len > 0) u.putf(&notes, "\n## FILL {d}\n{s}", .{ n, note.items });
        }
        u.putf(&out, "\n## {s}\n", .{src.path});
        // an empty line is shown only between two lines of code
        var gap = false;
        var any = false;
        for (view, shown) |l, x| {
            if (x.skip) continue;
            const text = x.sub orelse l;
            if (text.len == 0) {
                gap = any;
                continue;
            }
            if (gap) u.put(&out, "\n");
            gap = false;
            any = true;
            for (u.splitLines(text)) |part| u.putf(&out, "{s}\n", .{toWords(std.mem.trimEnd(u8, part, " \t\r"))});
            if (x.after) |a| u.putf(&out, "{s}\n", .{a});
        }
    }
    if (notes.items.len > 0) u.putf(&out, "\n# About the FILLs\n{s}", .{notes.items});
    if (want.len == 1) u.put(&out, "\nWrite FILL 1.\n") else u.putf(&out, "\nWrite FILL 1 to {d}.\n", .{want.len});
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
    const system = systemPrompt(Needs.of(file, want, user, false));
    u.print("{s} dry run: {s} would go to {s} first (~{s} tokens, of which ~{s} are the description of Yum). Their code is then compiled by yumc; run the build to see what the `|` lines cost.\n\n{s}\n", .{
        u.cyan("yumc:"),
        label(want),
        cfg.model,
        backend.kilo((system.len + user.len) / 4),
        backend.kilo(system.len / 4),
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
    const user = prompt(file, d, want);
    const reply = try backend.generate(cfg, .{
        .model = cfg.model,
        .effort = effort,
        .system = systemPrompt(Needs.of(file, want, user, again)),
        .user = user,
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

// ---- the code goes into the source -------------------------------------------------

/// Put the Yum code of every `@` line whose code compiles into the source
/// file, in place of the line (all of `@ (` ... `)`), indented as it was.
/// From then on it is code like any other: you read it and edit it where you
/// wrote the `@`. Those entries leave `yum.fill` (the file goes when it is
/// empty). Returns how many lines were replaced; the program must be loaded
/// again when that isn't 0.
pub fn inlineCode(d: ast.Diags) usize {
    var done = u.gpa.alloc(bool, sites.items.len) catch u.oom();
    @memset(done, false);
    var n: usize = 0;
    // file by file; within a file from the bottom up, so the lines above don't move
    for (sites.items, 0..) |s0, first| {
        if (done[first] or s0.code == null or errorsOf(s0, d).len > 0) continue;
        const src = ast.sourceOf(s0.line) orelse continue;
        const text = u.readFileOrNull(s0.file) orelse continue;
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| u.append([]const u8, &lines, l);
        var order: std.ArrayList(usize) = .empty;
        for (sites.items, 0..) |s, i| {
            if (done[i] or s.code == null or !u.eql(s.file, s0.file) or errorsOf(s, d).len > 0) continue;
            u.append(usize, &order, i);
        }
        std.mem.sort(usize, order.items, {}, struct {
            fn later(_: void, a: usize, b: usize) bool {
                return sites.items[a].line > sites.items[b].line;
            }
        }.later);
        var changed = false;
        for (order.items) |i| {
            done[i] = true;
            const s = sites.items[i];
            const at: usize = s.line - src.base - 1;
            if (at >= lines.items.len) continue;
            const line = lines.items[at];
            const t = u.trim(line);
            if (t.len == 0 or t[0] != '@') continue;
            // `@ (` ... `)`: up to the line that closes it; and the code below it that it changes
            var end = at;
            if (s.this_end > s.line) end = @min(@as(usize, s.this_end - src.base - 1), lines.items.len - 1);
            const rest = u.trim(t[1..]);
            if (rest.len > 0 and rest[0] == '(') {
                var depth: i64 = 0;
                var k = at;
                while (k < lines.items.len) : (k += 1) {
                    const piece = if (k == at) rest else lines.items[k];
                    for (piece) |ch| {
                        if (ch == '(') depth += 1 else if (ch == ')') depth -= 1;
                    }
                    if (depth <= 0) break;
                }
                end = @max(end, @min(k, lines.items.len - 1));
            }
            const indent = line[0 .. line.len - std.mem.trimStart(u8, line, " \t").len];
            const code = reindent(s.code.?, indent);
            var next: std.ArrayList([]const u8) = .empty;
            for (lines.items[0..at]) |l| u.append([]const u8, &next, l);
            var cit = std.mem.splitScalar(u8, code, '\n');
            while (cit.next()) |l| u.append([]const u8, &next, l);
            for (lines.items[end + 1 ..]) |l| u.append([]const u8, &next, l);
            lines = next;
            sites.items[i].code = null; // no longer kept in yum.fill
            changed = true;
            n += 1;
        }
        if (changed) {
            u.writeFile(s0.file, std.mem.join(u.gpa, "\n", lines.items) catch u.oom()) catch |e| {
                u.print("{s} can't write {s}: {s}\n", .{ u.red("error:"), s0.file, @errorName(e) });
                continue;
            };
        }
    }
    if (n == 0) return 0;
    // what is left for yum.fill: the code that doesn't compile yet
    var left = false;
    for (sites.items) |s| {
        if (s.code != null) left = true;
    }
    if (left) {
        u.writeFile(path, storeText()) catch {};
    } else std.Io.Dir.cwd().deleteFile(u.io, path) catch {};
    entries = &.{};
    loaded = false;
    u.print("{s} the Yum code of {d} `@` line(s) is now in the source, where the `@` was\n", .{ u.cyan("yumc:"), n });
    return n;
}

/// `code` with its common indentation replaced by `indent`.
fn reindent(code: []const u8, indent: []const u8) []const u8 {
    const body = std.mem.trim(u8, code, "\n");
    var common: usize = std.math.maxInt(usize);
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const lead = l.len - std.mem.trimStart(u8, l, " \t").len;
        if (lead < l.len) common = @min(common, lead);
    }
    if (common == std.math.maxInt(usize)) common = 0;
    var out: u.Str = .empty;
    it = std.mem.splitScalar(u8, body, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) u.put(&out, "\n");
        first = false;
        if (u.trim(l).len == 0) continue;
        u.put(&out, indent);
        u.put(&out, l[@min(common, l.len)..]);
    }
    return out.items;
}

/// After `inlineCode`: a `~` line that is E053 now (no `|`, `@` or `§` after
/// it) but wasn't before only shaped the `@` lines that just became code.
/// It is turned into a comment, so the mood stays readable and the build
/// doesn't fail on it. Returns how many lines changed.
pub fn retireMoods(before: ast.Diags, after: ast.Diags) usize {
    var n: usize = 0;
    for (after.list.items) |x| {
        if (!u.eql(x.code, "E053")) continue;
        const was = for (before.list.items) |b| {
            if (u.eql(b.code, "E053") and u.eql(b.msg, x.msg)) break true;
        } else false;
        if (was) continue;
        const src = ast.sourceOf(x.line) orelse continue;
        const text = u.readFileOrNull(src.path) orelse continue;
        var lines: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| u.append([]const u8, &lines, l);
        const at: usize = x.line - src.base - 1;
        if (at >= lines.items.len) continue;
        const line = lines.items[at];
        const lead = line.len - std.mem.trimStart(u8, line, " \t").len;
        if (lead >= line.len or line[lead] != '~') continue;
        lines.items[at] = u.fmt("{s}// {s}", .{ line[0..lead], line[lead..] });
        u.writeFile(src.path, std.mem.join(u.gpa, "\n", lines.items) catch u.oom()) catch continue;
        n += 1;
    }
    if (n > 0) u.print("{s} {d} `~` mood(s) only shaped those `@` lines and are now comments\n", .{ u.cyan("yumc:"), n });
    return n;
}

/// The `~` moods that apply at an `@` line: the file's, then those above it
/// in its function, in the blocks around it (a deeper one with the same key
/// takes the place of an outer one).
fn moodsFor(file: ast.File, s: Site) []const ast.Attr {
    var out: std.ArrayList(ast.Attr) = .empty;
    const src = ast.sourceOf(s.line);
    for (file.attrs) |a| {
        if (a.line < s.line and (src == null or ast.sourceOf(a.line) == null or ast.sourceOf(a.line).?.base == src.?.base)) put(&out, a);
    }
    if (s.func.len > 0) if (file.findFn(s.func)) |f| moodsIn(f.body, s.line, &out);
    return out.items;
}

/// The moods of `stmts` above `line`, and of the block among them that holds it.
fn moodsIn(stmts: []const ast.Stmt, line: u32, out: *std.ArrayList(ast.Attr)) void {
    for (stmts, 0..) |st, i| {
        if (st.line() >= line) break;
        if (st == .attr) {
            put(out, st.attr);
            continue;
        }
        // the block that holds the line: the next statement starts after it
        const next_line = if (i + 1 < stmts.len) stmts[i + 1].line() else std.math.maxInt(u32);
        if (line >= next_line) continue;
        switch (st) {
            .@"if" => |f| {
                moodsIn(f.then, line, out);
                if (f.else_body) |eb| moodsIn(eb, line, out);
            },
            .@"while" => |w| moodsIn(w.body, line, out),
            .@"for" => |f| moodsIn(f.body, line, out),
            .intent => |it| moodsIn(it.children, line, out),
            .match => |m| for (m.cases) |c| moodsIn(c.body, line, out),
            else => {},
        }
    }
}

fn put(out: *std.ArrayList(ast.Attr), a: ast.Attr) void {
    for (out.items) |*o| if (u.eql(o.key, a.key)) {
        o.* = a;
        return;
    };
    u.append(ast.Attr, out, a);
}
