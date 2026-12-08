//! Code generation pipeline (SPEC.md section 8, steps 4-9).
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const lockfile = @import("lock.zig");
const backend = @import("backend.zig");
const laws = @import("laws.zig");
const same = @import("same.zig");
const emit = @import("emit.zig");
const Config = @import("config.zig").Config;

// ---- sections in generated code ---------------------------------------------

pub const Sections = struct {
    prelude: ?[]const u8 = null,
    names: std.ArrayList([]const u8) = .empty,
    texts: std.ArrayList([]const u8) = .empty,

    pub fn get(s: Sections, name: []const u8) ?[]const u8 {
        for (s.names.items, 0..) |n, i| if (u.eql(n, name)) return s.texts.items[i];
        return null;
    }
};

/// Message for the last parse/splice error, shown to the user and fed to repair.
pub var last_error: []const u8 = "";

fn fail(msg: []const u8) error{GenFailed} {
    last_error = msg;
    return error.GenFailed;
}

/// Split generated code into `yum:begin` / `yum:end` sections. Each section's
/// text includes its marker lines. Text outside sections is ignored.
pub fn parseSections(text: []const u8, cp: []const u8) !Sections {
    var s: Sections = .{};
    const begin = u.fmt("{s} yum:begin ", .{cp});
    const end = u.fmt("{s} yum:end", .{cp});
    var cur: ?u.Str = null;
    var cur_name: []const u8 = "";
    for (u.splitLines(text), 1..) |line, n| {
        const t = u.trim(line);
        if (u.startsWith(t, begin)) {
            if (cur != null) return fail(u.fmt("line {d}: `yum:begin` inside section `{s}` (missing `yum:end`)", .{ n, cur_name }));
            const rest = u.trim(t[begin.len..]);
            if (u.startsWithWord(rest, "prelude")) {
                cur_name = "";
            } else if (u.startsWithWord(rest, "laws") or u.startsWithWord(rest, "types")) {
                cur_name = "#laws"; // compiler-owned; dropped and rewritten on every build
            } else if (u.startsWithWord(rest, "fn")) {
                const after = u.trim(rest[2..]);
                var k: usize = 0;
                while (k < after.len and u.isIdentChar(after[k])) k += 1;
                if (k == 0) return fail(u.fmt("line {d}: `yum:begin fn` without a name", .{n}));
                cur_name = after[0..k];
            } else {
                return fail(u.fmt("line {d}: expected `yum:begin prelude` or `yum:begin fn NAME`", .{n}));
            }
            cur = .empty;
            u.put(&cur.?, line);
            u.put(&cur.?, "\n");
            continue;
        }
        if (cur) |*c| {
            u.put(c, line);
            u.put(c, "\n");
            if (isSectionEnd(t, end)) {
                const sec = u.trimRight(c.items);
                if (cur_name.len == 0) {
                    s.prelude = sec;
                } else if (u.eql(cur_name, "#laws")) {
                    // ignored
                } else {
                    u.append([]const u8, &s.names, cur_name);
                    u.append([]const u8, &s.texts, sec);
                }
                cur = null;
            }
        }
    }
    if (cur != null) return fail(u.fmt("section `{s}` has no `yum:end`", .{if (cur_name.len == 0) "prelude" else cur_name}));
    return s;
}

// ---- explicit enforcement (step 7) ------------------------------------------

fn collectExplicit(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Explicit)) void {
    for (stmts) |s| switch (s) {
        .explicit => |e| u.append(ast.Explicit, out, e),
        .intent => |it| collectExplicit(it.children, out),
        .@"if" => |f| {
            collectExplicit(f.then, out);
            if (f.else_body) |eb| collectExplicit(eb, out);
        },
        else => {},
    };
}

/// The block's lines with common indentation removed (trailing spaces kept).
fn explicitLines(raw: []const u8) []const []const u8 {
    var ls = u.splitLines(raw);
    if (ls.len > 0 and u.trim(ls[0]).len == 0) ls = ls[1..];
    if (ls.len > 0 and u.trim(ls[ls.len - 1]).len == 0) ls = ls[0 .. ls.len - 1];
    var min: usize = std.math.maxInt(usize);
    for (ls) |l| {
        if (u.trim(l).len == 0) continue;
        var k: usize = 0;
        while (k < l.len and (l[k] == ' ' or l[k] == '\t')) k += 1;
        min = @min(min, k);
    }
    if (min == std.math.maxInt(usize)) min = 0;
    var out: std.ArrayList([]const u8) = .empty;
    for (ls) |l| u.append([]const u8, &out, if (l.len >= min) l[min..] else "");
    return out.items;
}

/// Write each explicit block, exactly as in the Yum source, between its
/// `yum:explicit begin` / `yum:explicit end` markers in the function's section.
pub fn enforceExplicit(section: []const u8, f: ast.Fn) ![]const u8 {
    var blocks: std.ArrayList(ast.Explicit) = .empty;
    collectExplicit(f.body, &blocks);
    const ls = u.splitLines(section);
    var out: u.Str = .empty;
    var found: usize = 0;
    var i: usize = 0;
    while (i < ls.len) : (i += 1) {
        const line = ls[i];
        u.put(&out, line);
        u.put(&out, "\n");
        if (std.mem.indexOf(u8, line, "yum:explicit begin") == null) continue;
        if (found >= blocks.items.len) {
            return fail(u.fmt("fn {s}: more `yum:explicit begin` markers than explicit blocks ({d})", .{ f.name, blocks.items.len }));
        }
        // find the end marker
        var j = i + 1;
        while (j < ls.len and std.mem.indexOf(u8, ls[j], "yum:explicit end") == null) j += 1;
        if (j >= ls.len) return fail(u.fmt("fn {s}: `yum:explicit begin` without `yum:explicit end`", .{f.name}));
        var k: usize = 0;
        while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
        const indent = line[0..k];
        for (explicitLines(blocks.items[found].raw)) |bl| {
            if (bl.len > 0) u.putf(&out, "{s}{s}\n", .{ indent, bl }) else u.put(&out, "\n");
        }
        u.put(&out, ls[j]);
        u.put(&out, "\n");
        found += 1;
        i = j;
    }
    if (found != blocks.items.len) {
        return fail(u.fmt("fn {s}: has {d} explicit block(s) but the code has {d} `yum:explicit begin`/`end` marker pair(s)", .{ f.name, blocks.items.len, found }));
    }
    return u.trimRight(out.items);
}

// ---- assembling the output file ---------------------------------------------

pub fn header(cfg: Config, src_path: []const u8) []const u8 {
    const cp = cfg.comment();
    const bar = "============================================================================";
    return u.fmt(
        \\{s} {s}
        \\{s} GENERATED BY yumc from {s} (target = {s}). Do not edit by hand:
        \\{s} change {s} instead, or put code in an `explicit` block. See SPEC.md.
        \\{s} "{s} yum:L<n>" comments point to the Yum line each piece came from.
        \\{s} {s}
        \\
    , .{ cp, bar, cp, src_path, cfg.target, cp, src_path, cp, cp, cp, bar });
}

/// Remove markdown fences and anything before the first section marker.
fn cleanResponse(text: []const u8) []const u8 {
    var out: u.Str = .empty;
    for (u.splitLines(text)) |line| {
        if (u.startsWith(u.trim(line), "```")) continue;
        u.put(&out, line);
        u.put(&out, "\n");
    }
    return out.items;
}

/// Build the output file from the AI's answer. Functions in `take_new` come
/// from the answer; every other function keeps its previous section.
pub fn assemble(cfg: Config, file: ast.File, answer: []const u8, prev: ?Sections, take_new: []const []const u8) ![]const u8 {
    const cp = cfg.comment();
    const new = try parseSections(cleanResponse(answer), cp);
    var out: u.Str = .empty;
    u.put(&out, header(cfg, file.path));
    u.put(&out, "\n");

    const prelude = new.prelude orelse (if (prev) |p| p.prelude else null) orelse
        return fail("the answer has no `yum:begin prelude` section");
    u.put(&out, prelude);
    u.put(&out, "\n");

    for (file.fns) |f| {
        const wanted = contains(take_new, f.name);
        const prev_sec = if (prev) |p| p.get(f.name) else null;
        const sec = (if (wanted) new.get(f.name) orelse prev_sec else prev_sec orelse new.get(f.name)) orelse
            return fail(u.fmt("the answer has no section for `fn {s}`", .{f.name}));
        u.put(&out, "\n");
        u.put(&out, try enforceExplicit(sec, f));
        u.put(&out, "\n");
    }
    for (new.names.items) |n| {
        if (file.findFn(n) == null) u.print("{s} the answer had a section for unknown `fn {s}`; dropped it\n", .{ u.yellow("warning:"), n });
    }
    const law_sec = laws.section(cfg, file);
    if (law_sec.len > 0) {
        u.put(&out, "\n");
        u.put(&out, law_sec);
        u.put(&out, "\n");
    }
    return out.items;
}

