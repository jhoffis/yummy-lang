//! Code generation pipeline (SPEC.md section 8, steps 4-9).
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const reachability = @import("reach.zig");
const autofree = @import("autofree.zig");
/// `$name` references in prose (`refs` is taken: it names the holes of a call).
const dollar = @import("refs.zig");
const lockfile = @import("lock.zig");
const backend = @import("backend.zig");
const laws = @import("laws.zig");
const same = @import("same.zig");
const emit = @import("emit.zig");
const emit_c = @import("emit_c.zig");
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
            } else if (u.startsWithWord(rest, "laws") or u.startsWithWord(rest, "types") or u.startsWithWord(rest, "builtins") or u.startsWithWord(rest, "exports")) {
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

// ---- targets yumc compiles itself ---------------------------------------------

pub fn isC(cfg: Config) bool {
    return u.eql(cfg.target, "c");
}

/// True for the targets where yumc compiles the code and the AI only fills
/// the prose holes (zig and c). Other targets get whole functions from the AI.
pub fn compiles(cfg: Config) bool {
    return u.eql(cfg.target, "zig") or isC(cfg);
}

fn sigOf(cfg: Config, file: ast.File, f: ast.Fn) []const u8 {
    return if (isC(cfg)) emit_c.signature(file, f) else emit.signature(file, f);
}

pub const CMode = enum { program, laws, debug };

/// The command that builds the C output. yumc writes it itself, so that
/// include paths and linking never depend on the AI.
///   program: `gen/main`, or for `kind = lib` the static library `gen/libNAME.a`
///   laws:    `gen/main_test`, the program that checks the laws
/// The copy of the generated C that `yumc debug` compiles (crash.debugSource).
pub fn debugFile(cfg: Config) []const u8 {
    return u.fmt("{s}/main.debug.c", .{cfg.out});
}

pub fn cCommand(cfg: Config, src_path: []const u8, mode: CMode) []const u8 {
    var s: u.Str = .empty;
    const cc = if (cfg.cc.len > 0) cfg.cc else "cc";
    u.putf(&s, "{s} -std=gnu11 -fwrapv {s}", .{ cc, switch (mode) {
        .laws => "-O1 -DYUM_TEST",
        .program => "-O2",
        .debug => "-g -O0",
    } });
    for (cfg.c_include) |inc| u.putf(&s, " -I{s}", .{inc});
    for (cfg.c_defines) |d| u.putf(&s, " -D{s}", .{d});
    const lib = cfg.kind == .lib and mode == .program;
    if (lib) {
        const base = std.fs.path.stem(src_path);
        // with `zig cc` there may be no `ar` on the machine (Windows): zig brings its own
        const ar = if (u.startsWith(cc, "zig ")) "zig ar" else "ar";
        u.putf(&s, " -c {s} -o {s}/{s}.o && {s} rcs {s}/lib{s}.a {s}/{s}.o", .{ cfg.outFile(), cfg.out, base, ar, cfg.out, base, cfg.out, base });
        return s.items;
    }
    u.putf(&s, " {s}", .{if (mode == .debug) debugFile(cfg) else cfg.outFile()});
    for (cfg.c_sources) |src| u.putf(&s, " {s}", .{src});
    u.putf(&s, " -o {s}/{s}", .{ cfg.out, switch (mode) {
        .laws => "main_test",
        .program => "main",
        .debug => "main_debug",
    } });
    for (cfg.deps) |d| u.putf(&s, " -l{s}", .{depInfo(d).link});
    u.put(&s, " -lm");
    return s.items;
}

/// The command `yumc test` runs after a build.
pub fn testCommand(cfg: Config) ?[]const u8 {
    if (u.eql(cfg.target, "zig")) return "zig build test";
    if (isC(cfg)) return u.fmt("[ ! -e {s}/main_test ] || ./{s}/main_test", .{ cfg.out, cfg.out });
    return null;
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

/// What the C module `c` is translated from, as written after `#include`:
/// `<GLFW/glfw3.h>` for a dep, `"board.h"` for one of your own headers.
pub fn depHeaders(cfg: Config) []const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (cfg.deps) |d| if (depInfo(d).header) |h| u.append([]const u8, &list, u.fmt("<{s}>", .{h}));
    for (cfg.c_headers) |h| u.append([]const u8, &list, u.fmt("\"{s}\"", .{h}));
    return list.items;
}

/// Set up the emitter for this project.
pub fn configure(cfg: Config) void {
    emit.lib_mode = cfg.kind == .lib;
    emit_c.static_fns = cfg.kind == .lib and cfg.prefix.len > 0;
    emit_c.guard_names = depHeaders(cfg).len > 0;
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
        \\    // optimized, with Zig's safety checks kept (`zig build -Doptimize=Debug` for a debugger)
        \\    // (newer Zig names the modes `.safe`, ...; older ones `.ReleaseSafe`, ...)
        \\    const safe: std.builtin.OptimizeMode = if (@hasField(std.builtin.OptimizeMode, "safe")) .safe else .ReleaseSafe;
        \\    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Debug, ReleaseSafe, ReleaseFast or ReleaseSmall (default ReleaseSafe)") orelse safe;
        \\
    );
    if (headers.len > 0) {
        var h: u.Str = .empty;
        u.put(&h, "// generated by yumc from deps and c_headers in .yumconfig\n");
        // C headers often lean on these without including them
        if (cfg.c_headers.len > 0) u.put(&h, "#include <stdbool.h>\n#include <stddef.h>\n#include <stdint.h>\n");
        for (headers) |hd| u.putf(&h, "#include {s}\n", .{hd});
        try u.writeFile(u.fmt("{s}/c.h", .{cfg.out}), h.items);
        u.putf(&b,
            \\    const c = b.addTranslateC(.{{
            \\        .root_source_file = b.path("{s}/c.h"),
            \\        .target = target,
            \\        .optimize = optimize,
            \\    }});
            \\
        , .{cfg.out});
        for (cfg.c_include) |dir| u.putf(&b, "    c.addIncludePath({s});\n", .{lazyPath(dir)});
        for (cfg.c_defines) |def| {
            const eq = std.mem.indexOfScalar(u8, def, '=');
            u.putf(&b, "    c.defineCMacro(\"{s}\", {s});\n", .{ if (eq) |e| def[0..e] else def, if (eq) |e| u.fmt("\"{s}\"", .{def[e + 1 ..]}) else "null" });
        }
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
    if (headers.len > 0) u.put(&b, "        .imports = &.{.{ .name = \"c\", .module = c.createModule() }},\n");
    u.put(&b, "    });\n");
    if (headers.len == 0) {
        // libraries without a known header: link only
        for (cfg.deps) |d| u.putf(&b, "    mod.linkSystemLibrary(\"{s}\", .{{}});\n", .{depInfo(d).link});
    }
    // your own C code, compiled with the program
    if (cfg.c_sources.len > 0) {
        for (cfg.c_include) |dir| u.putf(&b, "    mod.addIncludePath({s});\n", .{lazyPath(dir)});
        // (a file given with its whole path is added on its own: the list is relative to the project)
        for (cfg.c_sources) |src| if (std.fs.path.isAbsolute(src)) {
            u.putf(&b, "    mod.addCSourceFile(.{{ .file = {s}, .flags = &.{{", .{lazyPath(src)});
            for (cfg.c_defines, 0..) |def, i| u.putf(&b, "{s}\"-D{s}\"", .{ if (i > 0) ", " else " ", def });
            u.put(&b, " }} }});\n");
        };
        u.put(&b, "    mod.addCSourceFiles(.{ .files = &.{");
        var listed: usize = 0;
        for (cfg.c_sources) |src| if (!std.fs.path.isAbsolute(src)) {
            u.putf(&b, "{s}\"{s}\"", .{ if (listed > 0) ", " else " ", src });
            listed += 1;
        };
        u.put(&b, " }, .flags = &.{");
        for (cfg.c_defines, 0..) |def, i| u.putf(&b, "{s}\"-D{s}\"", .{ if (i > 0) ", " else " ", def });
        u.put(&b, " } });\n");
    }
    if (cfg.kind == .lib) {
        u.putf(&b,
            \\
            \\    // a static library for C programs: zig-out/lib/lib{s}.a and zig-out/include/{s}.h
            \\    const lib = b.addLibrary(.{{ .linkage = .static, .name = "{s}", .root_module = mod }});
            \\    lib.bundle_compiler_rt = true;
            \\    b.installArtifact(lib);
            \\    b.getInstallStep().dependOn(&b.addInstallHeaderFile(b.path("{s}/{s}.h"), "{s}.h").step);
            \\
        , .{ exe_name, exe_name, exe_name, cfg.out, exe_name, exe_name });
    } else {
        u.putf(&b,
            \\
            \\    const exe = b.addExecutable(.{{ .name = "{s}", .root_module = mod }});
            \\    b.installArtifact(exe);
            \\
            \\    const run = b.addRunArtifact(exe);
            \\    run.step.dependOn(b.getInstallStep());
            \\    // `zig build run -- a b` (and `yumc run -- a b`): the arguments of `main(args)`
            \\    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) run.addPassthruArgs() else if (b.args) |args| run.addArgs(args);
            \\    b.step("run", "Run the program").dependOn(&run.step);
            \\
        , .{exe_name});
    }
    u.put(&b,
        \\
        \\    // laws become `test` blocks (SPEC.md 5.6)
        \\    const tests = b.addTest(.{ .root_module = mod });
        \\    b.step("test", "Check the laws").dependOn(&b.addRunArtifact(tests).step);
        \\}
        \\
    );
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
        for (headers) |h| u.putf(&s, " {s}", .{h});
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
        \\Yum in short (the source below is shown compactly: no `;`, no indentation, one line per
        \\statement. Every block's braces carry their depth, `{{2` ... `}}2`, so match each `}}N`
        \\with the nearest open `{{N` and never count braces yourself):
        \\- `R name(T a, T b) {{ ... }}` declares a function: the return type comes first and is left
        \\  out when nothing is returned. `main {{ ... }}` is the entry point; `main([str] args)` also
        \\  receives the command-line arguments, without the program's own name. Generate exactly this
        \\  signature, mapping types (str, int = 64-bit integer, i8..i64 and u8..u64, float, bool,
        \\  never = does not return, !T = can fail, ?T = may be `null` (`x orelse d` is x, or d when
        \\  it is null), [T] = list, other names = declared types).
        \\- `| text` is plain language: write code that does it. `| text {{ ... }}` owns the nested
        \\  statements, which run inside it (a loop body, a branch, a scope). Names of parameters,
        \\  variables and functions in the text are the real ones; `$name` (or a name in backticks)
        \\  points at exactly that one.
        \\- `explicit {{ ... }}` is code that must appear exactly as written. Do not write it
        \\  yourself: put a line `{s} yum:explicit begin` and a line `{s} yum:explicit end` where
        \\  it goes (nothing between them) and yumc inserts the exact code. Make the code around
        \\  it fit (declare variables it assigns, and so on).
        \\- `return value` returns the value; `return` alone returns nothing.
        \\- `if cond {{ ... }} else if cond {{ ... }} else {{ ... }}` is real control flow: generate an
        \\  if statement with exactly these branches. A condition is either an expression (generate
        \\  it as written) or `| prose`, which you turn into a boolean expression yourself.
        \\  `}} unless cond` after the last block: when cond holds, the whole if is skipped.
        \\- Operators: `+ - * / %`, `& ^ << >>`, `== != < <= > >=`, `and or not` (also written
        \\  `&& || !`), `=>` (implies). int / int is integer division. An `int` next to a specific
        \\  integer type takes that type.
        \\- `name(args)` is a direct call: it must be a real call, in that order.
        \\- `name := expr` declares a local (`T name = expr` gives its type); `name :: expr` is a
        \\  constant. `name = expr`, `x += 1`, `x++`, `a.b = v`, `xs[i] = v` assign. `_ = expr`
        \\  evaluates and discards. Later `|` lines use these names: the code must really use them.
        \\- `~ key: value` is an attribute: the mood, vibe or style of everything in its scope
        \\  (file, function or block). It shapes how the code looks and feels, not what steps exist.
        \\- `§ text` is a hint to you at that spot, a "by the way": it asks for no code of its own,
        \\  but use it when writing the code around it.
        \\- If they conflict: explicit code beats `|` lines, and `|` lines beat `~` attributes.
        \\- At the top level `T name [= value] | description` is a global variable and
        \\  `T NAME :: v` a constant: put them in the prelude. `struct`, `enum` and `union` (a tagged
        \\  union) declare types, with fields written `T name`; `type Name | desc` is a type you
        \\  define. `match v {{ variant(x) {{ }} else {{ }} }}` switches on an enum or union.
        \\  `Type{{ field: v }}` makes a struct, `E.value` an enum value, `U.variant(v)` a union value.
        \\  Typing is strict: `float(x)`, `int(x)`, `u32(x)` convert.
        \\- Loops: `while cond {{ }}` (cond may be `| prose`), `for n {{ }}` (n times),
        \\  `for i in n {{ }}` (0 up to n), `for i in lo..hi {{ }}` (hi excluded), `for x in list {{ }}`,
        \\  `break`, `continue`. `print(a, b)` prints values separated by spaces and a new line.
        \\  Lists: `[1, 2]`, `append(xs, v)`, `xs[i]`, `len(xs)`. Also `min(a, b)`, `max(a, b)`,
        \\  `abs(x)`, and `assert(cond)`, which stops the program when cond is false.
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
        \\a comment `{s} yum:L<n>` (n = the number shown as L<n> on that line of the source; only
        \\plain-language and attribute lines have one).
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
    for (file.attrs) |a| pr.attr(a);
    for (file.lets) |l| pr.let(l);
    for (file.fns) |f| {
        u.put(&pr.out, "\n");
        if (contains(dirty, f.name)) {
            pr.fnDecl(f);
        } else {
            // no line number: nothing refers to a function that isn't generated
            u.putf(&pr.out, "{s} {{ ... }}\n", .{canon.signature(f)});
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
    /// `--force`: every function is compiled again and every prose hole filled again.
    force: bool = false,
    /// `--redo=NAME,...`: the prose holes of these functions are filled again.
    redo: []const []const u8 = &.{},
    dry_run: bool = false,
    /// Functions `yumc fix` just changed: compiled again as changed, without asking
    /// the triage model, and their holes keep the fixed code (fix.zig).
    fixed: []const []const u8 = &.{},
};

const BuildResult = struct { ok: bool, output: []const u8 };

fn runBuild(cfg: Config, file: ast.File) !BuildResult {
    const cmd = cfg.build orelse (if (isC(cfg)) cCommand(cfg, file.path, .program) else cfg.buildCmd() orelse return .{ .ok = true, .output = "" });
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), cmd });
    // the very first `zig build` of a project also compiles Zig's build runner: say why it is slow
    const first = !isC(cfg) and cfg.build == null and !u.exists(".zig-cache");
    if (first) u.print("{s}\n", .{u.dim("  first build: Zig also compiles its build system, so this one takes longer")});
    const task = u.Task.begin(if (isC(cfg)) "compiling the C" else "zig build");
    defer task.end();
    // the default `zig build` is started directly, not through `sh`: then its
    // progress (each step, and how many are done) reaches the tree under `task`
    const direct = cfg.build == null and u.eql(cmd, "zig build");
    const r = if (direct) try u.runIn(task, &.{ "zig", "build" }) else try u.runShellIn(task, cmd);
    return .{ .ok = r.ok, .output = u.fmt("{s}{s}", .{ r.stderr, r.stdout }) };
}