pub fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |n| if (u.eql(n, name)) return true;
    return false;
}

// ---- build files for the zig target ------------------------------------------

const Dep = struct { name: []const u8, link: []const u8, header: ?[]const u8 };
const known_deps = [_]Dep{
    .{ .name = "glfw", .link = "glfw", .header = "GLFW/glfw3.h" },
    .{ .name = "gl", .link = "GL", .header = "GL/gl.h" },
    .{ .name = "glu", .link = "GLU", .header = "GL/glu.h" },
    .{ .name = "sdl2", .link = "SDL2", .header = "SDL2/SDL.h" },
    .{ .name = "sdl3", .link = "SDL3", .header = "SDL3/SDL.h" },
    .{ .name = "raylib", .link = "raylib", .header = "raylib.h" },
    .{ .name = "m", .link = "m", .header = "math.h" },
    .{ .name = "vulkan", .link = "vulkan", .header = "vulkan/vulkan.h" },
    .{ .name = "openal", .link = "openal", .header = "AL/al.h" },
    .{ .name = "curl", .link = "curl", .header = "curl/curl.h" },
    .{ .name = "sqlite3", .link = "sqlite3", .header = "sqlite3.h" },
};

fn depInfo(name: []const u8) Dep {
    for (known_deps) |d| if (std.ascii.eqlIgnoreCase(d.name, name)) return d;
    return .{ .name = name, .link = name, .header = null };
}

pub fn depHeaders(cfg: Config) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (cfg.deps) |d| if (depInfo(d).header) |h| u.append([]const u8, &list, h);
    return list.items;
}

/// Write build.zig (and the C header for deps) for the zig target. yumc
/// writes these itself so that linking never depends on the AI.
pub fn writeZigBuild(cfg: Config, exe_name: []const u8) !void {
    if (u.readFileOrNull("build.zig")) |existing| {
        if (std.mem.indexOf(u8, existing, "generated by yum") == null) {
            u.print("{s} build.zig exists and was not written by yumc; not touching it\n", .{u.yellow("warning:")});
            return;
        }
    }
    const headers = depHeaders(cfg);
    var b: u.Str = .empty;
    u.put(&b,
        \\// generated by yumc from .yumconfig (target = zig). Do not edit.
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\
    );
    if (headers.len > 0) {
        var h: u.Str = .empty;
        u.put(&h, "// generated by yumc from deps in .yumconfig\n");
        for (headers) |hd| u.putf(&h, "#include <{s}>\n", .{hd});
        try u.writeFile(u.fmt("{s}/c.h", .{cfg.out}), h.items);
        u.putf(&b,
            \\    const c = b.addTranslateC(.{{
            \\        .root_source_file = b.path("{s}/c.h"),
            \\        .target = target,
            \\        .optimize = optimize,
            \\    }});
            \\
        , .{cfg.out});
        for (cfg.deps) |d| u.putf(&b, "    c.linkSystemLibrary(\"{s}\", .{{}});\n", .{depInfo(d).link});
    }
    u.putf(&b,
        \\    const mod = b.createModule(.{{
        \\        .root_source_file = b.path("{s}"),
        \\        .target = target,
        \\        .optimize = optimize,
        \\        .link_libc = true,
        \\
    , .{cfg.outFile()});
    if (headers.len > 0) {
        u.put(&b, "        .imports = &.{.{ .name = \"c\", .module = c.createModule() }},\n");
    } else if (cfg.deps.len > 0) {
        // libraries without a known header: link only
    }
    u.put(&b, "    });\n");
    if (headers.len == 0) {
        for (cfg.deps) |d| u.putf(&b, "    mod.linkSystemLibrary(\"{s}\", .{{}});\n", .{depInfo(d).link});
    }
    u.putf(&b,
        \\
        \\    const exe = b.addExecutable(.{{ .name = "{s}", .root_module = mod }});
        \\    b.installArtifact(exe);
        \\
        \\    const run = b.addRunArtifact(exe);
        \\    run.step.dependOn(b.getInstallStep());
        \\    b.step("run", "Run the program").dependOn(&run.step);
        \\
        \\    // laws become `test` blocks (SPEC.md 5.6)
        \\    const tests = b.addTest(.{{ .root_module = mod }});
        \\    b.step("test", "Check the laws").dependOn(&b.addRunArtifact(tests).step);
        \\}}
        \\
    , .{exe_name});
    try u.writeFile("build.zig", b.items);
}

// ---- prompts ------------------------------------------------------------------

fn targetNotes(cfg: Config) []const u8 {
    if (!u.eql(cfg.target, "zig")) return "";
    var s: u.Str = .empty;
    const ver = u.run(&.{ "zig", "version" }) catch null;
    const v = if (ver) |r| u.trim(r.stdout) else "unknown";
    u.putf(&s, "Target notes (zig {s}):\n", .{v});
    u.put(&s,
        \\- This Zig version has no `@cImport`. yumc writes build.zig itself; do not write one.
        \\- Prefer simple, stable std APIs: `std.debug.print` for output, `std.Random.DefaultPrng`,
        \\  `std.math`, fixed-size arrays. `std.ArrayList(T)` is unmanaged: `.empty`, `append(gpa, x)`.
        \\- `pub fn main() void` (or `!void`) works. Function parameters are immutable: copy one
        \\  into a `var` if the code (or an explicit block) assigns to it.
        \\- Unused locals and parameters are compile errors; discard with `_ = x;`.
        \\
    );
    const headers = depHeaders(cfg);
    if (headers.len > 0) {
        u.put(&s, "- C libraries are available as `const c = @import(\"c\");`, translated from:");
        for (headers) |h| u.putf(&s, " <{s}>", .{h});
        u.put(&s, ". Use them as `c.glfwInit()`, `c.GL_QUADS` and so on.\n");
    }
    return s.items;
}

pub fn systemPrompt(cfg: Config) []const u8 {
    const cp = cfg.comment();
    return u.fmt(
        \\You are the code generator inside yumc, the compiler for the Yum language. You turn a
        \\Yum program into one {s} source file. Reply with the file only: no explanations, no
        \\markdown fences.
        \\
        \\Yum in short:
        \\- `fn name(a: T) -> R {{ ... }}` declares a function. Generate exactly this signature,
        \\  mapping types (str, int, float, bool, void, never = does not return, !T = can fail,
        \\  [T] = list, other names = types you define).
        \\- `| text` is plain language: write code that does it. `| text {{ ... }}` owns the nested
        \\  statements, which run inside it (a loop body, a branch, a scope). Backticked names are
        \\  real parameters, lets or functions.
        \\- `explicit {{ ... }}` is code that must appear exactly as written. Do not write it
        \\  yourself: put a line `{s} yum:explicit begin` and a line `{s} yum:explicit end` where
        \\  it goes (nothing between them) and yumc inserts the exact code. Make the code around
        \\  it fit (declare variables it assigns, and so on).
        \\- `< value` returns a value; a bare `<` returns nothing.
        \\- `if cond {{ ... }} else if cond {{ ... }} else {{ ... }}` is real control flow: generate an
        \\  if statement with exactly these branches. A condition is either an expression (generate
        \\  it as written) or `| prose`, which you turn into a boolean expression yourself.
        \\- Operators: `+ - * / %`, `== != < <= > >=`, `and or not`, parentheses. int / int is
        \\  integer division; mixing int and float gives float (convert explicitly in Zig).
        \\- `name(args)` is a direct call: it must be a real call, in that order.
        \\- `name = expr` (or `name: T = expr`) binds an immutable local to the value, like
        \\  `const name = expr;`. On a `let` name it assigns the shared state instead. `_ = expr`
        \\  calls/evaluates and discards the value, like Zig's `_ = expr;`. Later `|` lines use
        \\  bound names (often in backticks): the generated code must really use them.
        \\- `~ key: value` is an attribute: the mood, vibe or style of everything in its scope
        \\  (file, function or block). It shapes how the code looks and feels, not what steps exist.
        \\- If they conflict: explicit code beats `|` lines, and `|` lines beat `~` attributes.
        \\- `let name: Type [= value] | description` is a global variable and `const NAME: T = v` a
        \\  constant: put them in the prelude. `struct`, `enum` and `union` (a tagged union) declare
        \\  types; `type Name | desc` is a type you define. `var x = v` is a mutable local; `x += 1`
        \\  and `a.b = v` assign. `match v {{ variant(x) {{ }} else {{ }} }}` switches on an enum or union.
        \\  `Type{{ field: v }}` makes a struct, `E.value` an enum value, `U.variant(v)` a union value.
        \\  Typing is strict: `float(x)`, `int(x)`, `len(x)` convert.
        \\- Loops: `while cond {{ }}` (cond may be `| prose`), `for x in list {{ }}`, `for i in lo..hi {{ }}` (hi
        \\  excluded), `break`, `continue`. `print(a, b)` prints values separated by spaces and a new
        \\  line. Lists: `[1, 2]`, `append(xs, v)`, `xs[i]`, `len(xs)`.
        \\- `law expr` is a property yumc tests itself: write nothing for it. `law | prose` is a
        \\  property in words: write it as a test in the function's section (in Zig,
        \\  `test "law: ..." {{ ... }}`).
        \\
        \\Output format (mandatory). The file is a list of sections, in this order, and nothing
        \\outside them:
        \\  {s} yum:begin prelude
        \\  (imports, shared lets, helpers and types used by more than one function)
        \\  {s} yum:end prelude
        \\  {s} yum:begin fn NAME
        \\  (that function, plus helpers and types only it uses)
        \\  {s} yum:end fn NAME
        \\One `fn` section per Yum function, in source order. Mark the code for each Yum line with
        \\a comment `{s} yum:L<n>` (n = the line number shown as L<n> in the source).
        \\
        \\Reply with ONLY the sections listed under "Generate". Add a prelude section only if the
        \\prelude must change (then give the whole new prelude); otherwise leave it out. Never
        \\repeat a section that is not listed: yumc keeps the existing ones. The other functions
        \\are shown as declarations so you can call them. If the Yum source is ambiguous or contradicts
        \\itself, choose the most sensible reading and explain it in a `{s} yum:note` comment.
        \\The program must compile and run.
        \\
        \\{s}
    , .{ cfg.target, cp, cp, cp, cp, cp, cp, cp, cp, targetNotes(cfg) });
}