// ---- skipping a build that would change nothing --------------------------------

const stamp_path = ".yum/built";
/// `yumc build --force`: start the build tool even when nothing changed.
var always_build = false;
/// The laws held for the program as it is now: the last build checked them,
/// so `yumc test` has nothing left to run.
pub var laws_held = false;

/// One hash of everything the build tool reads: the generated code, the build
/// files yumc writes, the C sources and local headers named in .yumconfig, and
/// the commands themselves. Null when the build is not yumc's own (`build = ...`).
fn buildStamp(cfg: Config, file: ast.File) ?[]const u8 {
    if (cfg.build != null or !compiles(cfg)) return null;
    const base = std.fs.path.stem(file.path);
    var s: u.Str = .empty;
    u.putf(&s, "{s} {s}\n{s}\n", .{ cfg.target, @tagName(cfg.kind), if (isC(cfg)) cCommand(cfg, file.path, .program) else "zig build" });
    if (isC(cfg) and laws.hasLaws(file)) u.putf(&s, "{s}\n", .{cCommand(cfg, file.path, .laws)});
    var paths: std.ArrayList([]const u8) = .empty;
    u.append([]const u8, &paths, cfg.outFile());
    u.append([]const u8, &paths, "build.zig");
    u.append([]const u8, &paths, u.fmt("{s}/c.h", .{cfg.out}));
    u.append([]const u8, &paths, u.fmt("{s}/{s}.h", .{ cfg.out, base }));
    for (cfg.c_sources) |p| u.append([]const u8, &paths, p);
    for (cfg.c_headers) |h| {
        u.append([]const u8, &paths, h);
        for (cfg.c_include) |inc| u.append([]const u8, &paths, u.fmt("{s}/{s}", .{ inc, h }));
    }
    for (paths.items) |p| u.putf(&s, "{s} {s}\n", .{ p, if (u.readFileOrNull(p)) |t| u.hash(t) else "-" });
    return u.hash(s.items);
}

/// Is the program (or library) of the last build still there?
fn hasArtifact(cfg: Config, file: ast.File) bool {
    const base = std.fs.path.stem(file.path);
    if (isC(cfg)) {
        if (cfg.kind == .lib) return u.exists(u.fmt("{s}/lib{s}.a", .{ cfg.out, base }));
        return u.exists(u.fmt("{s}/main", .{cfg.out})) or u.exists(u.fmt("{s}/main.exe", .{cfg.out}));
    }
    if (cfg.kind == .lib) return u.exists("zig-out/lib");
    return u.exists(u.fmt("zig-out/bin/{s}", .{base})) or u.exists(u.fmt("zig-out/bin/{s}.exe", .{base}));
}

/// Build, then check the laws (no tokens: yumc wrote the tests). When the
/// last build succeeded on exactly these inputs, neither is started again.
fn buildAndCheck(cfg: Config, file: ast.File) !BuildResult {
    const stamp = buildStamp(cfg, file);
    if (stamp) |now| if (!always_build and hasArtifact(cfg, file)) if (u.readFileOrNull(stamp_path)) |was| {
        if (u.eql(u.trim(was), now)) {
            u.print("{s} the program is up to date: nothing to compile\n", .{u.cyan("yumc:")});
            laws_held = true;
            return .{ .ok = true, .output = "" };
        }
    };
    std.Io.Dir.cwd().deleteFile(u.io, stamp_path) catch {};
    const br = try buildChecked(cfg, file);
    if (br.ok) if (stamp) |now| u.writeFile(stamp_path, now) catch {};
    laws_held = br.ok and compiles(cfg);
    return br;
}

fn buildChecked(cfg: Config, file: ast.File) !BuildResult {
    const br = try runBuild(cfg, file);
    if (isC(cfg) and !laws.hasLaws(file)) std.Io.Dir.cwd().deleteFile(u.io, u.fmt("{s}/main_test", .{cfg.out})) catch {};
    if (!br.ok or !compiles(cfg) or !laws.hasLaws(file)) return br;
    if (isC(cfg)) {
        const cmd = u.fmt("{s} && ./{s}/main_test", .{ cCommand(cfg, file.path, .laws), cfg.out });
        u.print("{s} {s} (checking the laws)\n", .{ u.cyan("yumc:"), cmd });
        const task = u.Task.begin("checking the laws");
        defer task.end();
        const r = try u.runShellIn(task, cmd);
        return .{ .ok = r.ok, .output = u.fmt("{s}{s}", .{ r.stderr, r.stdout }) };
    }
    u.print("{s} zig build test (checking the laws)\n", .{u.cyan("yumc:")});
    const task = u.Task.begin("checking the laws");
    defer task.end();
    const r = try u.runIn(task, &.{ "zig", "build", "test" });
    return .{ .ok = r.ok, .output = u.fmt("{s}{s}", .{ r.stderr, r.stdout }) };
}

fn writeBuildFiles(cfg: Config, file: ast.File) !void {
    if (!compiles(cfg)) return;
    const base = std.fs.path.stem(file.path);
    if (cfg.kind == .lib) try u.writeFile(u.fmt("{s}/{s}.h", .{ cfg.out, base }), emit.cHeader(cfg, file, base));
    if (!isC(cfg)) try writeZigBuild(cfg, base);
}

// ---- section cache: every section ever generated, by function hash ------------

const cache_dir = ".yum/cache";

fn cachePath(hash: []const u8) []const u8 {
    return u.fmt("{s}/{s}", .{ cache_dir, hash });
}

/// Where the generated code of functions that are no longer called is kept,
/// so that calling one again costs no tokens: `.yum/unused.zig` or `.c`.
fn unusedPath(cfg: Config) []const u8 {
    return u.fmt(".yum/unused{s}", .{std.fs.path.extension(cfg.outFile())});
}