/// Top-level declaration lines of a generated section: enough to call it.
fn declarations(sec: []const u8, cp: []const u8) []const u8 {
    var s: u.Str = .empty;
    for (u.splitLines(sec)) |line| {
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '}') continue;
        const t = u.trim(line);
        if (u.startsWith(t, cp) or u.startsWith(t, "test ")) continue;
        u.put(&s, u.trimRight(line));
        u.put(&s, "\n");
    }
    return s.items;
}

/// The prompt for generating `dirty` only: their full Yum source, the rest as
/// signatures, and from the current output only the prelude, the dirty
/// functions' old sections and the others' declarations.
pub fn userPrompt(cfg: Config, file: ast.File, filler: []const []const u8, prev: ?Sections, dirty: []const []const u8, need_prelude: bool, warnings: []const ast.Diag) []const u8 {
    const cp = cfg.comment();
    var s: u.Str = .empty;
    u.putf(&s, "Target: {s}\n", .{cfg.target});
    if (cfg.deps.len > 0) {
        u.put(&s, "Libraries (deps): ");
        for (cfg.deps, 0..) |d, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", d });
        u.put(&s, "\n");
    }
    u.put(&s, "\nGenerate:");
    if (need_prelude) u.put(&s, " prelude");
    for (dirty) |d| u.putf(&s, " fn {s}", .{d});
    u.put(&s, "\n");

    var relevant: std.ArrayList(ast.Diag) = .empty;
    for (warnings) |w| for (file.fns) |f| {
        if (contains(dirty, f.name) and w.line >= f.line and w.line <= f.end_line) u.append(ast.Diag, &relevant, w);
    };
    if (relevant.items.len > 0) {
        u.put(&s, "\nCompiler warnings about this source (take them into account):\n");
        for (relevant.items) |w| u.putf(&s, "- L{d} {s}: {s}\n", .{ w.line, w.code, w.msg });
    }

    u.putf(&s, "\nYum source ({s}; comments and filler removed; other functions as signatures):\n\n", .{file.path});
    var pr: canon.Printer = .{ .filler = filler, .numbered = true };
    for (file.attrs) |a| pr.attr(a, 0);
    for (file.lets) |l| pr.let(l);
    for (file.fns) |f| {
        u.put(&pr.out, "\n");
        if (contains(dirty, f.name)) {
            pr.fnDecl(f);
        } else {
            u.putf(&pr.out, "L{d: <4}{s} {{ ... }}\n", .{ f.line, canon.signature(f) });
        }
    }
    u.put(&s, pr.out.items);

    if (prev) |p| {
        u.putf(&s, "\nCurrent generated code ({s}), abridged:\n\n", .{cfg.outFile()});
        if (p.prelude) |pre| u.putf(&s, "{s}\n\n", .{pre});
        for (file.fns) |f| {
            const sec = p.get(f.name) orelse continue;
            if (contains(dirty, f.name)) {
                u.putf(&s, "{s}\n\n", .{sec});
            } else {
                u.putf(&s, "{s} fn {s} (kept; declarations only):\n{s}\n", .{ cp, f.name, declarations(sec, cp) });
            }
        }
    } else {
        u.put(&s, "\nThere is no generated code yet.\n");
    }
    return s.items;
}

fn repairPrompt(cfg: Config, file: ast.File, filler: []const []const u8, current: []const u8, errors: []const u8) []const u8 {
    const tail = if (errors.len > 6000) errors[errors.len - 6000 ..] else errors;
    return u.fmt(
        \\The generated file does not work yet. Fix it.
        \\
        \\Problem:
        \\{s}
        \\
        \\Reply with ONLY the sections you change (the prelude too, only if it changes); yumc
        \\keeps the others. Same section rules as before; keep every `yum:explicit begin` /
        \\`yum:explicit end` marker pair.
        \\
        \\Yum source ({s}):
        \\
        \\{s}
        \\Current file ({s}):
        \\
        \\{s}
        \\
    , .{ tail, file.path, canon.fileText(file, filler, true), cfg.outFile(), current });
}

// ---- the build command --------------------------------------------------------

pub const BuildOptions = struct {
    force: bool = false,
    dry_run: bool = false,
};

const BuildResult = struct { ok: bool, output: []const u8 };

fn runBuild(cfg: Config) !BuildResult {
    const cmd = cfg.buildCmd() orelse return .{ .ok = true, .output = "" };
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), cmd });
    const r = try u.run(&.{ "sh", "-c", cmd });
    return .{ .ok = r.ok, .output = u.fmt("{s}{s}", .{ r.stderr, r.stdout }) };
}

/// Build, then check the laws (no tokens: yumc wrote the tests).
fn buildAndCheck(cfg: Config, file: ast.File) !BuildResult {
    const br = try runBuild(cfg);
    if (!br.ok or !u.eql(cfg.target, "zig") or !laws.hasLaws(file)) return br;
    u.print("{s} zig build test (checking the laws)\n", .{u.cyan("yumc:")});
    const r = try u.run(&.{ "zig", "build", "test" });
    return .{ .ok = r.ok, .output = u.fmt("{s}{s}", .{ r.stderr, r.stdout }) };
}

fn writeBuildFiles(cfg: Config, file: ast.File) !void {
    if (!u.eql(cfg.target, "zig")) return;
    const base = std.fs.path.stem(file.path);
    try writeZigBuild(cfg, base);
}

// ---- section cache: every section ever generated, by function hash ------------

const cache_dir = ".yum/cache";

fn cachePath(hash: []const u8) []const u8 {
    return u.fmt("{s}/{s}", .{ cache_dir, hash });
}

fn setSection(s: *Sections, name: []const u8, text: []const u8) void {
    for (s.names.items, 0..) |n, i| if (u.eql(n, name)) {
        s.texts.items[i] = text;
        return;
    };
    u.append([]const u8, &s.names, name);
    u.append([]const u8, &s.texts, text);
}