/// Functions left out of the program (reach.prune) keep their generated code
/// in `unusedPath`; one that is called again gets it back from there, as if
/// it had never left the output.
fn parkUnused(cfg: Config, whole: ast.File, live: ast.File, prev: *?Sections) void {
    const cp = cfg.comment();
    const path = unusedPath(cfg);
    const parked: Sections = if (u.readFileOrNull(path)) |t| (parseSections(t, cp) catch Sections{}) else .{};
    // called again: back where the build looks for it
    for (live.fns) |f| {
        if (prev.* != null and prev.*.?.get(f.name) != null) continue;
        const text = parked.get(f.name) orelse continue;
        if (prev.* == null) prev.* = .{};
        setSection(&prev.*.?, f.name, text);
    }
    // left out: kept aside
    var keep: u.Str = .empty;
    for (whole.fns) |f| {
        if (live.findFn(f.name) != null) continue;
        const text = (if (prev.*) |p| p.get(f.name) else null) orelse parked.get(f.name) orelse continue;
        u.putf(&keep, "{s}\n\n", .{text});
    }
    if (keep.items.len > 0) {
        u.writeFile(path, keep.items) catch {};
    } else if (parked.names.items.len > 0) {
        u.writeFile(path, "") catch {};
    }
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
pub fn build(cfg: Config, whole: ast.File, warnings: []const ast.Diag, opts: BuildOptions) !bool {
    // a function the program never runs is left out (reach.zig, W120)
    const file = reachability.prune(whole, cfg.kind == .lib);
    // objects that never leave their block are freed where it ends (autofree.zig)
    autofree.apply(file);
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
    parkUnused(cfg, whole, file, &prev);

    // step 4: what is dirty, and can we avoid the AI for it?
    for (opts.redo) |n| if (file.findFn(n) == null) {
        u.print("{s} `--redo={s}`: there is no function `{s}`\n", .{ u.red("error:"), n, n });
        return false;
    };
    var dirty: std.ArrayList([]const u8) = .empty;
    var reused: usize = 0; // sections kept or restored without the AI
    var tri_names: std.ArrayList([]const u8) = .empty;
    var tri_pairs: std.ArrayList([]const same.Pair) = .empty;
    for (file.fns) |f| {
        const h = canon.fnHash(file, f, cfg, filler);
        const locked = if (lock) |l| l.find(f.name) else null;
        const sec = if (prev) |p| p.get(f.name) else null;
        var reason: ?[]const u8 = null;
        if (opts.force or contains(opts.redo, f.name)) {
            reason = "forced";
        } else if (locked == null) {
            reason = "new";
        } else if (!u.eql(locked.?.hash, h)) {
            reason = "changed";
        } else if (sec == null) {
            reason = "missing from the output";
        }
        if (contains(opts.fixed, f.name)) {
            u.append([]const u8, &dirty, f.name);
            u.print("  {s} {s} {s}\n", .{ u.yellow("~"), f.name, u.dim("(fixed by yumc fix)") });
            continue;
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
        if (opts.force or contains(opts.redo, f.name)) {
            u.append([]const u8, &dirty, f.name);
            u.print("  {s} {s} {s}\n", .{ mark, f.name, u.dim(if (opts.force) "(forced)" else "(redo)") });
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
    if (compiles(cfg)) return buildCompiled(cfg, file, opts, prev, current, lock, dirty.items, filler);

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
        u.print("{s}\n\n---\n\n{s}\n", .{ backend.withPreamble(system), user });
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
/// The contradiction check costs a call of its own, worth it only before a call
/// to a dearer model. When every hole goes to the triage model anyway, the
/// filler is asked to report contradictions in its answer instead.
fn foldsContradictions(cfg: Config, plan: anytype) bool {
    if (u.eql(cfg.contradictions, "off") or u.eql(cfg.triage, "off")) return false;
    for (plan) |b| if (!u.eql(b.model, cfg.triage)) return false;
    return true;
}

const contradictions_rule =
    \\
    \\Also, before the holes: if two plain-language lines (or a line and the code) clearly
    \\cannot both be true ("2D" and "a 3D camera", "never exits" and "quit on Escape"), add a
    \\section `#contradictions` with one line each, `L<a> L<b>: short reason`, then fill the
    \\holes as usual. Leave the section out otherwise: ambiguity, missing details, steps in
    \\sequence, different cases of an `if`, and a line that does more than the code next to it
    \\are not contradictions. If in doubt, leave it out.
    \\
;

fn withContradictions(system: []const u8, fold: bool) []const u8 {
    return if (fold) u.fmt("{s}{s}", .{ system, contradictions_rule }) else system;
}

/// The `#contradictions` section of a fill answer: each line is shown. False
/// when they stop the build (`contradictions = stop`).
fn foldedContradictions(cfg: Config, file: ast.File, answer: []const u8) bool {
    const body = blockBody(parseReply(answer, cfg.comment()), "contradictions") orelse return true;
    var found: usize = 0;
    for (u.splitLines(body)) |line| {
        const t = u.trim(line);
        if (t.len == 0 or u.eql(t, "NONE")) continue;
        found += 1;
        u.print("{s} {s}: {s}\n", .{ u.yellow("contradiction?"), file.path, t });
    }
    if (found == 0 or u.eql(cfg.contradictions, "warn")) return true;
    u.print("{s} the source seems to contradict itself, so the filled holes were not used.\n" ++
        "       Fix it, or set `contradictions = warn` in .yumconfig if the check is wrong.\n", .{u.red("error:")});
    return false;
}

fn contradictionCheck(cfg: Config, file: ast.File, filler: []const []const u8, dirty: []const []const u8) bool {
    if (u.eql(cfg.contradictions, "off") or u.eql(cfg.triage, "off") or dirty.len == 0) return true;
    var q: u.Str = .empty;
    var pr: canon.Printer = .{ .filler = filler, .numbered = true };
    for (file.attrs) |a| pr.attr(a);
    for (file.lets) |l| pr.let(l);
    for (file.fns) |f| {
        if (contains(dirty, f.name)) pr.fnDecl(f) else u.putf(&pr.out, "{s} {{ ... }}\n", .{canon.signature(f)});
    }
    u.put(&q, pr.out.items);
    const system =
            \\You check a program written in Yum, a language that mixes code with plain-language
            \\lines (`| text`, marked L<n>) and style attributes (`~ key: value`, which apply to their scope; a
            \\deeper attribute overrides an outer one with the same key). Find real contradictions:
            \\two parts that cannot both be satisfied (for example "2D" and "a 3D camera", "never
            \\exits" and "quit on Escape", a return type and a description that disagree).
            \\Rules you must assume: `explicit { code }` is pasted inline as written and everything it
            \\declares stays visible to the lines after it; backticked names are real variables or
            \\functions; scoping and types are checked by the compiler, not by you.
            \\Do NOT report: ambiguity, missing details, scope or type questions, style opinions,
            \\steps that happen in sequence (open then close), different cases of an `if`, or
            \\overridden attributes, or a plain-language line that does something else or something
            \\more than the code next to it (code prints a count and the text asks for a list of the
            \\items: both simply happen, one after the other). Lines of code never contradict a
            \\plain-language line by doing less. Report only requirements that clearly cannot both be true; if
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
    if (isC(cfg)) {
        // the standard headers come with the runtime (the `builtins` section, above this one)
        u.putf(&s, "{s} yum:begin prelude\n", .{cp});
        const body = emit_c.preludeBody(depHeaders(cfg));
        if (body.len > 0) u.putf(&s, "{s}\n", .{body});
        u.putf(&s, "{s} yum:end prelude", .{cp});
        return s.items;
    }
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
/// Functions whose prose holes are filled again even if their text is unchanged
/// (`--redo`, `--force`): what the AI wrote before is not reused.
var refill_all: bool = false;
var refill: []const []const u8 = &.{};

fn compileAll(cfg: Config, file: ast.File, prev: ?Sections, dirty: []const []const u8, filler: []const []const u8) []FnState {
    var states: std.ArrayList(FnState) = .empty;
    for (file.fns) |*f| {
        const old = if (prev) |p| p.get(f.name) else null;
        var st: FnState = .{ .f = f, .dirty = contains(dirty, f.name) };
        if (!st.dirty and old != null and !emit.isCompiled(old.?)) {
            st.legacy = old.?; // written whole by the AI earlier: keep it as it is
            u.append(FnState, &states, st);
            continue;
        }
        st.comp = if (isC(cfg)) emit_c.compileFn(file, f.*, filler) else emit.compileFn(file, f.*, filler);
        const again = refill_all or contains(refill, f.name);
        if (old) |o| if (emit.isCompiled(o) and !again) {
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
    var fns: u.Str = .empty;
    for (states) |st| u.putf(&fns, "\n{s}\n", .{try fnSectionText(cfg, st)});
    const law_sec = laws.section(cfg, file);
    if (isC(cfg)) {
        // C reads top to bottom: the runtime (with the standard headers), your
        // headers, the types and prototypes, and then the functions
        const exports = emit_c.exportsSection(cfg, file);
        u.putf(&out, "\n{s}\n\n{s}\n", .{ emit_c.builtinsSection(cfg, fns.items), prelude });
        const body = emit_c.typesBody(file, null);
        const cp = cfg.comment();
        if (u.trim(body).len > 0) u.putf(&out, "\n{s} yum:begin types\n{s} Compiled by yumc from the declarations in {s}, not by the AI.\n{s}{s} yum:end types\n", .{ cp, cp, file.path, body, cp });
        u.put(&out, fns.items);
        if (exports.len > 0) u.putf(&out, "\n{s}\n", .{exports});
        if (law_sec.len > 0) u.putf(&out, "\n{s}\n", .{law_sec});
        return out.items;
    }
    u.putf(&out, "\n{s}\n", .{prelude});
    const types = emit.typesSection(cfg, file);
    if (types.len > 0) u.putf(&out, "\n{s}\n", .{types});
    const exports = emit.exportsSection(cfg, file);
    const builtins = emit.builtinsSection(cfg, u.fmt("{s}{s}", .{ fns.items, exports }));
    if (builtins.len > 0) u.putf(&out, "\n{s}\n", .{builtins});
    u.put(&out, fns.items);
    if (exports.len > 0) u.putf(&out, "\n{s}\n", .{exports});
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

/// A hole the AI is asked about in one call. Its place in the list is the
/// number the prompt and the reply use (`#1`, `#2`, ...): short to write, and
/// output tokens are the expensive ones.
const HoleRef = struct { st: usize, hole: usize };

fn holeRefs(states: []const FnState, only_open: bool) []const HoleRef {
    var out: std.ArrayList(HoleRef) = .empty;
    for (states, 0..) |st, si| if (st.comp) |cmp| for (cmp.holes, 0..) |h, hi| {
        if (only_open and h.code != null) continue;
        u.append(HoleRef, &out, .{ .st = si, .hole = hi });
    };
    return out.items;
}

fn refNumber(refs: []const HoleRef, st: usize, hole: usize) ?usize {
    for (refs, 0..) |r, i| if (r.st == st and r.hole == hole) return i + 1;
    return null;
}

/// What a call contains, so the system prompt explains only that.
const Needs = struct {
    stmt: bool = false,
    block: bool = false,
    cond: bool = false,
    law: bool = false,
    /// `// § text` hints
    hint: bool = false,
    /// `~` moods
    mood: bool = false,
    /// `// law: expr` notes
    law_note: bool = false,
    /// `std.ArrayList`
    lists: bool = false,
    /// prose about the time or the date
    clock: bool = false,
    /// `// filled: text` lines
    /// `ref:` lines: what a `$name` in a hole is
    refs: bool = false,
    filled: bool = false,
    /// compiled lines shortened with `…`
    cut: bool = false,
    /// the prompt the rules are for
    text: []const u8 = "",

    const everything: Needs = .{ .filled = true, .stmt = true, .block = true, .cond = true, .law = true, .hint = true, .mood = true, .law_note = true, .lists = true };

    fn of(states: []const FnState, refs: []const HoleRef, user: []const u8) Needs {
        var n: Needs = .{ .text = user };
        for (refs) |r| switch (states[r.st].comp.?.holes[r.hole].kind) {
            .stmt => n.stmt = true,
            .block => n.block = true,
            .cond => n.cond = true,
            .law => n.law = true,
        };
        // the clock: asked about only when the prose is about time
        for (refs) |r| {
            var words = wordSet(states[r.st].comp.?.holes[r.hole].text);
            for (clock_words) |w| if (words.contains(w)) {
                n.clock = true;
            };
        }
        n.hint = std.mem.indexOf(u8, user, "// \xc2\xa7 ") != null;
        n.mood = std.mem.indexOf(u8, user, "~ ") != null;
        n.law_note = std.mem.indexOf(u8, user, "// law: ") != null;
        n.lists = std.mem.indexOf(u8, user, "ArrayList") != null;
        n.filled = std.mem.indexOf(u8, user, "filled: ") != null;
        n.refs = std.mem.indexOf(u8, user, "  ref: `") != null;
        n.cut = std.mem.indexOf(u8, user, cut_mark) != null;
        return n;
    }
};

/// The rule for holes whose text has `$name` references (shown in backticks).
const ref_rule =
    \\- A name in backticks in a hole's text is that exact variable, function or type; the
    \\  `ref:` lines under the hole say what each one is in the compiled code. Use that one.
    \\
;

/// Words in prose that mean the hole will ask for the time.
const clock_words = [_][]const u8{
    "today",   "tomorrow", "yesterday", "now",      "time",   "clock",    "date",   "weekday", "weekend",
    "monday",  "tuesday",  "wednesday", "thursday", "friday", "saturday", "sunday", "hour",    "minute",
    "month",   "year",     "timestamp", "elapsed",  "timer",
};

/// The effort of the first attempt at a hole. Most of what a call costs is the
/// model's thinking, and a wrong answer is caught by the build, so the first
/// try is cheap (`first_effort`) and only repairs get the full `effort`. With
/// C libraries the first try gets the full effort: those holes are hard.
fn firstEffort(cfg: Config) []const u8 {
    if (cfg.deps.len > 0 or u.eql(cfg.first_effort, "off")) return cfg.effort;
    // never more than the user asked for
    const order = [_][]const u8{ "low", "medium", "high", "xhigh", "max" };
    var first: usize = order.len;
    var full: usize = order.len;
    for (order, 0..) |o, i| {
        if (u.eql(o, cfg.first_effort)) first = i;
        if (u.eql(o, cfg.effort)) full = i;
    }
    return if (first < full) cfg.first_effort else cfg.effort;
}

/// Stands for compiled code yumc left out of the prompt.
const cut_mark = "\xe2\x80\xa6";

/// Longest line of compiled code that is shown whole.
const max_shown = 100;

/// A long line of compiled code, shortened. The AI can't change compiled code,
/// so it needs the names and types a line declares, not a long initializer or
/// every argument of a print. Only the prompt is shortened, never the output.
fn shorten(line: []const u8) []const u8 {
    const t = u.trimRight(line);
    if (t.len <= max_shown or t[t.len - 1] != ';') return line;
    const body = u.trim(t);
    if (u.startsWith(body, "const ") or u.startsWith(body, "var ")) {
        const eq = std.mem.indexOf(u8, t, " = ") orelse return line;
        const colon = std.mem.indexOfScalar(u8, t, ':') orelse return line;
        if (colon > eq or eq > max_shown) return line; // no type before the `=`: keep the value
        return u.fmt("{s} = {s};", .{ t[0..eq], cut_mark });
    }
    if (u.startsWith(body, "std.debug.print(")) {
        // what is printed says more than the format string: keep the first arguments
        const args = std.mem.indexOf(u8, t, "\", .{") orelse return line;
        const head = std.mem.indexOf(u8, t, "std.debug.print(").? + "std.debug.print(".len;
        var end: usize = @min(t.len - 1, args + 3 + 60);
        while (end > args + 3 and (t[end] & 0xC0) == 0x80) end -= 1; // not inside a UTF-8 character
        return u.fmt("{s}{s}, {s}{s});", .{ t[0..head], cut_mark, t[args + 3 .. end], cut_mark });
    }
    // C: `Type name = long value;` keeps its type and name, a printf its arguments
    if (u.startsWith(body, "printf(\"")) {
        const args = std.mem.indexOf(u8, t, "\", ") orelse return line;
        const head = std.mem.indexOf(u8, t, "printf(").? + "printf(".len;
        var end: usize = @min(t.len - 2, args + 3 + 60);
        while (end > args + 3 and (t[end] & 0xC0) == 0x80) end -= 1;
        return u.fmt("{s}{s}, {s}{s});", .{ t[0..head], cut_mark, t[args + 3 .. end], cut_mark });
    }
    if (std.mem.indexOf(u8, body, " = ")) |eq| {
        const lhs = body[0..eq];
        if (eq <= max_shown and std.mem.indexOfScalar(u8, lhs, ' ') != null and std.mem.indexOfAny(u8, lhs, "([.{\"") == null and !u.startsWith(lhs, "return ")) {
            return u.fmt("{s}{s} = {s};", .{ t[0 .. t.len - u.trimRight(body).len], lhs, cut_mark });
        }
    }
    return line;
}

fn isLineMarker(t: []const u8) bool {
    const p = "// yum:L";
    if (!u.startsWith(t, p) or t.len == p.len) return false;
    for (t[p.len..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// The skeleton shown to the AI: holes it must write marked `FILL #N`, the
/// others noted as filled, long compiled lines shortened, and blocks of
/// compiled code that hold no open hole left out.
/// `short` is false when the text is only used to work out what the holes can reach.
fn promptSkeleton(st: FnState, st_index: usize, refs: []const HoleRef, short: bool) []const u8 {
    var s: u.Str = .empty;
    promptLines(&s, st.comp.?, st.comp.?.skeleton, null, st_index, refs, short);
    return pruneBlocks(s.items);
}

/// The lines of `text` (a skeleton, or the children of a block hole) for the
/// prompt. Children are written as comments after `lead`, without indentation.
fn promptLines(s: *u.Str, cmp: emit.Compiled, text: []const u8, lead: ?[]const u8, st_index: usize, refs: []const HoleRef, short: bool) void {
    for (u.splitLines(u.trimRight(text))) |tagged| {
        // the Yum line tags are for crash reports: the AI never pays for them
        const line = emit.stripMark(tagged);
        const t = u.trim(line);
        const indent = lead orelse line[0 .. line.len - t.len];
        if (isLineMarker(t)) continue; // the FILL lines carry the line numbers that matter
        if (!u.startsWith(t, "// yum:fill ")) {
            u.putf(s, "{s}{s}\n", .{ indent, u.trim(if (short) shorten(line) else line) });
            continue;
        }
        const id = t["// yum:fill ".len..];
        for (cmp.holes, 0..) |h, hi| if (u.eql(h.id, id)) {
            const number = refNumber(refs, st_index, hi);
            // the children of a block hole: a nested hole shows its own text
            var kids: u.Str = .empty;
            const tag = if (lead == null) "// " else "";
            if (h.kind == .block) promptLines(&kids, cmp, h.children, u.fmt("{s}{s}  ", .{ indent, tag }), st_index, refs, short);
            if (number) |n| {
                u.putf(s, "{s}{s}FILL #{d} ({s}, L{d}): {s}\n", .{ indent, tag, n, @tagName(h.kind), h.line, dollar.plain(h.text) });
                for (h.refs) |r| u.putf(s, "{s}{s}  ref: {s}\n", .{ indent, tag, r });
                if (h.kind == .block) u.putf(s, "{s}{s}  compiled children that go at its `// yum:children` line:\n{s}", .{ indent, tag, kids.items });
            } else {
                u.putf(s, "{s}{s}filled: {s}\n", .{ indent, tag, dollar.plain(h.text) });
                // a filled block is only opened up for a hole inside it that is still to fill
                if (std.mem.indexOf(u8, kids.items, "FILL #") != null) u.put(s, kids.items);
            }
        };
    }
}

/// Fewest lines of a block that are worth replacing with one `…` line.
const min_pruned = 3;

fn indentOf(line: []const u8) usize {
    var n: usize = 0;
    while (n < line.len and line[n] == ' ') n += 1;
    return n;
}

/// `text` without the bodies of the blocks (`if`, loops, `match` cases) that
/// hold no hole to fill: nothing declared in them is visible to a hole, so
/// their header line says enough. yumc writes the skeleton itself, so a block
/// is a line ending in `{` up to the next `}` at the same indentation.
fn pruneBlocks(text: []const u8) []const u8 {
    const lines = u.splitLines(u.trimRight(text));
    var out: u.Str = .empty;
    var i: usize = 0;
    while (i < lines.len) : (i += 1) {
        const line = lines[i];
        u.putf(&out, "{s}\n", .{line});
        const t = u.trim(line);
        const ind = indentOf(line);
        // not the function itself (no indentation), and not a comment
        // nor a bare `{`: the loop inside it has the header worth keeping
        if (ind == 0 or t.len < 2 or t[t.len - 1] != '{' or u.startsWith(t, "//")) continue;
        var j = i + 1;
        var open = false;
        while (j < lines.len) : (j += 1) {
            if (u.trim(lines[j]).len == 0) continue;
            if (indentOf(lines[j]) <= ind) break;
            if (std.mem.indexOf(u8, lines[j], "FILL #") != null) open = true;
        }
        if (open or j >= lines.len or j - i - 1 < min_pruned) continue;
        if (indentOf(lines[j]) != ind or !u.startsWith(u.trim(lines[j]), "}")) continue;
        u.putf(&out, "{s}    {s}\n", .{ line[0..ind], cut_mark });
        i = j - 1;
    }
    return out.items;
}

var zig_version: ?[]const u8 = null;

/// The installed Zig version, asked for once per build.
fn zigVersion() []const u8 {
    if (zig_version) |v| return v;
    const ver = u.run(&.{ "zig", "version" }) catch {
        zig_version = "";
        return "";
    };
    zig_version = u.trimRight(u.trim(ver.stdout));
    return zig_version.?;
}

/// The rules for filling holes. Only what this call needs is sent: a rule
/// about something the call doesn't contain is paid for and never used.
fn holesSystemPrompt(cfg: Config, needs: Needs) []const u8 {
    if (isC(cfg)) return holesSystemPromptC(cfg, needs, needs.text);
    var s: u.Str = .empty;
    u.put(&s,
        \\You are the second half of yumc, the Yum compiler. yumc has compiled all the code of the
        \\program to Zig. Where the source had a plain-language line it left a HOLE, and you write
        \\the Zig for the holes you are asked for. Reply with the sections only: no explanations,
        \\no markdown fences.
        \\
        \\Hole kinds:
        \\
    );
    if (needs.stmt) u.put(&s, "- stmt: Zig statements that do what the text says.\n");
    if (needs.block) u.put(&s,
        \\- block: Zig code that does what the text says, around exactly one line
        \\  `// yum:children` where yumc puts the compiled nested statements (a loop body, say).
        \\
    );
    if (needs.cond) u.put(&s, "- cond: a single Zig boolean expression, nothing else. When the text also asks for work\n  first (read input into a variable, say), do it in a labeled block: `blk: { ...; break :blk ok; }`.\n");
    if (needs.law) u.put(&s, "- law: the body of a Zig test that checks the property.\n");
    u.put(&s,
        \\
        \\Rules:
        \\- Compiled code and signatures are fixed. The holes of a function share its scope, in
        \\  order: a hole may declare variables that later holes use. Use the compiled variables
        \\  the text mentions.
        \\
    );
    if (needs.hint) u.put(&s, "- `// \xc2\xa7 text` is a hint from the programmer for the holes near it: a \"by the way\", not a step.\n");
    if (needs.mood) u.put(&s, "- `~ key: value` is the mood or style of the code in its scope (program or function).\n");
    if (needs.law_note) u.put(&s, "- `// law: expr` is a property of the function that yumc tests: your code must make it hold.\n");
    if (needs.filled) u.put(&s, "- `// filled: text` is a hole that already has its code. It is done: never do its work in another hole.\n");
    if (needs.refs) u.put(&s, ref_rule);
    if (needs.cut) u.putf(&s, "- `{s}` stands for compiled code left out to save space; you never need it.\n", .{cut_mark});
    const ver = zigVersion();
    u.putf(&s,
        \\- Zig{s}{s}: unused locals and parameters are errors (discard with `_ = x;`), and so is a
        \\  `var` that never changes. A function returns errors only if its signature says `!T`;
        \\  otherwise handle them with `catch`. Parameters are immutable. Yum's `int` is i64.
        \\  Prefer simple std APIs: `std.debug.print`, `std.math`, `std.Random.DefaultPrng`,
        \\  fixed-size arrays.
        \\
    , .{ if (ver.len > 0) " " else "", ver });
    if (needs.lists) u.put(&s, "- `std.ArrayList(T)` is unmanaged: `.empty`, `list.append(std.heap.page_allocator, x)`.\n");
    if (needs.clock) u.put(&s, "- The time: this Zig has no `std.time.timestamp`. libc is linked: put `extern \"c\" fn time(t: ?*i64) i64;` in the helpers and call `time(null)` (seconds since 1970, UTC).\n");
    const headers = depHeaders(cfg);
    if (headers.len > 0) {
        u.put(&s, "- C libraries are `const c = @import(\"c\");` (no `@cImport`), translated from:");
        for (headers) |h| u.putf(&s, " {s}", .{h});
        u.put(&s, ". Use them as `c.glfwInit()`, `c.GL_QUADS` and so on.\n");
    }
    u.putf(&s,
        \\- Functions, types or state a hole needs go in `#helpers NAME` (NAME = its function),
        \\  written whole each time. Imports and shared helpers go in `#prelude` (it already
        \\  imports `std`): send it only when it must change, and then whole.
        \\- If the text is ambiguous or contradicts itself, take the most sensible reading and say
        \\  so in a `{s} yum:note ...` comment in the hole.
        \\
        \\Reply format: a line `#N`, then the code of hole N, for every hole asked for:
        \\#1
        \\(code)
        \\#2
        \\(code)
        \\
    , .{cfg.comment()});
    return s.items;
}

/// The same rules for `target = c`.
fn holesSystemPromptC(cfg: Config, needs: Needs, user: []const u8) []const u8 {
    var s: u.Str = .empty;
    u.put(&s,
        \\You are the second half of yumc, the Yum compiler. yumc has compiled all the code of the
        \\program to C. Where the source had a plain-language line it left a HOLE, and you write
        \\the C for the holes you are asked for. Reply with the sections only: no explanations,
        \\no markdown fences.
        \\
        \\Hole kinds:
        \\
    );
    if (needs.stmt) u.put(&s, "- stmt: C statements that do what the text says.\n");
    if (needs.block) u.put(&s,
        \\- block: C code that does what the text says, around exactly one line
        \\  `// yum:children` where yumc puts the compiled nested statements (a loop body, say).
        \\
    );
    if (needs.cond) u.put(&s, "- cond: a single C expression that is true or false, nothing else (no `;` after it). When the text\n  also asks for work first (read input into a variable, say), use a statement expression: `({ ...; ok; })`.\n");
    if (needs.law) u.put(&s, "- law: statements in an `int` function that checks the property: `return 0;` where it fails (yumc ends it with `return 1;`).\n");
    u.put(&s,
        \\
        \\Rules:
        \\- Compiled code and signatures are fixed. The holes of a function share its scope, in
        \\  order: a hole may declare variables that later holes use. Use the compiled variables
        \\  the text mentions.
        \\
    );
    if (needs.hint) u.put(&s, "- `// \xc2\xa7 text` is a hint from the programmer for the holes near it: a \"by the way\", not a step.\n");
    if (needs.mood) u.put(&s, "- `~ key: value` is the mood or style of the code in its scope (program or function).\n");
    if (needs.law_note) u.put(&s, "- `// law: expr` is a property of the function that yumc tests: your code must make it hold.\n");
    if (needs.filled) u.put(&s, "- `// filled: text` is a hole that already has its code. It is done: never do its work in another hole.\n");
    if (needs.refs) u.put(&s, ref_rule);
    if (needs.cut) u.putf(&s, "- `{s}` stands for compiled code left out to save space; you never need it.\n", .{cut_mark});
    u.put(&s,
        \\- C11. Yum's `int` is `int64_t` (print with `%lld` and a `(long long)` cast), `float` is
        \\  `double`, `str` is `const char *` (never NULL), `bool` is `bool`. Included already:
        \\  <ctype.h> <limits.h> <math.h> <stdbool.h> <stdint.h> <stdio.h> <stdlib.h> <string.h>
        \\  <time.h>. Memory you allocate
        \\  is not freed: values live as long as the program.
        \\
    );
    const has = struct {
        fn has(text: []const u8, word: []const u8) bool {
            return std.mem.indexOf(u8, text, word) != null;
        }
    }.has;
    if (has(user, "yum_list_")) u.put(&s, "- A list `[T]` is `yum_list_T { T *items; int64_t len, cap; }`: `xs.items[i]`, `xs.len`, an empty one is `{0}`, and `YUM_PUSH(xs, value);` appends.\n");
    if (has(user, "yum_opt_")) u.put(&s, "- An optional `?T` is `yum_opt_T { bool has; T value; }`; none is `{0}`.\n");
    if (has(user, "typedef enum")) u.put(&s, "- An enum value is `Type_name` (Yum's `Color.red` is `Color_red`); `Type_names[value]` is its name as a string.\n");
    if (has(user, "int tag;")) u.put(&s, "- A union is `struct { int tag; union { ... } as; }`: the tag is `Type_variant`, the payload `value.as.variant`.\n");
    if (has(user, "yum_err")) u.put(&s, "- A function that can fail (Yum's `!T`) reports it with `yum_err = 1; yum_err_msg = \"why\";` and returns. After calling one, pass the error on: `if (yum_err) return ...;`.\n");
    if (needs.clock) u.put(&s, "- The time: `time(NULL)` (seconds since 1970, UTC); <time.h> is included.\n");
    const headers = depHeaders(cfg);
    if (headers.len > 0) {
        u.put(&s, "- Included C headers:");
        for (headers) |h| u.putf(&s, " {s}", .{h});
        u.put(&s, ". yumc links them; use their functions directly.\n");
    }
    u.putf(&s,
        \\- Functions, types or state a hole needs go in `#helpers NAME` (NAME = its function),
        \\  written whole each time, as `static`. More `#include`s and shared helpers go in
        \\  `#prelude`: send it only when it must change, and then whole.
        \\- If the text is ambiguous or contradicts itself, take the most sensible reading and say
        \\  so in a `{s} yum:note ...` comment in the hole.
        \\
        \\Reply format: a line `#N`, then the code of hole N, for every hole asked for:
        \\#1
        \\(code)
        \\#2
        \\(code)
        \\
    , .{cfg.comment()});
    return s.items;
}

/// Lower-case words of `text` (letters and digits; `_` separates too).
fn wordSet(text: []const u8) std.StringHashMap(void) {
    var set = std.StringHashMap(void).init(u.gpa);
    var cur: u.Str = .empty;
    var i: usize = 0;
    while (i <= text.len) : (i += 1) {
        const ch: u8 = if (i < text.len) text[i] else ' ';
        if (std.ascii.isAlphanumeric(ch)) {
            cur.append(u.gpa, std.ascii.toLower(ch)) catch u.oom();
        } else if (cur.items.len > 0) {
            set.put(cur.items, {}) catch u.oom();
            cur = .empty;
        }
    }
    return set;
}

/// Could the holes want to call `name`? True when every part of the name
/// (`open_window`: open, window) is a word of the compiled code or the prose,
/// give or take a plural `s`. Too many hits only cost a line; a miss means the
/// AI sees the name without the signature.
fn inReach(words: *const std.StringHashMap(void), name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '_');
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        var buf: u.Str = .empty;
        for (part) |ch| buf.append(u.gpa, std.ascii.toLower(ch)) catch u.oom();
        const w = buf.items;
        if (words.contains(w) or words.contains(u.fmt("{s}s", .{w}))) continue;
        if (w.len > 1 and w[w.len - 1] == 's' and words.contains(w[0 .. w.len - 1])) continue;
        return false;
    }
    return true;
}

/// The types the holes can meet: those named in `text` (the skeletons, the
/// globals and the constants), and the types their fields use, and so on.
fn typesInReach(file: ast.File, text: []const u8) []const bool {
    const keep = u.gpa.alloc(bool, file.types.len) catch u.oom();
    @memset(keep, false);
    var all: u.Str = .empty;
    u.put(&all, text);
    for (file.lets) |l| u.putf(&all, " {s}", .{l.ty});
    for (file.consts) |k| u.putf(&all, " {s}", .{k.ty});
    var changed = true;
    while (changed) {
        changed = false;
        for (file.types, 0..) |td, i| {
            if (keep[i] or !canon.mentionsWord(all.items, td.name)) continue;
            keep[i] = true;
            changed = true;
            u.putf(&all, " {s}", .{canon.typeText(td)});
        }
    }
    return keep;
}

/// Is `name` left out of the lists of other functions? (It is shown whole, or it is `main`.)
fn hidden(states: []const FnState, shown: []const bool, name: []const u8) bool {
    if (u.eql(name, "main")) return true;
    for (states, 0..) |st, si| if (shown[si] and u.eql(st.f.name, name)) return true;
    return false;
}

/// Does this line of compiled code call `name`?
fn callsName(line: []const u8, name: []const u8) bool {
    if (u.startsWith(u.trim(line), "//")) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, name)) |hit| {
        const end = hit + name.len;
        if ((hit == 0 or !u.isIdentChar(line[hit - 1])) and end < line.len and line[end] == '(') return true;
        from = hit + 1;
    }
    return false;
}

/// Most call sites shown per function.
const max_call_sites = 3;

/// The call tree above a function with holes, `depth` callers up: the lines
/// that call it, as comments. They show what arguments it really gets and what
/// happens to its result. A caller that is shown whole is skipped (no double
/// context), and so is a line that was already given.
fn callSites(out: *u.Str, states: []const FnState, shown: []const bool, name: []const u8, depth: u32) void {
    var targets: std.ArrayList([]const u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    u.append([]const u8, &targets, name);
    u.append([]const u8, &seen, name);
    var d: u32 = 0;
    while (d < depth and targets.items.len > 0) : (d += 1) {
        var next: std.ArrayList([]const u8) = .empty;
        for (targets.items) |target| {
            var given: std.ArrayList([]const u8) = .empty;
            for (states, 0..) |st, si| {
                const cmp = st.comp orelse continue;
                if (shown[si] or u.eql(st.f.name, target)) continue;
                for (u.splitLines(cmp.skeleton)) |line| {
                    if (given.items.len >= max_call_sites) break;
                    if (u.startsWith(line, "pub fn ") or !callsName(line, target)) continue;
                    const site = u.trim(shorten(line));
                    if (contains(given.items, site)) continue;
                    u.append([]const u8, &given, site);
                    if (d == 0) {
                        u.putf(out, "// called in {s}: {s}\n", .{ st.f.name, site });
                    } else u.putf(out, "// {s} is called in {s}: {s}\n", .{ target, st.f.name, site });
                    if (!contains(seen.items, st.f.name)) {
                        u.append([]const u8, &seen, st.f.name);
                        u.append([]const u8, &next, st.f.name);
                    }
                }
            }
        }
        targets = next;
    }
}

/// The user prompt for filling holes: the compiled code around them and only
/// the part of the program they can reach (a slice, as a linker would take).
/// The string constants a function returns, if every return is one (a
/// function that names things: `"the Brave"`, `"the Wise"`). False when a
/// return is worked out, or there are too many to show.
fn givenTexts(stmts: []const ast.Stmt, out: *std.ArrayList([]const u8)) bool {
    for (stmts) |s| switch (s) {
        .ret => |r| {
            const v = r.value orelse return false;
            if (v.kind != .string) return false;
            if (!contains(out.items, v.text)) u.append([]const u8, out, v.text);
            if (out.items.len > 8) return false;
        },
        .intent, .explicit => return false,
        .@"if" => |f| {
            if (!givenTexts(f.then, out)) return false;
            if (f.else_body) |eb| if (!givenTexts(eb, out)) return false;
        },
        .@"while" => |w| if (!givenTexts(w.body, out)) return false,
        .@"for" => |f| if (!givenTexts(f.body, out)) return false,
        .match => |m| for (m.cases) |cs| {
            if (!givenTexts(cs.body, out)) return false;
        },
        else => {},
    };
    return true;
}

fn holesUserPrompt(cfg: Config, file: ast.File, prelude: []const u8, states: []const FnState, refs: []const HoleRef) []const u8 {
    var skel: u.Str = .empty;
    // what the holes can reach is worked out from the code before it is shortened
    var reach: u.Str = .empty;
    const shown = u.gpa.alloc(bool, states.len) catch u.oom();
    @memset(shown, false);
    for (refs) |r| shown[r.st] = true;
    for (states, 0..) |st, si| {
        if (!shown[si]) continue;
        // the compiled Zig shows everything the Yum source would: sending both costs double
        u.putf(&skel, "\n---- fn {s}\n", .{st.f.name});
        if (cfg.context > 0) callSites(&skel, states, shown, st.f.name, cfg.context);
        u.put(&skel, promptSkeleton(st, si, refs, true));
        if (u.trim(st.helpers).len > 0) u.putf(&skel, "\nCurrent helpers for {s}:\n{s}\n", .{ st.f.name, st.helpers });
        // reach: what is shown, before long lines are shortened (a block that was left out reaches nothing)
        u.putf(&reach, "{s}\n", .{promptSkeleton(st, si, refs, false)});
    }

    var s: u.Str = .empty;
    if (cfg.deps.len > 0) {
        u.put(&s, "Libraries (deps):");
        for (cfg.deps) |d| u.putf(&s, " {s}", .{d});
        u.put(&s, "\n");
    }
    if (file.attrs.len > 0) {
        u.put(&s, "Mood of the whole program:\n");
        for (file.attrs) |a| u.putf(&s, "~ {s}: {s}\n", .{ a.key, a.value });
    }
    if (!u.eql(u.trimRight(prelude), u.trimRight(defaultPrelude(cfg)))) u.putf(&s, "\nCurrent prelude:\n{s}\n", .{prelude});

    const keep = typesInReach(file, reach.items);
    const types = if (isC(cfg)) emit_c.typesBody(file, keep) else emit.typesBody(file, keep);
    if (u.trim(types).len > 0) u.putf(&s, "\nCompiled types, constants and globals in reach:\n{s}", .{u.trimRight(types)});
    var others: u.Str = .empty;
    for (file.types, 0..) |td, i| {
        if (td.kind == .@"opaque") {
            u.putf(&s, "\nThe prelude must define `pub const {s}` ({s}); yumc uses the name as a type.", .{ td.name, td.desc orelse "a type" });
        } else if (!keep[i]) u.putf(&others, " {s}", .{td.name});
    }
    if (others.items.len > 0) u.putf(&s, "\nOther types (names taken):{s}", .{others.items});
    if (s.items.len > 0) u.put(&s, "\n");

    // The call tree below the holes, `context` calls deep. Level 1: the functions the shown
    // code or prose names. Each further level: what the level before it calls.
    const words = wordSet(reach.items);
    const level = u.gpa.alloc(u32, file.fns.len) catch u.oom();
    @memset(level, 0);
    for (file.fns, 0..) |f, fi| {
        if (cfg.context > 0 and !hidden(states, shown, f.name) and inReach(&words, f.name)) level[fi] = 1;
    }
    var depth: u32 = 1;
    while (depth < cfg.context) : (depth += 1) {
        for (file.fns, 0..) |f, fi| {
            if (level[fi] != depth) continue;
            var callees: std.ArrayList([]const u8) = .empty;
            canon.collectCallees(f.body, &callees);
            for (file.fns, 0..) |g, gi| {
                if (level[gi] == 0 and !hidden(states, shown, g.name) and contains(callees.items, g.name)) level[gi] = depth + 1;
            }
        }
    }
    var sigs: u.Str = .empty;
    var names: u.Str = .empty;
    for (file.fns, 0..) |f, fi| {
        if (hidden(states, shown, f.name)) continue;
        if (level[fi] == 0) {
            u.putf(&names, " {s}", .{f.name});
            continue;
        }
        u.putf(&sigs, "{s}\n", .{sigOf(cfg, file, f)});
        // a function that gives one of a few fixed texts: the hole that uses it must know them
        if (level[fi] == 1 and u.eql(std.mem.trimStart(u8, f.ret_type orelse "", "!"), "str")) {
            var texts: std.ArrayList([]const u8) = .empty;
            if (givenTexts(f.body, &texts) and texts.items.len > 0) {
                u.put(&sigs, "    // gives:");
                for (texts.items, 0..) |t, ti| u.putf(&sigs, "{s} {s}", .{ if (ti > 0) "," else "", t });
                u.put(&sigs, "\n");
            }
        }
        // what a directly reachable function promises costs a line and saves a wrong guess
        var laws_shown: usize = 0;
        if (level[fi] == 1) for (f.body) |stmt| {
            if (stmt == .law and stmt.law.expr != null and laws_shown < 2) {
                u.putf(&sigs, "    // law: {s}\n", .{stmt.law.text});
                laws_shown += 1;
            }
        };
    }
    if (sigs.items.len > 0) u.putf(&s, "\nFunctions in reach:\n{s}", .{sigs.items});
    if (names.items.len > 0) u.putf(&s, "\nOther functions (names taken):{s}\n", .{names.items});

    u.put(&s, skel.items);
    return std.mem.trimStart(u8, s.items, "\n");
}

/// The sections of an answer: a line `#N`, `#helpers NAME`, `#prelude` or
/// `#fn NAME`, then the code up to the next such line (`#` never starts a line
/// of Zig). An answer in the older `yum:begin` ... `yum:end` form still works.
fn parseReply(text: []const u8, cp: []const u8) []const Block {
    var out: std.ArrayList(Block) = .empty;
    var label: ?[]const u8 = null;
    var body: u.Str = .empty;
    for (u.splitLines(cleanResponse(text))) |line| {
        if (replyLabel(u.trim(line))) |l| {
            if (label) |prev| u.append(Block, &out, .{ .label = prev, .body = replyBody(body.items) });
            label = l;
            body = .empty;
            continue;
        }
        if (label == null) continue;
        u.put(&body, line);
        u.put(&body, "\n");
    }
    if (label) |prev| u.append(Block, &out, .{ .label = prev, .body = replyBody(body.items) });
    if (out.items.len == 0) return parseBlocks(text, cp);
    return out.items;
}

fn replyBody(body: []const u8) []const u8 {
    const t = u.trimRight(body);
    return if (t.len == 0) "" else u.fmt("{s}\n", .{t});
}

fn replyLabel(t: []const u8) ?[]const u8 {
    if (t.len < 2 or t[0] != '#') return null;
    const rest = u.trim(t[1..]);
    if (rest.len == 0) return null;
    if (u.eql(rest, "prelude") or u.eql(rest, "contradictions") or u.startsWith(rest, "helpers ") or u.startsWith(rest, "fn ")) return rest;
    for (rest) |ch| if (!std.ascii.isDigit(ch)) return null;
    return rest;
}

/// Apply an answer: the code of the holes in `refs` (by their number), helpers,
/// prelude, legacy fn sections. Returns how many sections were used.
fn applyAnswer(cfg: Config, answer: []const u8, states: []FnState, prelude: *[]const u8, refs: []const HoleRef) usize {
    const cp = cfg.comment();
    const blocks = parseReply(answer, cp);
    var applied: usize = 0;
    for (refs, 0..) |r, i| {
        const h = &states[r.st].comp.?.holes[r.hole];
        const code = blockBody(blocks, u.fmt("{d}", .{i + 1})) orelse blockBody(blocks, u.fmt("hole {s}", .{h.id})) orelse continue;
        h.code = code;
        applied += 1;
    }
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
        }
    }
    if (blockBody(blocks, "prelude")) |p| {
        prelude.* = u.fmt("{s} yum:begin prelude\n{s}{s} yum:end prelude", .{ cp, p, cp });
        applied += 1;
    }
    return applied;
}

test "contradictions ride along with a fill that goes to the cheap model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const cfg: Config = .{};
    const B = struct { model: []const u8 };
    // all cheap: no call of its own; anything dearer: the separate check guards it
    try T.expect(foldsContradictions(cfg, [_]B{.{ .model = cfg.triage }}));
    try T.expect(!foldsContradictions(cfg, [_]B{ .{ .model = cfg.triage }, .{ .model = "claude-opus-5-5" } }));
    var off = cfg;
    off.contradictions = "off";
    try T.expect(!foldsContradictions(off, [_]B{.{ .model = cfg.triage }}));
    try T.expect(std.mem.indexOf(u8, withContradictions("sys", true), "#contradictions") != null);
    try T.expectEqualStrings("sys", withContradictions("sys", false));

    var d: ast.Diags = .{};
    const file = @import("parser.zig").parse("t.yum", "main {\n}\n", &d);
    const with = "#contradictions\nL3 L5: \"2D\" and \"a 3D camera\"\n#1\nx > 3\n";
    try T.expect(foldedContradictions(cfg, file, "#1\nx > 3\n"));
    try T.expect(foldedContradictions(cfg, file, "#contradictions\nNONE\n#1\nx > 3\n"));
    try T.expect(!foldedContradictions(cfg, file, with));
    var warn = cfg;
    warn.contradictions = "warn";
    try T.expect(foldedContradictions(warn, file, with));
    // the holes after the section are still read
    try T.expectEqualStrings("x > 3\n", blockBody(parseReply(with, "//"), "1").?);
}

test "short replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const blocks = parseReply("#1\nconst a = 1;\n@memset(&b, 0);\n\n#2\nx > 3\n#helpers main\nfn h() void {}\n#prelude\nconst std = @import(\"std\");\n", "//");
    try T.expectEqual(@as(usize, 4), blocks.len);
    try T.expectEqualStrings("const a = 1;\n@memset(&b, 0);\n", blockBody(blocks, "1").?);
    try T.expectEqualStrings("x > 3\n", blockBody(blocks, "2").?);
    try T.expectEqualStrings("fn h() void {}\n", blockBody(blocks, "helpers main").?);
    try T.expect(blockBody(blocks, "prelude") != null);
    // the older, longer form is still read
    const old = parseReply("// yum:begin hole main.1\nx();\n// yum:end hole main.1\n", "//");
    try T.expectEqualStrings("x();\n", blockBody(old, "hole main.1").?);

    // long compiled lines are shortened for the prompt, short ones and block openers are not
    const decl = "    const chests: std.ArrayList(Loot) = yum_list1: { var yum_l1: std.ArrayList(Loot) = .empty; yum_l1.appendSlice(a, b) catch @panic(\"oom\"); break :yum_list1 yum_l1; };";
    try T.expectEqualStrings("    const chests: std.ArrayList(Loot) = " ++ cut_mark ++ ";", shorten(decl));
    try T.expectEqualStrings("    var n: u32 = grow(2, 3);", shorten("    var n: u32 = grow(2, 3);"));
    const pr = "    std.debug.print(\"{s} {s} {s} {d} {s} {d} {s} {d} {s} {d}\n\", .{ hero.name, title(hero.class), \"hp:\", hero.hp, \"gold:\", hero.gold, \"items:\", n });";
    try T.expect(u.startsWith(shorten(pr), "    std.debug.print(" ++ cut_mark ++ ", .{ hero.name, title(hero.class), \"hp:\""));

    const words = wordSet("    open the Window; std.debug.print(hero.bag)");
    try T.expect(inReach(&words, "open_window"));
    try T.expect(inReach(&words, "bags"));
    try T.expect(!inReach(&words, "close_window"));
}

// ---- routing: the cheapest model that can do the job ---------------------------

/// Longest prose, in words, a hole may have and still count as simple.
const simple_words = 12;

/// A hole a small model can be trusted with: a short line that asks for a few
/// statements or one condition. Decided by yumc from the source alone; asking
/// a model whether a hole is simple would cost more than it saves.
fn isSimpleHole(h: emit.Hole) bool {
    if (h.kind != .stmt and h.kind != .cond) return false;
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, h.text, " \t");
    while (it.next()) |_| n += 1;
    return n <= simple_words;
}

/// A rough size of a hole's answer in tokens, for comparing costs.
fn estOutput(kind: emit.HoleKind) usize {
    return switch (kind) {
        .cond => 15,
        .stmt => 60,
        .law => 100,
        .block => 150,
    };
}

/// One AI call of a build: some holes and the model that fills them.
const Batch = struct {
    refs: []const HoleRef,
    model: []const u8,
    effort: []const u8,
    system: []const u8,
    user: []const u8,
    simple: bool,

    fn inputTokens(b: Batch) usize {
        return (b.system.len + b.user.len) / 4;
    }

    /// Estimated price of the call in dollars; null when the model's price isn't known.
    fn cost(b: Batch, states: []const FnState) ?f64 {
        const p = backend.price(b.model) orelse return null;
        var out: usize = 0;
        for (b.refs) |r| out += estOutput(states[r.st].comp.?.holes[r.hole].kind);
        return (@as(f64, @floatFromInt(b.inputTokens())) * p[0] + @as(f64, @floatFromInt(out)) * p[1]) / 1_000_000.0;
    }
};

fn makeBatch(cfg: Config, file: ast.File, prelude: []const u8, states: []const FnState, refs: []const HoleRef, simple: bool) Batch {
    const user = holesUserPrompt(cfg, file, prelude, states, refs);
    return .{
        .refs = refs,
        .model = if (simple) cfg.simple else cfg.model,
        .effort = if (simple) "low" else firstEffort(cfg),
        .system = holesSystemPrompt(cfg, Needs.of(states, refs, user)),
        .user = user,
        .simple = simple,
    };
}

/// Split the open holes over the models. A function goes to the `simple` model
/// when every hole it needs is simple; functions are never split, because the
/// holes of one function share a scope. The split is used only when it is
/// estimated to cost less than one call to the main model: a second call
/// repeats the instructions, so it has to earn that back.
fn planBatches(cfg: Config, file: ast.File, prelude: []const u8, states: []const FnState, refs: []const HoleRef) []const Batch {
    var out: std.ArrayList(Batch) = .empty;
    const whole = makeBatch(cfg, file, prelude, states, refs, false);
    // with C libraries even a short line ("open a window") can be hard: don't guess
    const off = u.eql(cfg.simple, "off") or u.eql(cfg.simple, cfg.model) or cfg.deps.len > 0;
    var simple: std.ArrayList(HoleRef) = .empty;
    var rest: std.ArrayList(HoleRef) = .empty;
    if (!off) for (states, 0..) |st, si| {
        var all_simple = true;
        for (refs) |r| if (r.st == si and !isSimpleHole(st.comp.?.holes[r.hole])) {
            all_simple = false;
        };
        for (refs) |r| if (r.st == si) u.append(HoleRef, if (all_simple) &simple else &rest, r);
    };
    if (simple.items.len == 0) {
        u.append(Batch, &out, whole);
        return out.items;
    }
    const cheap = makeBatch(cfg, file, prelude, states, simple.items, true);
    const other: ?Batch = if (rest.items.len > 0) makeBatch(cfg, file, prelude, states, rest.items, false) else null;
    // with a price for both models, split only when the estimate says it is cheaper
    if (whole.cost(states)) |one| if (cheap.cost(states)) |c| {
        const split = c + (if (other) |o| o.cost(states).? else 0);
        if (split >= one) {
            u.append(Batch, &out, whole);
            return out.items;
        }
    };
    u.append(Batch, &out, cheap);
    if (other) |o| u.append(Batch, &out, o);
    return out.items;
}

test "routing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    zig_version = "0.17.0"; // don't run `zig` from a test
    const parser = @import("parser.zig");
    const src = "easy {\n    | print hello\n}\nhard {\n    | draw a small ascii-art flower for each of the plants, side by side, in three colours\n}\nmixed {\n    | print hello\n    | loop for ever {\n        | wait\n    }\n}\n";
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    var cfg: Config = .{};
    const states = compileAll(cfg, file, null, &.{ "easy", "hard", "mixed" }, &.{});
    const refs = holeRefs(states, true);

    // `easy` is all simple holes: it goes to the small model, the rest to the main one
    const plan = planBatches(cfg, file, defaultPrelude(cfg), states, refs);
    try T.expectEqual(@as(usize, 2), plan.len);
    try T.expect(plan[0].simple and u.eql(plan[0].model, "claude-haiku-5-5"));
    try T.expectEqual(@as(usize, 1), plan[0].refs.len);
    try T.expectEqualStrings("easy", states[plan[0].refs[0].st].f.name);
    try T.expect(!plan[1].simple and u.eql(plan[1].model, cfg.model));
    try T.expect(std.mem.indexOf(u8, plan[0].user, "---- fn hard") == null);
    try T.expect(std.mem.indexOf(u8, plan[1].user, "---- fn easy") == null);
    // each call numbers its own holes from 1
    try T.expect(std.mem.indexOf(u8, plan[0].user, "FILL #1 ") != null);
    try T.expect(std.mem.indexOf(u8, plan[1].user, "FILL #1 ") != null);

    // off, or a "simple" model that costs more than the main one: one call
    cfg.simple = "off";
    try T.expectEqual(@as(usize, 1), planBatches(cfg, file, defaultPrelude(cfg), states, refs).len);
    cfg.simple = "claude-opus-5-5";
    try T.expectEqual(@as(usize, 1), planBatches(cfg, file, defaultPrelude(cfg), states, refs).len);
    // C libraries in play: nothing counts as simple
    cfg.simple = "claude-haiku-5-5";
    var deps = [_][]const u8{"glfw"};
    cfg.deps = &deps;
    try T.expectEqual(@as(usize, 1), planBatches(cfg, file, defaultPrelude(cfg), states, refs).len);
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
        if (std.mem.indexOf(u8, line, "error:") == null) continue;
        // build.zig is written by yumc too: the AI can't fix it
        if (u.startsWith(u.trim(line), "build.zig:")) {
            found = true;
            continue;
        }
        const at = std.mem.indexOf(u8, line, needle) orelse continue;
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

/// The errors of a failed build, without the build system's noise: each
/// `error:` and `note:` line with the source line and caret under it, and any
/// law report. Taken from the start, where the first (usually the real) error
/// is; a tail would cut exactly that one.
fn compactErrors(output: []const u8) []const u8 {
    const limit = 4000;
    var s: u.Str = .empty;
    const lines = u.splitLines(output);
    var i: usize = 0;
    var law = false;
    while (i < lines.len and s.items.len < limit) : (i += 1) {
        const line = lines[i];
        const t = u.trim(line);
        if (u.startsWith(t, "LAW FAILED") or u.startsWith(t, "LAW VACUOUS")) law = true;
        if (law) {
            if (t.len == 0 or std.mem.indexOf(u8, t, ": 0x") != null) {
                law = false;
            } else u.putf(&s, "{s}\n", .{t});
            continue;
        }
        if (std.mem.indexOf(u8, line, ": error:") == null and std.mem.indexOf(u8, line, ": note:") == null) continue;
        if (std.mem.indexOf(u8, line, "the following command") != null or std.mem.indexOf(u8, line, "the following build command") != null) continue;
        u.putf(&s, "{s}\n", .{u.trimRight(line)});
        // the source line and the caret under it
        var k: usize = 1;
        while (k <= 2 and i + k < lines.len) : (k += 1) {
            const next = lines[i + k];
            if (std.mem.indexOf(u8, next, ": error:") != null or std.mem.indexOf(u8, next, ": note:") != null) break;
            if (u.trim(next).len > 0) u.putf(&s, "{s}\n", .{emit.stripMark(u.trimRight(next))}); // (without the Yum line tag: it is no use to the AI)
        }
    }
    if (s.items.len > 0) return u.trimRight(s.items);
    // nothing recognised (a linker error, say): the start and the end
    if (output.len <= limit) return u.trimRight(output);
    return u.fmt("{s}\n...\n{s}", .{ output[0 .. limit * 3 / 4], output[output.len - limit / 4 ..] });
}

/// The functions a failed build points at: every `file:LINE` of the output
/// (errors and their notes) that lies in a function's section, and the
/// functions a law report names. Empty if nothing could be placed.
fn blamedFns(cfg: Config, text: []const u8, output: []const u8) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const begin = u.fmt("{s} yum:begin fn ", .{cfg.comment()});
    const end = u.fmt("{s} yum:end fn ", .{cfg.comment()});
    // line -> function
    const lines = u.splitLines(text);
    const owner = u.gpa.alloc(?[]const u8, lines.len) catch u.oom();
    var cur: ?[]const u8 = null;
    for (lines, 0..) |line, i| {
        if (u.startsWith(line, begin)) {
            var k: usize = begin.len;
            while (k < line.len and u.isIdentChar(line[k])) k += 1;
            cur = line[begin.len..k];
        }
        owner[i] = cur;
        if (u.startsWith(line, end)) cur = null;
    }
    const needle = u.fmt("{s}:", .{cfg.outFile()});
    var rest = output;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        rest = rest[at + needle.len ..];
        var k: usize = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        const n = std.fmt.parseInt(usize, rest[0..k], 10) catch continue;
        if (n == 0 or n > lines.len) continue;
        if (owner[n - 1]) |name| if (!contains(names.items, name)) u.append([]const u8, &names, name);
    }
    // "LAW FAILED  file:12  in fn NAME"
    rest = output;
    while (std.mem.indexOf(u8, rest, "  in fn ")) |at| {
        rest = rest[at + "  in fn ".len ..];
        var k: usize = 0;
        while (k < rest.len and u.isIdentChar(rest[k])) k += 1;
        if (k > 0 and !contains(names.items, rest[0..k])) u.append([]const u8, &names, rest[0..k]);
    }
    return names.items;
}

/// The holes a repair may replace: those of the functions the errors point
/// at. If the errors can't be placed, or those functions have no hole, all
/// of `refs`.
fn repairRefs(states: []const FnState, refs: []const HoleRef, blamed: []const []const u8) []const HoleRef {
    var out: std.ArrayList(HoleRef) = .empty;
    for (refs) |r| if (contains(blamed, states[r.st].f.name)) u.append(HoleRef, &out, r);
    return if (out.items.len > 0) out.items else refs;
}

/// The prompt of a repair round. It shows the errors, the sections of the
/// functions they point at, and the signatures of the rest: the whole file
/// would be paid for on every round and most of it can't be the cause.
fn repairHolesPrompt(cfg: Config, file: ast.File, text: []const u8, errors: []const u8, states: []const FnState, refs: []const HoleRef, prelude: []const u8) []const u8 {
    var shown: std.ArrayList([]const u8) = .empty;
    for (refs) |r| if (!contains(shown.items, states[r.st].f.name)) u.append([]const u8, &shown, states[r.st].f.name);
    for (blamedFns(cfg, text, errors)) |name| if (!contains(shown.items, name)) u.append([]const u8, &shown, name);

    var s: u.Str = .empty;
    u.putf(&s, "The program does not build or a law fails. Fix it by replacing holes.\n\nProblem:\n{s}\n\n", .{compactErrors(errors)});
    u.put(&s, "Holes you can replace (reply with `#N` sections; the others are kept). In the code each is\nmarked `// yum:hole L<line> text` ... `// yum:end hole`:\n");
    for (refs, 0..) |r, i| {
        const h = states[r.st].comp.?.holes[r.hole];
        u.putf(&s, "- #{d} fn {s}, L{d}, {s}: {s}\n", .{ i + 1, states[r.st].f.name, h.line, @tagName(h.kind), h.text });
    }
    for (states) |st| if (st.legacy != null and contains(shown.items, st.f.name)) {
        u.putf(&s, "- fn {s}: written whole earlier; you may send a whole `#fn {s}` section\n", .{ st.f.name, st.f.name });
    };
    u.put(&s, "You may also send `#helpers NAME` sections and a whole `#prelude`.\n");

    // the code: the sections in question, with the line numbers the errors use
    const secs = parseSections(text, cfg.comment()) catch Sections{};
    var code: u.Str = .empty;
    for (shown.items) |name| if (secs.get(name)) |sec| {
        for (u.splitLines(sec)) |l| u.putf(&code, "{s}\n", .{emit.stripMark(l)});
        u.put(&code, "\n");
    };
    if (!u.eql(u.trimRight(prelude), u.trimRight(defaultPrelude(cfg)))) u.putf(&s, "\nPrelude:\n{s}\n", .{prelude});
    const keep = typesInReach(file, code.items);
    const types = if (isC(cfg)) emit_c.typesBody(file, keep) else emit.typesBody(file, keep);
    if (u.trim(types).len > 0) u.putf(&s, "\nCompiled types, constants and globals in reach:\n{s}\n", .{u.trimRight(types)});
    var others: u.Str = .empty;
    for (file.fns) |f| if (!contains(shown.items, f.name) and !u.eql(f.name, "main")) u.putf(&others, "{s}\n", .{sigOf(cfg, file, f)});
    if (others.items.len > 0) u.putf(&s, "\nOther functions (not shown, fixed):\n{s}", .{others.items});
    u.putf(&s, "\nThe code the errors are in ({s}; line numbers of the errors:", .{cfg.outFile()});
    for (shown.items) |name| if (sectionStart(cfg, text, name)) |n| u.putf(&s, " fn {s} starts at line {d};", .{ name, n });
    u.putf(&s, "):\n\n{s}", .{code.items});
    return s.items;
}

/// The line of `text` where the section of function `name` begins.
fn sectionStart(cfg: Config, text: []const u8, name: []const u8) ?usize {
    const begin = u.fmt("{s} yum:begin fn {s}", .{ cfg.comment(), name });
    for (u.splitLines(text), 1..) |line, n| {
        if (u.startsWith(line, begin) and (line.len == begin.len or !u.isIdentChar(line[begin.len]))) return n;
    }
    return null;
}

// ---- repairs that cost nothing ----------------------------------------------------

/// `src` with the first line whose text is `want` changed by `op`, or null
/// if no line matches.
const LineOp = union(enum) { var_to_const, discard_after: []const u8, delete };

fn editLine(src: []const u8, want: []const u8, op: LineOp) ?[]const u8 {
    var out: u.Str = .empty;
    var done = false;
    for (u.splitLines(src), 0..) |line, i| {
        if (i > 0) u.put(&out, "\n");
        if (done or !u.eql(u.trim(line), want)) {
            u.put(&out, line);
            continue;
        }
        const indent = line[0 .. line.len - std.mem.trimStart(u8, line, " \t").len];
        switch (op) {
            .var_to_const => {
                const at = std.mem.indexOf(u8, line, "var ") orelse return null;
                u.putf(&out, "{s}const {s}", .{ line[0..at], line[at + 4 ..] });
            },
            .discard_after => |name| {
                // only after a whole statement: a declaration over several lines is left to the AI
                if (!u.endsWith(u.trimRight(line), ";")) return null;
                u.putf(&out, "{s}\n{s}_ = {s};", .{ line, indent, name });
            },
            .delete => {
                // drop the line break that was written before it
                if (i > 0) out.items.len -= 1;
            },
        }
        done = true;
    }
    return if (done) out.items else null;
}

/// C: a function or type from a standard header that isn't included. The
/// compiler names the header in a note (`include '<ctype.h>'`); it is added
/// to the prelude. Returns how many headers were added.
fn freeIncludes(text: []const u8, output: []const u8, prelude: *[]const u8) usize {
    var added: usize = 0;
    for (u.splitLines(output)) |line| {
        if (std.mem.indexOf(u8, line, "note:") == null or std.mem.indexOf(u8, line, "include") == null) continue;
        const lt = std.mem.indexOfScalar(u8, line, '<') orelse continue;
        const gt = std.mem.indexOfScalarPos(u8, line, lt, '>') orelse continue;
        const name = line[lt + 1 .. gt];
        if (name.len < 3 or !u.endsWith(name, ".h")) continue;
        var plain = true;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '/' and ch != '_') {
            plain = false;
        };
        if (!plain) continue;
        const inc = u.fmt("#include <{s}>", .{name});
        if (std.mem.indexOf(u8, text, inc) != null or std.mem.indexOf(u8, prelude.*, inc) != null) continue;
        // before the line that ends the prelude
        const body = u.trimRight(prelude.*);
        const cut = std.mem.lastIndexOfScalar(u8, body, '\n') orelse continue;
        prelude.* = u.fmt("{s}\n{s}{s}", .{ body[0..cut], inc, body[cut..] });
        added += 1;
    }
    return added;
}

/// Fix, without the AI, the Zig errors that have one mechanical fix: a `var`
/// that never changes becomes `const`, an unused local is discarded, a
/// pointless discard is removed. Only AI-written code (holes, helpers, the
/// prelude) is touched. Returns how many errors were fixed.
fn freeFixes(cfg: Config, text: []const u8, output: []const u8, states: []FnState, prelude: *[]const u8) usize {
    if (isC(cfg)) return freeIncludes(text, output, prelude);
    if (!u.eql(cfg.target, "zig")) return 0;
    const lines = u.splitLines(text);
    const needle = u.fmt("{s}:", .{cfg.outFile()});
    var fixed: usize = 0;
    for (u.splitLines(output)) |err_line| {
        const at = std.mem.indexOf(u8, err_line, needle) orelse continue;
        if (std.mem.indexOf(u8, err_line, ": error:") == null) continue;
        var rest = err_line[at + needle.len ..];
        var k: usize = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        const n = std.fmt.parseInt(usize, rest[0..k], 10) catch continue;
        if (k >= rest.len or n == 0 or n > lines.len) continue;
        rest = rest[k + 1 ..];
        k = 0;
        while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
        const col = std.fmt.parseInt(usize, rest[0..k], 10) catch continue;
        const src_line = lines[n - 1];
        const want = u.trim(src_line);
        var op: LineOp = undefined;
        if (std.mem.indexOf(u8, err_line, "is never mutated") != null) {
            op = .var_to_const;
        } else if (std.mem.indexOf(u8, err_line, "pointless discard") != null) {
            op = .delete;
        } else if (std.mem.indexOf(u8, err_line, "unused local constant") != null or std.mem.indexOf(u8, err_line, "unused local variable") != null) {
            // the column is at the name
            if (col == 0 or col > src_line.len) continue;
            var e = col - 1;
            while (e < src_line.len and u.isIdentChar(src_line[e])) e += 1;
            if (e == col - 1) continue;
            const name = src_line[col - 1 .. e];
            op = .{ .discard_after = if (std.mem.indexOf(u8, err_line, "variable") != null) u.fmt("&{s}", .{name}) else name };
        } else continue;

        var done = false;
        for (states) |*st| {
            if (done) break;
            if (st.comp) |*cmp| for (cmp.holes) |*h| {
                if (done) break;
                const code = h.code orelse continue;
                if (editLine(code, want, op)) |new| {
                    h.code = new;
                    done = true;
                }
            };
            if (!done) if (editLine(st.helpers, want, op)) |new| {
                st.helpers = new;
                done = true;
            };
        }
        if (!done) if (editLine(prelude.*, want, op)) |new| {
            prelude.* = new;
            done = true;
        };
        if (done) fixed += 1;
    }
    return fixed;
}

fn buildCompiled(cfg: Config, file: ast.File, opts: BuildOptions, prev: ?Sections, current: ?[]const u8, lock: ?lockfile.Lock, dirty: []const []const u8, filler: []const []const u8) !bool {
    const out_path = cfg.outFile();
    refill_all = opts.force;
    refill = opts.redo;
    always_build = opts.force;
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
    // prose yumc compiled itself (lower.zig): it never became a hole
    var lowered: usize = 0;
    for (states) |st| if (st.dirty) if (st.comp) |cmp| {
        lowered += cmp.lowered;
    };
    if (compiled_fns > 0) {
        u.print("{s} compiled {d} function(s) without the AI; {d} prose hole(s) reused, {d} for Claude\n", .{ u.cyan("yumc:"), compiled_fns, reused_holes, open });
        if (lowered > 0) u.print("{s} {d} prose line(s) were plain enough for yumc to compile itself: no AI, no cost\n", .{ u.cyan("yumc:"), lowered });
    } else if (open == 0) {
        u.print("{s} nothing changed since the last build; skipping the AI\n", .{u.cyan("yumc:")});
    }

    var regenerated: std.ArrayList([]const u8) = .empty;
    for (states) |st| if (st.dirty) u.append([]const u8, &regenerated, st.f.name);

    // holes the cheap model filled in this build: if the build fails, it gets one try at fixing them
    var cheap_refs: []const HoleRef = &.{};
    if (open > 0) {
        const plan = planBatches(cfg, file, prelude, states, holeRefs(states, true));
        // every hole goes to the cheap model anyway: it looks for contradictions while it fills them
        const fold = foldsContradictions(cfg, plan);
        if (plan.len > 1 or plan[0].simple) for (plan) |b| {
            u.print("{s} {d} {s} hole(s) go to {s}\n", .{ u.cyan("yumc:"), b.refs.len, if (b.simple) "simple" else "other", b.model });
        };
        if (opts.dry_run) {
            var total: usize = 0;
            for (plan, 0..) |b, i| {
                if (plan.len > 1) u.print("==== call {d} of {d}: {s}, effort {s}\n\n", .{ i + 1, plan.len, b.model, b.effort });
                u.print("{s}\n\n---\n\n{s}\n", .{ backend.withPreamble(withContradictions(b.system, fold)), b.user });
                total += (backend.withPreamble(withContradictions(b.system, fold)).len + b.user.len) / 4;
            }
            u.print("{s} would send ~{s} tokens; nothing was sent\n", .{ u.cyan("yumc:"), backend.kilo(total) });
            // what the plan is estimated to cost, next to one call to the main model
            var est: f64 = 0;
            var known = true;
            for (plan) |b| {
                if (b.cost(states)) |c| est += c else known = false;
            }
            if (known and (plan.len > 1 or plan[0].simple)) {
                const one = makeBatch(cfg, file, prelude, states, holeRefs(states, true), false).cost(states);
                if (one) |o| u.print("{s} estimated cost ${d:.5}, against ${d:.5} for one call to {s}\n", .{ u.cyan("yumc:"), est, o, cfg.model });
            }
            return true;
        }
        var with_holes: std.ArrayList([]const u8) = .empty;
        for (states) |st| if (st.comp) |cmp| for (cmp.holes) |h| {
            if (h.code == null) {
                u.append([]const u8, &with_holes, st.f.name);
                break;
            }
        };
        if (!fold and !contradictionCheck(cfg, file, filler, with_holes.items)) {
            report();
            return false;
        }
        for (plan) |b| {
            // a later call sees the prelude an earlier one may have changed
            const batch = if (b.simple or plan.len == 1) b else makeBatch(cfg, file, prelude, states, b.refs, false);
            const answer = try backend.generate(cfg, .{ .model = batch.model, .effort = batch.effort, .system = withContradictions(batch.system, fold), .user = batch.user, .label = u.fmt("filling {d} {s}prose hole(s)", .{ batch.refs.len, if (batch.simple) "simple " else "" }) });
            if (fold and !foldedContradictions(cfg, file, answer)) {
                report();
                return false;
            }
            _ = applyAnswer(cfg, answer, states, &prelude, batch.refs);
            if (batch.simple) cheap_refs = batch.refs;
        }
    } else if (opts.dry_run) {
        u.print("{s} no AI call needed\n", .{u.cyan("yumc:")});
        return true;
    }

    // build, check laws, repair
    var attempt: u32 = 0;
    var text: []const u8 = "";
    var free_rounds: u32 = 0;
    var repaired_from: ?[]const u8 = null;
    while (true) {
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
        // Nothing here was written by the AI, or the C headers don't translate: a repair
        // round could change nothing, so none is paid for.
        var ai_wrote = holeRefs(states, false).len > 0 or !u.eql(u.trimRight(prelude), u.trimRight(defaultPrelude(cfg)));
        for (states) |st| {
            if (st.legacy != null or u.trim(st.helpers).len > 0) ai_wrote = true;
        }
        const c_headers_fail = std.mem.indexOf(u8, problem.?, "translate-c") != null and std.mem.indexOf(u8, problem.?, u.fmt("{s}:", .{cfg.outFile()})) == null;
        if (!ai_wrote or c_headers_fail) {
            if (current) |c| try u.writeFile(out_path, c);
            if (text.len > 0) try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), text);
            if (c_headers_fail) {
                u.print("{s} the C headers in .yumconfig (`c_headers`, `deps`) don't compile on their own: check `c_include` and `c_defines`, or that each header includes what it needs. No AI repair was attempted.\n", .{u.red("error:")});
            } else if (lawReport(problem.?) != null) {
                u.print("{s} a law does not hold, and the program has no prose: the code or the law is wrong. No AI repair was attempted.\n", .{u.red("error:")});
            } else {
                u.print("{s} the build failed and the program has no prose, so there is nothing the AI could fix and no repair was attempted.\n" ++
                    "       If the error is in {s}, this is a yumc bug; the file is in .yum/failed.{s}\n", .{ u.red("error:"), cfg.outFile(), cfg.ext() });
            }
            report();
            return false;
        }
        // errors with one mechanical fix are fixed here, for free
        if (free_rounds < 4 and text.len > 0) {
            const n = freeFixes(cfg, text, problem.?, states, &prelude);
            if (n > 0) {
                free_rounds += 1;
                u.print("{s} fixed {d} error(s) without the AI ({s})\n", .{ u.cyan("yumc:"), n, if (isC(cfg)) "a standard header that was not included" else "`var` that never changes, unused local, pointless discard" });
                continue;
            }
        }
        // the same file again after a paid repair: another round would only repeat it
        if (repaired_from) |before| if (u.eql(before, text)) {
            try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), text);
            if (current) |c| try u.writeFile(out_path, c);
            u.print("{s} the repair gave the same code again, so no further round was paid for; {s} was left as it was (attempt in .yum/failed.{s})\n", .{ u.red("error:"), out_path, cfg.ext() });
            report();
            return false;
        };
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
        // The cheap model fixes its own holes first: that try costs a fraction of a round
        // on the main model and doesn't count as one. If it isn't enough, the main model
        // may replace any hole.
        const cheap = cheap_refs.len > 0;
        // only the holes of the functions the errors point at may be replaced
        const all = repairRefs(states, if (cheap) cheap_refs else holeRefs(states, false), blamedFns(cfg, text, problem.?));
        cheap_refs = &.{};
        const fix = repairHolesPrompt(cfg, file, text, problem.?, states, all, prelude);
        const answer = try backend.generate(cfg, .{
            .model = if (cheap) cfg.simple else cfg.model,
            .effort = if (cheap) "medium" else cfg.effort,
            .system = holesSystemPrompt(cfg, Needs.of(states, all, fix)),
            .user = fix,
            .label = if (cheap) u.fmt("repairing the simple holes with {s}", .{cfg.simple}) else u.fmt("repair round {d} of {d}", .{ attempt + 1, cfg.max_repairs }),
        });
        // an answer that changes nothing would fail the same way: don't pay for it again
        if (applyAnswer(cfg, answer, states, &prelude, all) == 0) {
            try u.writeFile(u.fmt(".yum/failed.{s}", .{cfg.ext()}), text);
            if (current) |c| try u.writeFile(out_path, c);
            u.print("{s} the repair changed nothing, so no further round was paid for; {s} was left as it was (attempt in .yum/failed.{s})\n", .{ u.red("error:"), out_path, cfg.ext() });
            report();
            return false;
        }
        repaired_from = text;
        if (!cheap) attempt += 1;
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

/// `// yum:end prelude`, `// yum:end fn NAME`, `// yum:end laws|types|builtins`, but
/// not the markers inside a section (`yum:end hole`, `yum:end helpers`, ...).
fn isSectionEnd(t: []const u8, end: []const u8) bool {
    if (!u.startsWith(t, end)) return false;
    const rest = u.trim(t[end.len..]);
    if (rest.len == 0) return true;
    for ([_][]const u8{ "prelude", "fn", "laws", "types", "builtins", "exports" }) |w| if (u.startsWithWord(rest, w)) return true;
    return false;
}

test "prompt: blocks without a hole are left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const text =
        \\pub fn f() void {
        \\    while (a) {
        \\        one();
        \\        two();
        \\        three();
        \\    }
        \\    if (b) {
        \\        one();
        \\        // FILL #1 (stmt, L3): say hi
        \\        three();
        \\    } else {
        \\        short();
        \\    }
        \\}
        \\
    ;
    const want =
        \\pub fn f() void {
        \\    while (a) {
        \\        …
        \\    }
        \\    if (b) {
        \\        one();
        \\        // FILL #1 (stmt, L3): say hi
        \\        three();
        \\    } else {
        \\        short();
        \\    }
        \\}
        \\
    ;
    try T.expectEqualStrings(want, pruneBlocks(text));
    try T.expect(callsName("    _ = grow(2, 3);", "grow"));
    try T.expect(!callsName("    _ = regrow(2, 3);", "grow"));
    try T.expect(!callsName("    // grow(2, 3)", "grow"));
    try T.expect(!callsName("    const grow = 3;", "grow"));
}

/// A path of `.yumconfig` as build.zig wants it: relative to the project, or
/// marked as a path of the machine when it is a whole one.
fn lazyPath(path: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(path)) return u.fmt(".{{ .cwd_relative = \"{s}\" }}", .{path});
    return u.fmt("b.path(\"{s}\")", .{path});
}