/// Ask a cheap model whether reworded prose changes what the code must do.
/// Returns the functions it judged SAME. One call for all of them, a few
/// hundred tokens. Any doubt or failure counts as CHANGED.
fn triage(cfg: Config, cands: []const []const u8, pairs: []const []const same.Pair) []const []const u8 {
    var ok: std.ArrayList([]const u8) = .empty;
    if (cands.len == 0 or u.eql(cfg.triage, "off")) return ok.items;
    var q: u.Str = .empty;
    for (cands, pairs) |name, ps| {
        u.putf(&q, "fn {s}\n", .{name});
        for (ps) |p| u.putf(&q, "  old: {s}\n  new: {s}\n", .{ p.old, p.new });
    }
    const system =
        \\You compare old and new wording of instructions for functions in a program that an AI
        \\turns into code. For each function, answer SAME if a programmer would write the same
        \\code for both (rewording, synonyms, typos, tone), CHANGED if anything about behaviour,
        \\amounts, look, style or requirements differs. When unsure, answer CHANGED.
        \\Reply with one line per function, exactly `NAME: SAME` or `NAME: CHANGED`, nothing else.
    ;
    const answer = backend.generate(cfg, .{
        .model = cfg.triage,
        .effort = "low",
        .system = system,
        .user = q.items,
        .label = u.fmt("triaging {d} reworded function(s)", .{cands.len}),
    }) catch return ok.items;
    for (u.splitLines(answer)) |line| {
        const t = u.trim(line);
        const colon = std.mem.indexOfScalar(u8, t, ':') orelse continue;
        var name = u.trim(t[0..colon]);
        if (u.startsWith(name, "fn ")) name = u.trim(name[3..]);
        if (!contains(cands, name)) continue;
        if (u.eql(u.trim(t[colon + 1 ..]), "SAME")) u.append([]const u8, &ok, name);
    }
    return ok.items;
}

/// Steps 4-9: decide what is dirty, generate, splice, build, repair, lock.
///
/// Before any prompt is sent, each changed function goes through the cheap
/// checks in order (SPEC.md 8.2): section cache, deterministic "essentially the
/// same", then one tiny triage call for reworded prose. Only what survives is
/// sent to the AI, with the minimum context.
pub fn build(cfg: Config, file: ast.File, warnings: []const ast.Diag, opts: BuildOptions) !bool {
    const filler = canon.fillerList(cfg);
    const out_path = cfg.outFile();
    const lock = lockfile.load();
    const current = u.readFileOrNull(out_path);
    const cp = cfg.comment();

    var prev: ?Sections = null;
    if (current) |c| {
        prev = parseSections(c, cp) catch blk: {
            u.print("{s} {s}: {s}; regenerating it\n", .{ u.yellow("warning:"), out_path, last_error });
            break :blk null;
        };
    }

    // step 4: what is dirty, and can we avoid the AI for it?
    var dirty: std.ArrayList([]const u8) = .empty;
    var reused: usize = 0; // sections kept or restored without the AI
    var tri_names: std.ArrayList([]const u8) = .empty;
    var tri_pairs: std.ArrayList([]const same.Pair) = .empty;
    for (file.fns) |f| {
        const h = canon.fnHash(file, f, cfg, filler);
        const locked = if (lock) |l| l.find(f.name) else null;
        const sec = if (prev) |p| p.get(f.name) else null;
        var reason: ?[]const u8 = null;
        if (opts.force) {
            reason = "forced";
        } else if (locked == null) {
            reason = "new";
        } else if (!u.eql(locked.?.hash, h)) {
            reason = "changed";
        } else if (sec == null) {
            reason = "missing from the output";
        }
        if (sec != null and locked != null and !u.eql(u.hash(sec.?), locked.?.gen_hash)) {
            const what = if (reason != null) "and will be regenerated" else "and is kept (move the edit into `explicit` to make it permanent)";
            u.print("{s} fn {s} was edited by hand in {s} {s}\n", .{ u.yellow("note:"), f.name, out_path, what });
        }
        const mark = u.yellow("~");
        if (reason == null) {
            u.print("  {s} {s}\n", .{ u.dim("="), u.dim(f.name) });
            continue;
        }
        if (opts.force) {
            u.append([]const u8, &dirty, f.name);
            u.print("  {s} {s} {s}\n", .{ mark, f.name, u.dim("(forced)") });
            continue;
        }
        // 1. generated before with exactly this source and context (an undo, a revert)?
        if (u.readFileOrNull(cachePath(h))) |cached| {
            if (prev == null) prev = .{};
            setSection(&prev.?, f.name, u.trimRight(cached));
            reused += 1;
            u.print("  {s} {s} {s}\n", .{ u.green("="), f.name, u.dim("(changed back: reusing earlier code, no AI)") });
            continue;
        }
        // 2. essentially the same as when it was last generated?
        if (sec != null and locked != null and locked.?.gen_canon.len > 0 and
            u.eql(locked.?.gen_ctx, canon.ctxHash(file, f, cfg)))
        {
            const r = same.compare(locked.?.gen_canon, canon.fnText(f, filler, false));
            switch (r.verdict) {
                .same => {
                    reused += 1;
                    u.print("  {s} {s} {s}\n", .{ u.green("="), f.name, u.dim("(only cosmetic or law changes: keeping its code, no AI)") });
                    continue;
                },
                .unsure => if (!u.eql(cfg.triage, "off")) {
                    u.append([]const u8, &tri_names, f.name);
                    u.append([]const same.Pair, &tri_pairs, r.pairs);
                    continue;
                },
                .changed => {},
            }
        }
        u.append([]const u8, &dirty, f.name);
        u.print("  {s} {s} {s}\n", .{ mark, f.name, u.dim(u.fmt("({s})", .{reason.?})) });
    }

    // 3. reworded prose: one tiny call to a cheap model decides
    if (tri_names.items.len > 0) {
        if (opts.dry_run) {
            for (tri_names.items) |n| u.print("  {s} {s} {s}\n", .{ u.yellow("?"), n, u.dim("(reworded: would ask the triage model)") });
            for (tri_names.items) |n| u.append([]const u8, &dirty, n);
        } else {
            const kept = triage(cfg, tri_names.items, tri_pairs.items);
            for (tri_names.items) |n| {
                if (contains(kept, n)) {
                    reused += 1;
                    u.print("  {s} {s} {s}\n", .{ u.green("="), n, u.dim("(reworded, same meaning: keeping its code)") });
                } else {
                    u.append([]const u8, &dirty, n);
                    u.print("  {s} {s} {s}\n", .{ u.yellow("~"), n, u.dim("(reworded, meaning changed)") });
                }
            }
        }
    }

    const need_prelude = prev == null or prev.?.prelude == null;
    if (u.eql(cfg.target, "zig")) return buildCompiled(cfg, file, opts, prev, current, lock, dirty.items, filler);

    if (dirty.items.len == 0 and !need_prelude) {
        if (reused == 0) {
            u.print("{s} nothing changed since the last build; skipping the AI\n", .{u.cyan("yumc:")});
        } else {
            u.print("{s} no function needs the AI\n", .{u.cyan("yumc:")});
        }
        if (opts.dry_run) return true;
        const text = try assemble(cfg, file, "", prev, &.{});
        if (current == null or !u.eql(text, current.?)) try u.writeFile(out_path, text);
        try writeBuildFiles(cfg, file);
        const br = try buildAndCheck(cfg, file);
        if (!br.ok) {
            if (lawReport(br.output)) |rep| {
                u.print("{s}\n{s} a law does not hold. The code was not changed by the AI, so either the law\n" ++
                    "       or the function's description is wrong: fix one and build again.\n", .{ rep, u.red("error:") });
            } else {
                u.print("{s}\n{s} the build failed without any AI changes; `yumc build --force` regenerates everything (costs tokens)\n", .{ br.output, u.red("error:") });
            }
            if (current) |c| try u.writeFile(out_path, c);
            return false;
        }
        try writeLock(cfg, file, text, filler, lock, &.{});
        report();
        return true;
    }

    const system = systemPrompt(cfg);
    const user = userPrompt(cfg, file, filler, prev, dirty.items, need_prelude, warnings);
    if (opts.dry_run) {
        u.print("{s}\n\n---\n\n{s}\n", .{ system, user });
        u.print("{s} would send ~{s} tokens; nothing was sent\n", .{ u.cyan("yumc:"), backend.kilo((system.len + user.len) / 4) });
        return true;
    }

    // a contradictory source would waste the expensive call: check it cheaply first
    if (!contradictionCheck(cfg, file, filler, dirty.items)) {
        report();
        return false;
    }

    // step 5-6: generate and splice
    const label = if (dirty.items.len > 0) u.fmt("generating {d} of {d} function(s)", .{ dirty.items.len, file.fns.len }) else "generating the prelude";
    var answer = try backend.generate(cfg, .{ .model = cfg.model, .effort = cfg.effort, .system = system, .user = user, .label = label });
    var take_new: []const []const u8 = dirty.items;
    var text: []const u8 = "";
    var problem: ?[]const u8 = null;
    if (assemble(cfg, file, answer, prev, take_new)) |t| {
        text = t;
    } else |_| {
        problem = last_error;
        text = cleanResponse(answer);
    }

    // step 8: build, repair
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        if (problem == null) {
            try u.writeFile(out_path, text);
            try writeBuildFiles(cfg, file);
            const br = try buildAndCheck(cfg, file);
            if (br.ok) break;
            problem = br.output;
        }
        u.print("{s} {s}\n", .{ u.yellow("problem:"), lawReport(problem.?) orelse firstLines(problem.?, 12) });
        if (onlyInLaws(cfg, text, problem.?)) {
            // yumc wrote that code, not the AI: paying the AI to "fix" it is a waste
            if (current) |c| try u.writeFile(out_path, c);
            try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), text);
            u.print("{s} the errors are all in the `laws` section, which yumc writes itself, so no AI repair was attempted.\n" ++
                "       This is a yumc bug (or a law yumc can't translate); the file is in .yum/failed.{s}\n", .{ u.red("error:"), cfg.ext() });
            report();
            return false;
        }
        if (attempt >= cfg.max_repairs) {
            // keep the last working output; park the failed attempt for inspection
            const failed_path = u.fmt(".yum/failed.{s}", .{cfg.ext()});
            try u.writeFile(failed_path, text);
            if (current) |c| try u.writeFile(out_path, c);
            u.print("{s} still failing after {d} repair round(s). The last attempt is in {s}; {s} was left as it was.\n", .{ u.red("error:"), cfg.max_repairs, failed_path, out_path });
            report();
            return false;
        }
        const fix = repairPrompt(cfg, file, filler, text, problem.?);
        answer = try backend.generate(cfg, .{ .model = cfg.model, .effort = cfg.effort, .system = system, .user = fix, .label = u.fmt("repair round {d} of {d}", .{ attempt + 1, cfg.max_repairs }) });
        // A repair may touch any section; the ones it leaves out are kept.
        var all: std.ArrayList([]const u8) = .empty;
        for (file.fns) |f| u.append([]const u8, &all, f.name);
        take_new = all.items;
        const prev_now = parseSections(text, cp) catch prev;
        problem = null;
        if (assemble(cfg, file, answer, prev_now, take_new)) |t| {
            text = t;
        } else |_| {
            problem = last_error;
        }
    }

    showNotes(cfg, file, text, take_new);

    // step 9: lock
    try writeLock(cfg, file, text, filler, lock, take_new);
    u.print("{s} built {s}\n", .{ u.green("ok:"), out_path });
    report();
    return true;
}

/// True if every `out_file:LINE:` error in `output` points into the laws section.
fn onlyInLaws(cfg: Config, text: []const u8, output: []const u8) bool {
    const begin_marker = u.fmt("{s} yum:begin laws", .{cfg.comment()});
    var first: usize = 0;
    var last: usize = 0;
    for (u.splitLines(text), 1..) |line, n| {
        if (u.startsWith(line, begin_marker)) first = n;
        if (first > 0 and last == 0 and u.startsWith(line, u.fmt("{s} yum:end laws", .{cfg.comment()}))) last = n;
    }
    if (first == 0) return false;
    const needle = u.fmt("{s}:", .{cfg.outFile()});
    var found = false;
    var rest = output;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        rest = rest[at + needle.len ..];
        var k: usize = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        const n = std.fmt.parseInt(usize, rest[0..k], 10) catch continue;
        if (n < first or n > last) return false;
        found = true;
    }
    return found;
}

fn report() void {
    u.print("{s} cost: {s}\n", .{ u.cyan("yumc:"), backend.total.report() });
}

/// Write yum.lock and cache every section by its function hash. Functions in
/// `regenerated` get a new generation baseline; the others keep theirs.
pub fn writeLock(cfg: Config, file: ast.File, text: []const u8, filler: []const []const u8, old: ?lockfile.Lock, regenerated: []const []const u8) !void {
    const secs = try parseSections(text, cfg.comment());
    var fns: std.ArrayList(lockfile.LockFn) = .empty;
    for (file.fns) |f| {
        const sec = secs.get(f.name) orelse return fail(u.fmt("no section for `fn {s}` in the output", .{f.name}));
        const h = canon.fnHash(file, f, cfg, filler);
        const text_now = canon.fnText(f, filler, false);
        const ctx_now = canon.ctxHash(file, f, cfg);
        var gen_canon = text_now;
        var gen_ctx = ctx_now;
        if (!contains(regenerated, f.name)) if (old) |o| if (o.find(f.name)) |lf| {
            if (lf.gen_canon.len > 0 and u.eql(lf.gen_hash, u.hash(sec))) {
                gen_canon = lf.gen_canon;
                gen_ctx = lf.gen_ctx;
            }
        };
        u.append(lockfile.LockFn, &fns, .{
            .name = f.name,
            .hash = h,
            .gen_hash = u.hash(sec),
            .canon = text_now,
            .gen_canon = gen_canon,
            .gen_ctx = gen_ctx,
        });
        u.writeFile(cachePath(h), sec) catch {};
    }
    try lockfile.save(.{
        .source = file.path,
        .target = cfg.target,
        .prelude_hash = u.hash(secs.prelude orelse ""),
        .fns = fns.items,
    });
}

fn firstLines(s: []const u8, n: usize) []const u8 {
    var count: usize = 0;
    for (s, 0..) |ch, i| {
        if (ch == '\n') {
            count += 1;
            if (count == n) return u.fmt("{s}\n  ...", .{s[0..i]});
        }
    }
    return u.trimRight(s);
}

/// The LAW FAILED / LAW VACUOUS blocks from a test run, without stack traces.
fn lawReport(output: []const u8) ?[]const u8 {
    var s: u.Str = .empty;
    var in_block = false;
    for (u.splitLines(output)) |line| {
        const t = u.trim(line);
        if (u.startsWith(t, "LAW FAILED") or u.startsWith(t, "LAW VACUOUS")) {
            in_block = true;
            u.putf(&s, "{s}\n", .{u.red(t)});
            continue;
        }
        if (!in_block) continue;
        if (t.len == 0 or std.mem.indexOf(u8, t, ": 0x") != null or u.startsWith(t, "error:")) {
            in_block = false;
            continue;
        }
        u.putf(&s, "  {s}\n", .{t});
    }
    return if (s.items.len > 0) u.trimRight(s.items) else null;
}

/// Print the AI's `yum:note` comments from the sections it just wrote: the
/// places where it found the source ambiguous or contradictory. Free.
fn showNotes(cfg: Config, file: ast.File, text: []const u8, fresh: []const []const u8) void {
    const secs = parseSections(text, cfg.comment()) catch return;
    for (fresh) |name| {
        const sec = secs.get(name) orelse continue;
        for (u.splitLines(sec)) |line| {
            const at = std.mem.indexOf(u8, line, "yum:note") orelse continue;
            const note = u.trim(line[at + "yum:note".len ..]);
            u.print("{s} {s}: fn {s}: the AI says: {s}\n", .{ u.yellow("note:"), file.path, name, note });
        }
    }
}

/// Ask the cheap model whether the functions about to be generated contradict
/// themselves or the rest. Cached by prompt, so an unchanged source is never
/// asked twice. Returns false if the build should stop.
fn contradictionCheck(cfg: Config, file: ast.File, filler: []const []const u8, dirty: []const []const u8) bool {
    if (u.eql(cfg.contradictions, "off") or u.eql(cfg.triage, "off") or dirty.len == 0) return true;
    var q: u.Str = .empty;
    var pr: canon.Printer = .{ .filler = filler, .numbered = true };
    for (file.attrs) |a| pr.attr(a, 0);
    for (file.lets) |l| pr.let(l);
    for (file.fns) |f| {
        if (contains(dirty, f.name)) pr.fnDecl(f) else u.putf(&pr.out, "L{d: <4}{s} {{ ... }}\n", .{ f.line, canon.signature(f) });
    }
    u.put(&q, pr.out.items);
    const system =
            \\You check a program written in Yum, a language that mixes code with plain-language
            \\lines (`| text`) and style attributes (`~ key: value`, which apply to their scope; a
            \\deeper attribute overrides an outer one with the same key). Find real contradictions:
            \\two parts that cannot both be satisfied (for example "2D" and "a 3D camera", "never
            \\exits" and "quit on Escape", a return type and a description that disagree).
            \\Rules you must assume: `explicit { code }` is pasted inline as written and everything it
            \\declares stays visible to the lines after it; backticked names are real variables or
            \\functions; `< value` returns; scoping and types are checked by the compiler, not by you.
            \\Do NOT report: ambiguity, missing details, scope or type questions, style opinions,
            \\steps that happen in sequence (open then close), different cases of an `if`, or
            \\overridden attributes. Report only requirements that clearly cannot both be true; if
            \\in doubt, leave it out.
            \\Reply `NONE`, or one line per contradiction: `L<a> L<b>: short reason`.
        ;
    const key = u.hash(u.fmt("{s}\n{s}\n{s}", .{ cfg.triage, system, q.items }));
    const cache = u.fmt(".yum/consistency/{s}", .{key});
    const answer = u.readFileOrNull(cache) orelse blk: {
        const a = backend.generate(cfg, .{
            .model = cfg.triage,
            .effort = "low",
            .system = system,
            .user = q.items,
            .label = "checking for contradictions",
        }) catch return true; // the check is a convenience; never block on it failing
        u.writeFile(cache, a) catch {};
        break :blk a;
    };
    var found: usize = 0;
    for (u.splitLines(answer)) |line| {
        const t = u.trim(line);
        if (t.len < 2 or t[0] != 'L' or !std.ascii.isDigit(t[1])) continue;
        found += 1;
        u.print("{s} {s}: {s}\n", .{ u.yellow("contradiction?"), file.path, t });
    }
    if (found == 0) return true;
    if (u.eql(cfg.contradictions, "warn")) return true;
    u.print("{s} the source seems to contradict itself, so nothing was generated (that would waste tokens).\n" ++
        "       Fix it, or set `contradictions = warn` in .yumconfig if the check is wrong.\n", .{u.red("error:")});
    return false;
}

// ---- compiled builds (zig): yumc compiles, Claude fills the prose holes -----------

/// One function in a compiled build.
const FnState = struct {
    f: *const ast.Fn,
    /// Compiled skeleton and holes; null for a kept AI-written (legacy) section.
    comp: ?emit.Compiled = null,
    helpers: []const u8 = "",
    /// An AI-written whole-function section from before yumc compiled code.
    legacy: ?[]const u8 = null,
    dirty: bool = false,
};

const default_prelude_body =
    \\const std = @import("std");
;

fn defaultPrelude(cfg: Config) []const u8 {
    const cp = cfg.comment();
    var s: u.Str = .empty;
    u.putf(&s, "{s} yum:begin prelude\n{s}\n", .{ cp, default_prelude_body });
    if (depHeaders(cfg).len > 0) u.put(&s, "const c = @import(\"c\");\n");
    u.putf(&s, "{s} yum:end prelude", .{cp});
    return s.items;
}

/// `yum:begin LABEL` ... `yum:end LABEL` blocks of an answer: label -> body.
const Block = struct { label: []const u8, body: []const u8 };

fn parseBlocks(text: []const u8, cp: []const u8) []const Block {
    var out: std.ArrayList(Block) = .empty;
    const begin = u.fmt("{s} yum:begin ", .{cp});
    const end = u.fmt("{s} yum:end", .{cp});
    var label: ?[]const u8 = null;
    var body: u.Str = .empty;
    for (u.splitLines(cleanResponse(text))) |line| {
        const t = u.trim(line);
        if (label == null) {
            if (u.startsWith(t, begin)) {
                label = u.trim(t[begin.len..]);
                body = .empty;
            }
            continue;
        }
        if (u.startsWith(t, end) and u.eql(u.trim(t[end.len..]), label.?)) {
            u.append(Block, &out, .{ .label = label.?, .body = body.items });
            label = null;
            continue;
        }
        u.put(&body, line);
        u.put(&body, "\n");
    }
    return out.items;
}

fn blockBody(blocks: []const Block, label: []const u8) ?[]const u8 {
    for (blocks) |b| if (u.eql(b.label, label)) return b.body;
    return null;
}

/// Compile every function; fill holes from the previous output where the
/// prose is unchanged. Clean functions keep their section as it was.
fn compileAll(cfg: Config, file: ast.File, prev: ?Sections, dirty: []const []const u8, filler: []const []const u8) []FnState {
    _ = cfg;
    var states: std.ArrayList(FnState) = .empty;
    for (file.fns) |*f| {
        const old = if (prev) |p| p.get(f.name) else null;
        var st: FnState = .{ .f = f, .dirty = contains(dirty, f.name) };
        if (!st.dirty and old != null and !emit.isCompiled(old.?)) {
            st.legacy = old.?; // written whole by the AI earlier: keep it as it is
            u.append(FnState, &states, st);
            continue;
        }
        st.comp = emit.compileFn(file, f.*, filler);
        if (old) |o| if (emit.isCompiled(o)) {
            st.helpers = emit.extractHelpers(o);
            const olds = emit.extractHoles(o);
            for (st.comp.?.holes) |*h| {
                const k = h.key();
                for (olds) |*oh| if (!oh.used and u.eql(oh.key, k)) {
                    oh.used = true;
                    h.code = oh.code;
                    break;
                };
            }
            // a clean function must never cost tokens: if its holes don't all match, keep it as it is
            if (!st.dirty) for (st.comp.?.holes) |h| if (h.code == null) {
                st.legacy = o;
                st.comp = null;
                break;
            };
        };
        u.append(FnState, &states, st);
    }
    return states.items;
}

fn fnSectionText(cfg: Config, st: FnState) ![]const u8 {
    if (st.legacy) |l| return try enforceExplicit(l, st.f.*);
    const body = emit.fill(st.comp.?.skeleton, st.comp.?.holes) catch return fail(u.fmt("fn {s} still has unfilled holes", .{st.f.name}));
    return emit.section(cfg, st.f.name, st.helpers, body);
}

fn assembleCompiled(cfg: Config, file: ast.File, prelude: []const u8, states: []const FnState) ![]const u8 {
    var out: u.Str = .empty;
    u.put(&out, header(cfg, file.path));
    u.putf(&out, "\n{s}\n", .{prelude});
    const types = emit.typesSection(cfg, file);
    if (types.len > 0) u.putf(&out, "\n{s}\n", .{types});
    for (states) |st| u.putf(&out, "\n{s}\n", .{try fnSectionText(cfg, st)});
    const law_sec = laws.section(cfg, file);
    if (law_sec.len > 0) u.putf(&out, "\n{s}\n", .{law_sec});
    return out.items;
}

fn missingHoles(states: []const FnState) usize {
    var n: usize = 0;
    for (states) |st| if (st.comp) |cmp| for (cmp.holes) |h| {
        if (h.code == null) n += 1;
    };
    return n;
}

/// The skeleton shown to the AI: known holes filled, open ones marked FILL.
fn promptSkeleton(st: FnState) []const u8 {
    const cmp = st.comp.?;
    var s: u.Str = .empty;
    for (u.splitLines(cmp.skeleton)) |line| {
        const t = u.trim(line);
        if (u.startsWith(t, "// yum:fill ")) {
            const id = t["// yum:fill ".len..];
            for (cmp.holes) |h| if (u.eql(h.id, id)) {
                if (h.code == null) {
                    u.putf(&s, "{s}// FILL hole {s} ({s}, L{d}): {s}\n", .{ line[0 .. line.len - t.len], h.id, @tagName(h.kind), h.line, h.text });
                    if (h.kind == .block) {
                        u.putf(&s, "{s}//   compiled children that go at its `// yum:children` line:\n", .{line[0 .. line.len - t.len]});
                        for (u.splitLines(u.trimRight(h.children))) |cl| u.putf(&s, "{s}//   {s}\n", .{ line[0 .. line.len - t.len], u.trim(cl) });
                    }
                } else {
                    u.putf(&s, "{s}// hole {s} (already filled, keep): {s}\n", .{ line[0 .. line.len - t.len], h.id, h.text });
                }
            };
            continue;
        }
        u.putf(&s, "{s}\n", .{line});
    }
    return s.items;
}

fn holesSystemPrompt(cfg: Config) []const u8 {
    return u.fmt(
        \\You are the second half of yumc, the compiler for the Yum language. yumc has already
        \\compiled everything in the program that is code into Zig: types, signatures, variables,
        \\control flow, calls. Where the Yum source has plain-language lines it left HOLES, and
        \\you write the Zig code for them. Reply with the requested sections only: no
        \\explanations, no markdown fences.
        \\
        \\Hole kinds:
        \\- stmt: Zig statements that do what the line says.
        \\- block: Zig code that does what the line says around exactly one line
        \\  `// yum:children`, where yumc inserts the compiled nested statements (for example
        \\  inside a loop body).
        \\- cond: a single Zig boolean expression, nothing else.
        \\- law: the body of a Zig test that checks the property.
        \\
        \\Rules:
        \\- You can't change compiled code or signatures. Holes of one function share its scope
        \\  in order: a hole can declare variables that later holes in the same scope use. Use
        \\  the variables the compiled code provides when the line mentions them.
        \\- `~ key: value` is the mood or style of the code in its scope (file or function).
        \\- Zig: unused locals and parameters are compile errors (discard with `_ = x;`), a
        \\  `var` that is never changed is an error, and a function only returns errors if its
        \\  signature says `!T`; otherwise handle them with `catch`.
        \\- Helper functions, types or state that a hole needs go in a `helpers NAME` section
        \\  (NAME = the function), written in full each time you send it. Imports and shared
        \\  helpers go in a `prelude` section: send it only if it must change, and then whole.
        \\  `std` is already imported in the prelude.
        \\- If the source is ambiguous or contradicts itself, choose the most sensible reading and
        \\  explain it in a `{s} yum:note ...` comment inside the hole.
        \\
        \\Format, one section per hole you were asked to fill:
        \\  {s} yum:begin hole NAME.N
        \\  (code)
        \\  {s} yum:end hole NAME.N
        \\
        \\{s}
    , .{ cfg.comment(), cfg.comment(), cfg.comment(), targetNotes(cfg) });
}

fn holesUserPrompt(cfg: Config, file: ast.File, filler: []const []const u8, prelude: []const u8, states: []const FnState) []const u8 {
    var s: u.Str = .empty;
    u.putf(&s, "Target: zig. Program: {s}\n", .{file.path});
    if (cfg.deps.len > 0) {
        u.put(&s, "Libraries (deps):");
        for (cfg.deps) |d| u.putf(&s, " {s}", .{d});
        u.put(&s, "\n");
    }
    u.put(&s, "\nFill:");
    for (states) |st| if (st.comp) |cmp| for (cmp.holes) |h| {
        if (h.code == null) u.putf(&s, " {s}", .{h.id});
    };
    u.put(&s, "\n");
    if (file.attrs.len > 0) {
        u.put(&s, "\nFile attributes (they apply to everything):\n");
        for (file.attrs) |a| u.putf(&s, "~ {s}: {s}\n", .{ a.key, a.value });
    }
    u.putf(&s, "\nCurrent prelude:\n{s}\n", .{prelude});
    const types = emit.typesSection(cfg, file);
    if (types.len > 0) u.putf(&s, "\nCompiled types, constants and globals:\n{s}\n", .{types});
    for (file.types) |td| if (td.kind == .@"opaque") {
        u.putf(&s, "The prelude must define `pub const {s}` ({s}); yumc uses the name as a type.\n", .{ td.name, td.desc orelse "a type" });
    };
    u.put(&s, "\nAll functions (compiled signatures):\n");
    for (file.fns) |f| u.putf(&s, "{s}\n", .{emit.signature(file, f)});
    for (states) |st| {
        const cmp = st.comp orelse continue;
        var open = false;
        for (cmp.holes) |h| {
            if (h.code == null) open = true;
        }
        if (!open) continue;
        u.putf(&s, "\n---- fn {s}\n\nYum source:\n", .{st.f.name});
        u.put(&s, canon.fnText(st.f.*, filler, true));
        u.put(&s, "\nCompiled Zig with holes:\n");
        u.put(&s, promptSkeleton(st));
        if (u.trim(st.helpers).len > 0) u.putf(&s, "\nCurrent helpers for {s}:\n{s}\n", .{ st.f.name, st.helpers });
    }
    return s.items;
}

/// Apply an answer: hole code, helpers, prelude, legacy fn sections.
fn applyAnswer(cfg: Config, answer: []const u8, states: []FnState, prelude: *[]const u8, replace_filled: bool) usize {
    const cp = cfg.comment();
    const blocks = parseBlocks(answer, cp);
    var applied: usize = 0;
    for (states) |*st| {
        if (blockBody(blocks, u.fmt("helpers {s}", .{st.f.name}))) |h| {
            st.helpers = h;
            applied += 1;
        }
        if (st.legacy != null) {
            if (blockBody(blocks, u.fmt("fn {s}", .{st.f.name}))) |body| {
                st.legacy = u.fmt("{s} yum:begin fn {s}\n{s}{s} yum:end fn {s}", .{ cp, st.f.name, body, cp, st.f.name });
                applied += 1;
            }
            continue;
        }
        for (st.comp.?.holes) |*h| {
            if (h.code != null and !replace_filled) continue;
            if (blockBody(blocks, u.fmt("hole {s}", .{h.id}))) |code| {
                h.code = code;
                applied += 1;
            }
        }
    }
    if (blockBody(blocks, "prelude")) |p| {
        prelude.* = u.fmt("{s} yum:begin prelude\n{s}{s} yum:end prelude", .{ cp, p, cp });
        applied += 1;
    }
    return applied;
}

/// Lines of the output yumc owns (compiled code), as opposed to AI regions.
fn ownedLines(text: []const u8) []bool {
    const lines = u.splitLines(text);
    var owned = u.gpa.alloc(bool, lines.len) catch u.oom();
    var in_ai: usize = 0; // depth of AI regions (holes minus their children)
    var legacy = false;
    var prelude = false;
    for (lines, 0..) |line, i| {
        const t = u.trim(line);
        if (u.startsWith(t, "// yum:begin prelude")) prelude = true;
        if (u.startsWith(t, "// yum:begin fn ")) legacy = std.mem.indexOf(u8, if (i + 1 < lines.len) lines[i + 1] else "", "yum:compiled") == null;
        if (u.startsWith(t, "// yum:hole L") or u.eql(t, "// yum:helpers") or u.eql(t, "// yum:end children")) in_ai += 1;
        if (u.eql(t, "// yum:children") or u.eql(t, "// yum:end hole") or u.eql(t, "// yum:end helpers")) in_ai -|= 1;
        owned[i] = !(prelude or legacy or in_ai > 0);
        if (u.startsWith(t, "// yum:end prelude")) prelude = false;
        if (u.startsWith(t, "// yum:end fn ")) legacy = false;
    }
    return owned;
}

/// True if every error is in compiled code and isn't one the AI can fix by
/// using or changing a variable inside a hole.
fn onlyInCompiled(cfg: Config, text: []const u8, output: []const u8) bool {
    const owned = ownedLines(text);
    const needle = u.fmt("{s}:", .{cfg.outFile()});
    var found = false;
    for (u.splitLines(output)) |line| {
        const at = std.mem.indexOf(u8, line, needle) orelse continue;
        if (std.mem.indexOf(u8, line, "error:") == null) continue;
        const rest = line[at + needle.len ..];
        var k: usize = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        const n = std.fmt.parseInt(usize, rest[0..k], 10) catch continue;
        const fixable = [_][]const u8{ "unused", "never mutated", "pointless discard", "is never used" };
        for (fixable) |f| if (std.mem.indexOf(u8, line, f) != null) return false;
        if (n == 0 or n > owned.len or !owned[n - 1]) return false;
        found = true;
    }
    return found;
}

fn repairHolesPrompt(cfg: Config, file: ast.File, filler: []const []const u8, text: []const u8, errors: []const u8, states: []const FnState) []const u8 {
    const tail = if (errors.len > 6000) errors[errors.len - 6000 ..] else errors;
    var s: u.Str = .empty;
    u.putf(&s, "The program does not build or a law fails. Fix it by replacing holes.\n\nProblem:\n{s}\n\n", .{tail});
    u.put(&s, "Holes you can replace (send `hole NAME.N` sections; the others are kept):\n");
    for (states) |st| {
        if (st.legacy != null) {
            u.putf(&s, "- fn {s}: written whole earlier; you may send a whole `fn {s}` section\n", .{ st.f.name, st.f.name });
            continue;
        }
        for (st.comp.?.holes) |h| u.putf(&s, "- {s} (L{d} {s}): {s}\n", .{ h.id, h.line, @tagName(h.kind), h.text });
    }
    u.put(&s, "You may also send `helpers NAME` sections and a whole `prelude`.\n");
    u.putf(&s, "\nYum source ({s}):\n\n{s}\nCurrent file ({s}):\n\n{s}\n", .{ file.path, canon.fileText(file, filler, true), cfg.outFile(), text });
    return s.items;
}

fn buildCompiled(cfg: Config, file: ast.File, opts: BuildOptions, prev: ?Sections, current: ?[]const u8, lock: ?lockfile.Lock, dirty: []const []const u8, filler: []const []const u8) !bool {
    const out_path = cfg.outFile();
    const states = compileAll(cfg, file, prev, dirty, filler);
    var prelude: []const u8 = if (prev) |p| p.prelude orelse defaultPrelude(cfg) else defaultPrelude(cfg);
    prelude = dropCompiledDecls(file, prelude);

    var compiled_fns: usize = 0;
    var reused_holes: usize = 0;
    for (states) |st| if (st.dirty) if (st.comp) |cmp| {
        compiled_fns += 1;
        for (cmp.holes) |h| {
            if (h.code != null) reused_holes += 1;
        }
    };
    const open = missingHoles(states);
    if (compiled_fns > 0) {
        u.print("{s} compiled {d} function(s) without the AI; {d} prose hole(s) reused, {d} for Claude\n", .{ u.cyan("yumc:"), compiled_fns, reused_holes, open });
    } else if (open == 0) {
        u.print("{s} nothing changed since the last build; skipping the AI\n", .{u.cyan("yumc:")});
    }

    var regenerated: std.ArrayList([]const u8) = .empty;
    for (states) |st| if (st.dirty) u.append([]const u8, &regenerated, st.f.name);

    if (open > 0) {
        const system = holesSystemPrompt(cfg);
        const user = holesUserPrompt(cfg, file, filler, prelude, states);
        if (opts.dry_run) {
            u.print("{s}\n\n---\n\n{s}\n", .{ system, user });
            u.print("{s} would send ~{s} tokens; nothing was sent\n", .{ u.cyan("yumc:"), backend.kilo((system.len + user.len) / 4) });
            return true;
        }
        var with_holes: std.ArrayList([]const u8) = .empty;
        for (states) |st| if (st.comp) |cmp| for (cmp.holes) |h| {
            if (h.code == null) {
                u.append([]const u8, &with_holes, st.f.name);
                break;
            }
        };
        if (!contradictionCheck(cfg, file, filler, with_holes.items)) {
            report();
            return false;
        }
        const answer = try backend.generate(cfg, .{ .model = cfg.model, .effort = cfg.effort, .system = system, .user = user, .label = u.fmt("filling {d} prose hole(s)", .{open}) });
        _ = applyAnswer(cfg, answer, states, &prelude, false);
    } else if (opts.dry_run) {
        u.print("{s} no AI call needed\n", .{u.cyan("yumc:")});
        return true;
    }

    // build, check laws, repair
    var attempt: u32 = 0;
    var text: []const u8 = "";
    while (true) : (attempt += 1) {
        var problem: ?[]const u8 = null;
        if (assembleCompiled(cfg, file, prelude, states)) |t| {
            text = t;
            try u.writeFile(out_path, text);
            try writeBuildFiles(cfg, file);
            const br = try buildAndCheck(cfg, file);
            if (br.ok) break;
            problem = br.output;
        } else |_| {
            problem = last_error;
        }
        u.print("{s} {s}\n", .{ u.yellow("problem:"), lawReport(problem.?) orelse firstLines(problem.?, 12) });
        const law_only = open == 0 and lawReport(problem.?) != null;
        if (text.len > 0 and (onlyInCompiled(cfg, text, problem.?) or onlyInLaws(cfg, text, problem.?) or law_only)) {
            if (current) |c| try u.writeFile(out_path, c);
            try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), text);
            if (law_only) {
                u.print("{s} a law does not hold, and the AI wrote nothing this build: the code or the law is wrong.\n", .{u.red("error:")});
            } else {
                u.print("{s} the errors are all in code yumc compiled itself, so no AI repair was attempted (it can't change that code).\n" ++
                    "       This is a yumc bug; the file is in .yum/failed.{s}\n", .{ u.red("error:"), cfg.ext() });
            }
            report();
            return false;
        }
        if (attempt >= cfg.max_repairs) {
            try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), if (text.len > 0) text else "");
            if (current) |c| try u.writeFile(out_path, c);
            u.print("{s} still failing after {d} repair round(s); {s} was left as it was (attempt in .yum/failed.{s})\n", .{ u.red("error:"), cfg.max_repairs, out_path, cfg.ext() });
            report();
            return false;
        }
        const fix = repairHolesPrompt(cfg, file, filler, text, problem.?, states);
        const answer = try backend.generate(cfg, .{ .model = cfg.model, .effort = cfg.effort, .system = holesSystemPrompt(cfg), .user = fix, .label = u.fmt("repair round {d} of {d}", .{ attempt + 1, cfg.max_repairs }) });
        if (applyAnswer(cfg, answer, states, &prelude, true) == 0) u.print("{s} the repair changed nothing\n", .{u.yellow("warning:")});
        for (states) |st| if (!contains(regenerated.items, st.f.name)) u.append([]const u8, &regenerated, st.f.name);
    }

    showNotes(cfg, file, text, regenerated.items);
    try writeLock(cfg, file, text, filler, lock, regenerated.items);
    u.print("{s} built {s}\n", .{ u.green("ok:"), out_path });
    report();
    return true;
}

/// Older AI-written preludes declare the `let`s (and sometimes types) that
/// yumc now compiles into the `types` section. Drop those one-line
/// declarations instead of paying the AI to fix the duplicate.
fn dropCompiledDecls(file: ast.File, prelude: []const u8) []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (file.lets) |l| u.append([]const u8, &names, l.name);
    for (file.consts) |k| u.append([]const u8, &names, k.name);
    for (file.types) |t| u.append([]const u8, &names, t.name);
    if (names.items.len == 0) return prelude;
    var out: u.Str = .empty;
    var dropped = false;
    for (u.splitLines(prelude)) |line| {
        var t = u.trim(line);
        if (u.startsWith(t, "pub ")) t = t[4..];
        var drop = false;
        for ([_][]const u8{ "var ", "const " }) |kw| if (u.startsWith(t, kw) and std.mem.endsWith(u8, t, ";")) {
            const rest = t[kw.len..];
            var n: usize = 0;
            while (n < rest.len and u.isIdentChar(rest[n])) n += 1;
            if (contains(names.items, rest[0..n])) drop = true;
        };
        if (drop) {
            dropped = true;
            u.print("{s} removed `{s}` from the prelude: yumc compiles it in the `types` section now\n", .{ u.yellow("note:"), u.trim(line) });
            continue;
        }
        u.put(&out, line);
        u.put(&out, "\n");
    }
    return if (dropped) u.trimRight(out.items) else prelude;
}

/// `// yum:end prelude`, `// yum:end fn NAME`, `// yum:end laws|types`, but
/// not the markers inside a section (`yum:end hole`, `yum:end helpers`, ...).
fn isSectionEnd(t: []const u8, end: []const u8) bool {
    if (!u.startsWith(t, end)) return false;
    const rest = u.trim(t[end.len..]);
    if (rest.len == 0) return true;
    for ([_][]const u8{ "prelude", "fn", "laws", "types" }) |w| if (u.startsWithWord(rest, w)) return true;
    return false;
}
