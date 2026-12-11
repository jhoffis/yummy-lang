//! `yumc fix`: the AI fixes the crashes kept in `.yumc-errors/` (SPEC.md 10.3).
//!
//! A crash report is written by `yumc run` (zig target) or by the program
//! itself (c target, `yum_report` in its runtime). `yumc fix` reads them all,
//! makes one crash of the reports that are the same, and sends the AI only
//! the functions they point at: their Yum source and the code yumc generated.
//!
//! The fix goes mainly into the generated code, into the code of a `|` hole,
//! which the AI wrote and which survives every build (a hole is matched by its
//! prose). Next to it a `§` hint goes into the Yum source, so that the hole
//! still takes care of it when it is ever written again. Code yumc compiled
//! from plain Yum is rewritten on every build: a bug there is fixed in the Yum
//! source of the function. Then the program is built as usual.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const emit = @import("emit.zig");
const gen = @import("gen.zig");
const crash = @import("crash.zig");
const Config = @import("config.zig").Config;

pub const dir = crash.errors_dir;

pub const Frame = struct {
    /// The Yum file and its line; "" and 0 when the place is not known.
    path: []const u8 = "",
    line: u32 = 0,
    /// The function, when the report names it (zig target).
    name: []const u8 = "",
};

pub const Report = struct {
    /// The file the report is kept in.
    file: []const u8,
    target: []const u8 = "",
    program: []const u8 = "",
    /// Hash of the generated code the program was built from (zig target).
    gen: []const u8 = "",
    message: []const u8 = "",
    frames: []const Frame = &.{},
};

/// The reports in one file (a file of the c target may hold several).
pub fn parse(file: []const u8, text: []const u8) []Report {
    var out: std.ArrayList(Report) = .empty;
    var cur: ?Report = null;
    var frames: std.ArrayList(Frame) = .empty;
    var in_trace = false;
    for (u.splitLines(text)) |line| {
        if (u.eql(line, "yumc crash report")) {
            if (cur) |*c| finish(&out, c, &frames);
            cur = .{ .file = file };
            in_trace = false;
            continue;
        }
        const c = if (cur) |*x| x else continue;
        if (in_trace) {
            if (u.startsWith(line, "  ")) continue;
            in_trace = false;
        }
        if (u.eql(line, "trace:")) {
            in_trace = true;
        } else if (u.eql(line, "end")) {
            finish(&out, c, &frames);
            cur = null;
        } else if (field(line, "target")) |v| {
            c.target = v;
        } else if (field(line, "program")) |v| {
            c.program = v;
        } else if (field(line, "gen")) |v| {
            c.gen = v;
        } else if (field(line, "message")) |v| {
            c.message = v;
        } else if (field(line, "at")) |v| {
            u.append(Frame, &frames, parseFrame(v));
        }
    }
    if (cur) |*c| finish(&out, c, &frames);
    return out.items;
}

fn finish(out: *std.ArrayList(Report), r: *Report, frames: *std.ArrayList(Frame)) void {
    // the c target puts the place into the message: `game.yum line 2: ...`
    if (frames.items.len == 0) if (placeInMessage(r.message)) |f| u.append(Frame, frames, f);
    r.frames = frames.toOwnedSlice(u.gpa) catch u.oom();
    if (r.message.len > 0 or r.frames.len > 0) u.append(Report, out, r.*);
}

fn field(line: []const u8, name: []const u8) ?[]const u8 {
    if (line.len <= name.len + 1 or !u.startsWith(line, name) or line[name.len] != ':') return null;
    return u.trim(line[name.len + 1 ..]);
}

/// `src/game.yum:12 pick`, or `? helper` for code yumc wrote itself.
fn parseFrame(v: []const u8) Frame {
    const sp = std.mem.indexOfScalar(u8, v, ' ');
    const place = if (sp) |k| v[0..k] else v;
    const name = if (sp) |k| u.trim(v[k + 1 ..]) else "";
    const colon = std.mem.lastIndexOfScalar(u8, place, ':') orelse return .{ .name = name };
    const n = std.fmt.parseInt(u32, place[colon + 1 ..], 10) catch return .{ .name = name };
    return .{ .path = place[0..colon], .line = n, .name = name };
}

fn placeInMessage(msg: []const u8) ?Frame {
    const at = std.mem.indexOf(u8, msg, " line ") orelse return null;
    const rest = msg[at + " line ".len ..];
    var k: usize = 0;
    while (k < rest.len and std.ascii.isDigit(rest[k])) k += 1;
    if (k == 0 or k >= rest.len or rest[k] != ':') return null;
    return .{ .path = msg[0..at], .line = std.fmt.parseInt(u32, rest[0..k], 10) catch return null };
}

/// Every report in `sub` (`dir` itself when ""), oldest first.
pub fn loadAll(sub: []const u8) []Report {
    const path = if (sub.len == 0) dir else u.fmt("{s}/{s}", .{ dir, sub });
    var names: std.ArrayList([]const u8) = .empty;
    const d = std.Io.Dir.cwd().openDir(u.io, path, .{ .iterate = true }) catch return &.{};
    defer d.close(u.io);
    var it = d.iterate();
    while (it.next(u.io) catch null) |e| {
        if (e.kind == .file and u.endsWith(e.name, ".txt")) u.append([]const u8, &names, u.fmt("{s}/{s}", .{ path, e.name }));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var out: std.ArrayList(Report) = .empty;
    for (names.items) |n| {
        const text = u.readFileOrNull(n) orelse continue;
        for (parse(n, text)) |r| u.append(Report, &out, r);
    }
    return out.items;
}

// ---- crashes: the reports that are the same ---------------------------------------

pub const Crash = struct {
    reports: std.ArrayList(Report) = .empty,
    key: []const u8,
    /// The functions the AI gets, the one that stopped first.
    fns: std.ArrayList(*const ast.Fn) = .empty,
    /// Yum line (in the numbering of the generated code) of each frame found.
    lines: std.ArrayList(u32) = .empty,
    /// A fix for the same crash was tried before (it is in `fixed/`).
    again: bool = false,
    /// The program was built again since (zig target): the crash may be gone.
    stale: bool = false,

    pub fn first(c: Crash) Report {
        return c.reports.items[0];
    }
};

/// Digits don't count: `index 7, len 3` and `index 9, len 4` are the same crash.
fn key(r: Report) []const u8 {
    var s: u.Str = .empty;
    for (r.message) |ch| s.append(u.gpa, if (std.ascii.isDigit(ch)) '#' else ch) catch u.oom();
    if (r.frames.len > 0) u.putf(&s, " @ {s}:{d}", .{ std.fs.path.basename(r.frames[0].path), r.frames[0].line });
    return s.items;
}

pub fn group(file: ast.File, reports: []const Report, current_gen: ?[]const u8) []Crash {
    var out: std.ArrayList(Crash) = .empty;
    const done = loadAll("fixed");
    for (reports) |r| {
        const k = key(r);
        const c = for (out.items) |*c| {
            if (u.eql(c.key, k)) break c;
        } else blk: {
            u.append(Crash, &out, .{ .key = k });
            break :blk &out.items[out.items.len - 1];
        };
        u.append(Report, &c.reports, r);
    }
    for (out.items) |*c| {
        for (done) |d| if (u.eql(key(d), c.key)) {
            c.again = true;
        };
        // the newest report says best what the program is like now
        const newest = c.reports.items[c.reports.items.len - 1];
        if (newest.gen.len > 0) if (current_gen) |g| {
            c.stale = !u.eql(newest.gen, u.hash(g));
        };
        for (newest.frames) |fr| {
            const f = locate(file, fr) orelse continue;
            u.append(u32, &c.lines, globalLine(fr) orelse f.line);
            var seen = false;
            for (c.fns.items) |x| seen = seen or x == f;
            // the function that stopped and the one that called it: the cause is often there
            if (!seen and c.fns.items.len < 2) u.append(*const ast.Fn, &c.fns, f);
        }
    }
    return out.items;
}

/// The line of a frame in the numbering of the whole program (ast.sources).
fn globalLine(fr: Frame) ?u32 {
    if (fr.line == 0) return null;
    for (ast.sources) |s| if (u.eql(s.path, fr.path)) return if (fr.line <= s.count) s.base + fr.line else null;
    for (ast.sources) |s| if (u.eql(std.fs.path.basename(s.path), std.fs.path.basename(fr.path))) return if (fr.line <= s.count) s.base + fr.line else null;
    return null;
}

fn locate(file: ast.File, fr: Frame) ?*const ast.Fn {
    if (globalLine(fr)) |g| for (file.fns) |*f| {
        if (!f.is_extern and g >= f.line and g <= f.end_line) return f;
    };
    // the source moved since the crash: the function by its name
    if (fr.name.len > 0) for (file.fns) |*f| {
        if (!f.is_extern and u.eql(f.name, fr.name)) return f;
    };
    return null;
}

// ---- the prompt -------------------------------------------------------------------------

fn lang(cfg: Config) []const u8 {
    return if (u.eql(cfg.target, "c")) "C" else "Zig";
}

pub fn systemPrompt(cfg: Config) []const u8 {
    return u.fmt(
        \\You fix crashes in programs written in Yum, a language that yumc compiles to {s}.
        \\
        \\For each crash you get what stopped the program and where, and for each function involved its
        \\Yum source (every line starts with its number, `L12:`) and the {s} yumc generated for it.
        \\In the generated code, what lies between `// yum:hole L<n> <prose>` and its `// yum:end hole`
        \\was written by an AI for the `|` prose line L<n>; it is kept from build to build. Everything
        \\else yumc compiled from the Yum code and writes again on every build, so a change there is lost.
        \\
        \\Fix the cause of each crash, not only the place where it shows, with the smallest change that does
        \\it. Do not change what the program does otherwise. Where the fix goes, best first:
        \\1. The code of a hole (`hole`), with a `hint` for it.
        \\2. The Yum source of the function (`yum`), when the bug is in code yumc compiled from Yum. Keep
        \\   its `|` lines as they are unless one of them is the bug.
        \\3. One Yum line of another function (`line`), such as a call under "Called from".
        \\
        \\Answer with blocks like these and nothing else:
        \\
        \\=== hole L<n>
        \\<the whole new code of that hole in {s}, without its marker lines; where the hole has a
        \\`// yum:children` line, keep that one line (yumc puts the code inside it back)>
        \\=== hint L<n>
        \\<one short line for the Yum source: what the code for that prose line must take care of>
        \\=== helpers <function>
        \\<the whole new code between `// yum:helpers` and `// yum:end helpers` of that function>
        \\=== yum <function>
        \\<the whole function in Yum, fixed, without the `L12:` numbers>
        \\=== line L<n>
        \\<what Yum line L<n> becomes, without its number>
        \\=== skip <crash number>
        \\<why the code can't prevent it, in one line (for example: the input file is not there)>
        \\
        \\Give one `hint` for every hole you change. No Markdown fences, no explanations.
    , .{ lang(cfg), lang(cfg), lang(cfg) });
}

pub fn userPrompt(cfg: Config, file: ast.File, crashes: []const Crash, sections: ?gen.Sections) []const u8 {
    var s: u.Str = .empty;
    var fns: std.ArrayList(*const ast.Fn) = .empty;
    for (crashes, 1..) |c, i| {
        const r = c.first();
        u.putf(&s, "Crash {d}", .{i});
        if (c.reports.items.len > 1) u.putf(&s, " (happened {d} times)", .{c.reports.items.len});
        u.putf(&s, ": {s}\n", .{if (r.message.len > 0) r.message else "(no message)"});
        const newest = c.reports.items[c.reports.items.len - 1];
        for (newest.frames, 0..) |fr, k| {
            if (k < c.lines.items.len) {
                u.putf(&s, "  at L{d}", .{c.lines.items[k]});
                if (fr.name.len > 0) u.putf(&s, " in fn {s}", .{fr.name});
                u.put(&s, "\n");
            } else if (fr.name.len > 0) u.putf(&s, "  in {s} (code yumc wrote itself)\n", .{fr.name});
        }
        if (c.again) u.put(&s, "  A fix for this crash was tried before and it came back: that fix did not work.\n");
        if (c.stale) u.put(&s, "  The program was built again since this crash: if the code below already prevents it, skip it.\n");
        for (c.fns.items) |f| {
            var seen = false;
            for (fns.items) |x| seen = seen or x == f;
            if (!seen) u.append(*const ast.Fn, &fns, f);
        }
    }
    for (fns.items) |f| {
        const src = ast.sourceOf(f.line);
        u.putf(&s, "\nfn {s}, Yum ({s}):\n", .{ f.name, if (src) |x| x.path else "?" });
        const lines = sourceLines(f.line) orelse &.{};
        const base = if (src) |x| x.base else 0;
        var n = f.line;
        while (n <= f.end_line) : (n += 1) {
            const idx = n - base - 1;
            if (idx < lines.len) u.putf(&s, "L{d}: {s}\n", .{ n, lines[idx] });
        }
        if (sections) |secs| if (secs.get(f.name)) |sec| {
            u.putf(&s, "\nfn {s}, generated {s}:\n", .{ f.name, lang(cfg) });
            for (u.splitLines(sec)) |l| u.putf(&s, "{s}\n", .{emit.stripMark(l)});
        };
        // where it is called from, a line each: the cause may be an argument
        var calls: usize = 0;
        for (file.fns) |*g| {
            if (g.is_extern or calls >= 6) continue;
            var shown = false;
            for (fns.items) |x| shown = shown or x == g;
            if (shown) continue;
            const glines = sourceLines(g.line) orelse continue;
            const gbase = if (ast.sourceOf(g.line)) |x| x.base else 0;
            var k = g.line;
            while (k <= g.end_line and calls < 6) : (k += 1) {
                const idx = k - gbase - 1;
                if (idx >= glines.len or !callsFn(glines[idx], f.name)) continue;
                if (calls == 0) u.putf(&s, "\nCalled from:\n", .{});
                u.putf(&s, "L{d} (fn {s}): {s}\n", .{ k, g.name, u.trim(glines[idx]) });
                calls += 1;
            }
        }
    }
    return s.items;
}

/// Does this line call `name(`? (Not `other_name(`, not in a `//` comment.)
fn callsFn(line: []const u8, name: []const u8) bool {
    const code = if (std.mem.indexOf(u8, line, "//")) |c| line[0..c] else line;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, code, from, name)) |at| {
        from = at + 1;
        const end = at + name.len;
        if (at > 0 and (u.isIdentChar(code[at - 1]) or code[at - 1] == '.')) continue;
        if (end < code.len and code[end] == '(') return true;
    }
    return false;
}

/// The lines of the source file that holds Yum line `line`.
fn sourceLines(line: u32) ?[]const []const u8 {
    const src = ast.sourceOf(line) orelse return null;
    const text = u.readFileOrNull(src.path) orelse return null;
    return u.splitLines(text);
}

// ---- the answer -------------------------------------------------------------------------

pub const Block = struct { kind: []const u8, arg: []const u8, body: []const u8 };

pub fn parseAnswer(answer: []const u8) []Block {
    var out: std.ArrayList(Block) = .empty;
    var cur: ?Block = null;
    var body: u.Str = .empty;
    for (u.splitLines(answer)) |line| {
        if (u.startsWith(line, "=== ")) {
            if (cur) |*c| {
                c.body = trimBlank(body.items);
                u.append(Block, &out, c.*);
            }
            const rest = u.trim(line[4..]);
            const sp = std.mem.indexOfScalar(u8, rest, ' ');
            cur = .{ .kind = if (sp) |k| rest[0..k] else rest, .arg = if (sp) |k| u.trim(rest[k + 1 ..]) else "", .body = "" };
            body = .empty;
            continue;
        }
        if (cur == null) continue;
        if (u.startsWith(u.trim(line), "```")) continue; // a fence after all
        u.putf(&body, "{s}\n", .{line});
    }
    if (cur) |*c| {
        c.body = trimBlank(body.items);
        u.append(Block, &out, c.*);
    }
    return out.items;
}

/// Without the empty lines at both ends (indentation is kept).
fn trimBlank(s: []const u8) []const u8 {
    var lines = u.splitLines(s);
    while (lines.len > 0 and u.trim(lines[0]).len == 0) lines = lines[1..];
    while (lines.len > 0 and u.trim(lines[lines.len - 1]).len == 0) lines = lines[0 .. lines.len - 1];
    return std.mem.join(u.gpa, "\n", lines) catch u.oom();
}

fn lineArg(arg: []const u8) ?u32 {
    const t = if (u.startsWith(arg, "L")) arg[1..] else arg;
    return std.fmt.parseInt(u32, u.trim(t), 10) catch null;
}

fn indentOf(line: []const u8) []const u8 {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return line[0..n];
}

/// `code` with its common indentation taken away, then `pad` in front of every line.
fn reindent(code: []const u8, pad: []const u8) []const []const u8 {
    const lines = u.splitLines(code);
    var min: usize = std.math.maxInt(usize);
    for (lines) |l| if (u.trim(l).len > 0) {
        min = @min(min, indentOf(l).len);
    };
    if (min == std.math.maxInt(usize)) min = 0;
    var out: std.ArrayList([]const u8) = .empty;
    for (lines) |l| u.append([]const u8, &out, if (u.trim(l).len == 0) "" else u.fmt("{s}{s}", .{ pad, u.trimRight(l[min..]) }));
    return out.items;
}

/// `text` with the code of the hole at Yum line `line` replaced by `code`. A
/// `// yum:children` line in `code` gets the hole's children back as they were.
pub fn replaceHole(text: []const u8, line: u32, code: []const u8) error{ NoHole, NoEnd, ChildrenLost }![]const u8 {
    const lines = u.splitLines(text);
    const marker = u.fmt("// yum:hole L{d} ", .{line});
    const s = for (lines, 0..) |l, i| {
        if (u.startsWith(u.trim(l), marker)) break i;
    } else return error.NoHole;
    var depth: usize = 0;
    var children: ?[2]usize = null;
    var i = s + 1;
    const e = while (i < lines.len) : (i += 1) {
        const t = u.trim(lines[i]);
        if (u.eql(t, "// yum:children")) {
            if (depth == 0) children = .{ i, i };
            depth += 1;
        } else if (u.eql(t, "// yum:end children")) {
            if (depth > 0) depth -= 1;
            if (depth == 0) if (children) |*c| {
                c[1] = i;
            };
        } else if (depth == 0 and u.eql(t, "// yum:end hole")) break i;
    } else return error.NoEnd;
    var out: std.ArrayList([]const u8) = .empty;
    for (lines[0 .. s + 1]) |l| u.append([]const u8, &out, l);
    var kept = false;
    for (reindent(code, indentOf(lines[s]))) |l| {
        if (u.eql(u.trim(l), "// yum:children")) {
            const c = children orelse continue;
            if (kept) continue;
            kept = true;
            for (lines[c[0] .. c[1] + 1]) |x| u.append([]const u8, &out, x);
            continue;
        }
        u.append([]const u8, &out, l);
    }
    if (children != null and !kept) return error.ChildrenLost;
    for (lines[e..]) |l| u.append([]const u8, &out, l);
    return std.mem.join(u.gpa, "\n", out.items) catch u.oom();
}

/// `text` with the helpers of function `name` replaced by `code`.
fn replaceHelpers(cfg: Config, text: []const u8, name: []const u8, code: []const u8) ?[]const u8 {
    const secs = gen.parseSections(text, cfg.comment()) catch return null;
    const sec = secs.get(name) orelse return null;
    if (!emit.isCompiled(sec)) return null;
    const at = std.mem.indexOf(u8, text, sec) orelse return null;
    var new: u.Str = .empty;
    const body = std.mem.join(u.gpa, "\n", reindent(code, "")) catch u.oom();
    if (std.mem.indexOf(u8, sec, "// yum:helpers\n")) |b| {
        const e = std.mem.indexOf(u8, sec, "// yum:end helpers") orelse return null;
        u.putf(&new, "{s}// yum:helpers\n{s}\n{s}", .{ sec[0..b], body, sec[e..] });
    } else {
        const mark = u.fmt("{s} yum:compiled\n", .{cfg.comment()});
        const m = std.mem.indexOf(u8, sec, mark) orelse return null;
        u.putf(&new, "{s}// yum:helpers\n{s}\n// yum:end helpers\n{s}", .{ sec[0 .. m + mark.len], body, sec[m + mark.len ..] });
    }
    return u.fmt("{s}{s}{s}", .{ text[0..at], new.items, text[at + sec.len ..] });
}

// ---- applying it ------------------------------------------------------------------------

pub const Result = struct {
    /// Every file changed, with what it held before (to undo the fix).
    paths: std.ArrayList([]const u8) = .empty,
    before: std.ArrayList([]const u8) = .empty,
    holes: usize = 0,
    hints: usize = 0,
    helpers: usize = 0,
    yums: usize = 0,
    /// Functions changed: built again without asking anyone whether they changed.
    fns: std.ArrayList([]const u8) = .empty,
    /// The crashes the AI says can't be fixed in the code, by number (1-based), with why.
    skipped: std.ArrayList(Skip) = .empty,

    pub fn changed(r: Result) usize {
        return r.holes + r.hints + r.helpers + r.yums;
    }

    fn keep(r: *Result, path: []const u8, text: []const u8) void {
        for (r.paths.items) |p| if (u.eql(p, path)) return;
        u.append([]const u8, &r.paths, path);
        u.append([]const u8, &r.before, text);
    }

    fn touched(r: *Result, name: []const u8) void {
        if (!gen.contains(r.fns.items, name)) u.append([]const u8, &r.fns, name);
    }

    pub fn undo(r: Result) void {
        for (r.paths.items, r.before.items) |p, t| u.writeFile(p, t) catch {};
    }
};

pub const Skip = struct { n: usize, why: []const u8 };
const PathEdit = struct { path: []const u8, e: YumEdit };

const YumEdit = struct {
    /// Lines `from` up to `to` of the file (0-based, `to` not included) become `lines`.
    from: usize,
    to: usize,
    lines: []const []const u8,
};

fn fnAt(file: ast.File, line: u32) ?*const ast.Fn {
    for (file.fns) |*f| if (!f.is_extern and line >= f.line and line <= f.end_line) return f;
    return null;
}

pub fn apply(cfg: Config, file: ast.File, blocks: []const Block) Result {
    var r: Result = .{};
    const out_path = cfg.outFile();
    const gen_before = u.readFileOrNull(out_path) orelse "";
    var text: []const u8 = gen_before;
    // the functions written again whole: their hints are part of that already
    var whole: std.ArrayList(*const ast.Fn) = .empty;
    for (blocks) |b| if (u.eql(b.kind, "yum")) if (file.findFn(b.arg)) |f| u.append(*const ast.Fn, &whole, f);

    var edits: std.ArrayList(PathEdit) = .empty;
    for (blocks) |b| {
        if (u.eql(b.kind, "hole")) {
            const n = lineArg(b.arg) orelse continue;
            if (replaceHole(text, n, b.body)) |t| {
                text = t;
                r.holes += 1;
                if (fnAt(file, n)) |f| r.touched(f.name);
            } else |e| u.print("{s} the fix for the hole at L{d} was left out: {s}\n", .{ u.yellow("warning:"), n, switch (e) {
                error.NoHole => "there is no such hole",
                error.NoEnd => "the hole has no end marker",
                error.ChildrenLost => "it lost the `// yum:children` line",
            } });
        } else if (u.eql(b.kind, "helpers")) {
            if (replaceHelpers(cfg, text, b.arg, b.body)) |t| {
                text = t;
                r.helpers += 1;
                r.touched(b.arg);
            } else u.print("{s} the helpers of fn {s} were left out: no compiled section for it\n", .{ u.yellow("warning:"), b.arg });
        } else if (u.eql(b.kind, "hint")) {
            const n = lineArg(b.arg) orelse continue;
            const f = fnAt(file, n) orelse continue;
            var in_whole = false;
            for (whole.items) |x| in_whole = in_whole or x == f;
            if (in_whole) continue;
            const src = ast.sourceOf(n) orelse continue;
            const lines = sourceLines(n) orelse continue;
            const idx = n - src.base - 1;
            if (idx >= lines.len) continue;
            var hint = u.trim(b.body);
            if (std.mem.indexOfScalar(u8, hint, '\n')) |k| hint = u.trim(hint[0..k]);
            if (u.startsWith(hint, "§")) hint = u.trim(hint["§".len..]);
            if (hint.len == 0) continue;
            const new = u.fmt("{s}§ {s}", .{ indentOf(lines[idx]), hint });
            if (idx > 0 and u.eql(u.trim(lines[idx - 1]), u.trim(new))) continue; // there already
            u.append(PathEdit, &edits, .{ .path = src.path, .e = .{ .from = idx, .to = idx, .lines = u.gpa.dupe([]const u8, &.{new}) catch u.oom() } });
            r.hints += 1;
            r.touched(f.name);
        } else if (u.eql(b.kind, "yum")) {
            const f = file.findFn(b.arg) orelse {
                u.print("{s} the AI rewrote fn {s}, which isn't there; left out\n", .{ u.yellow("warning:"), b.arg });
                continue;
            };
            const src = ast.sourceOf(f.line) orelse continue;
            const lines = sourceLines(f.line) orelse continue;
            const from = f.line - src.base - 1;
            const to = @min(f.end_line - src.base, lines.len);
            const new = reindent(b.body, indentOf(lines[from]));
            if (new.len == to - from) {
                var same = true;
                for (new, lines[from..to]) |a, c| same = same and u.eql(a, u.trimRight(c));
                if (same) continue;
            }
            u.append(PathEdit, &edits, .{ .path = src.path, .e = .{ .from = from, .to = to, .lines = new } });
            r.yums += 1;
            r.touched(f.name);
        } else if (u.eql(b.kind, "line")) {
            const n = lineArg(b.arg) orelse continue;
            const f = fnAt(file, n) orelse continue;
            var in_whole = false;
            for (whole.items) |x| in_whole = in_whole or x == f;
            if (in_whole or b.body.len == 0) continue;
            const src = ast.sourceOf(n) orelse continue;
            const lines = sourceLines(n) orelse continue;
            const idx = n - src.base - 1;
            if (idx >= lines.len) continue;
            const new = reindent(b.body, indentOf(lines[idx]));
            if (new.len == 1 and u.eql(new[0], u.trimRight(lines[idx]))) continue;
            u.append(PathEdit, &edits, .{ .path = src.path, .e = .{ .from = idx, .to = idx + 1, .lines = new } });
            r.yums += 1;
            r.touched(f.name);
        } else if (u.eql(b.kind, "skip")) {
            const n = std.fmt.parseInt(usize, u.trim(b.arg), 10) catch continue;
            u.append(Skip, &r.skipped, .{ .n = n, .why = u.trim(b.body) });
        }
    }

    if (!u.eql(text, gen_before)) {
        r.keep(out_path, gen_before);
        u.writeFile(out_path, text) catch {};
    }
    // each file from its end up, so that the line numbers of the edits above stay right
    for (ast.sources) |s| {
        var mine: std.ArrayList(YumEdit) = .empty;
        for (edits.items) |e| if (u.eql(e.path, s.path)) u.append(YumEdit, &mine, e.e);
        if (mine.items.len == 0) continue;
        std.mem.sort(YumEdit, mine.items, {}, struct {
            fn more(_: void, a: YumEdit, b: YumEdit) bool {
                return a.from > b.from;
            }
        }.more);
        const before = u.readFileOrNull(s.path) orelse continue;
        var lines: std.ArrayList([]const u8) = .empty;
        for (u.splitLines(before)) |l| u.append([]const u8, &lines, l);
        var last: usize = std.math.maxInt(usize);
        for (mine.items) |e| {
            if (e.to > last) continue; // overlaps an edit below it
            lines.replaceRange(u.gpa, e.from, e.to - e.from, e.lines) catch u.oom();
            last = e.from;
        }
        r.keep(s.path, before);
        u.writeFile(s.path, std.mem.join(u.gpa, "\n", lines.items) catch u.oom()) catch {};
    }
    return r;
}

/// Move the report files of `crashes` into `dir/sub`, each with `why` added to it.
pub fn archive(crashes: []const Crash, sub: []const u8, why: []const u8) void {
    var moved: std.ArrayList([]const u8) = .empty;
    for (crashes) |c| for (c.reports.items) |r| {
        if (gen.contains(moved.items, r.file)) continue;
        u.append([]const u8, &moved, r.file);
        const text = u.readFileOrNull(r.file) orelse continue;
        const to = u.fmt("{s}/{s}/{s}", .{ dir, sub, std.fs.path.basename(r.file) });
        const note = if (why.len > 0) u.fmt("why: {s}\n", .{why}) else "";
        u.writeFile(to, u.fmt("{s}{s}", .{ text, note })) catch continue;
        std.Io.Dir.cwd().deleteFile(u.io, r.file) catch {};
    };
}

// ---- tests ------------------------------------------------------------------------------

const T = std.testing;

test "crash reports are read back, from both targets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const zig =
        \\yumc crash report
        \\time: 1765400000
        \\target: zig
        \\program: ./zig-out/bin/game
        \\gen: abc
        \\message: index out of bounds: index 7, len 3
        \\at: src/game.yum:2 pick
        \\at: ? yum_fs.read_file
        \\at: src/game.yum:18 main
        \\trace:
        \\  thread 1 panic: index out of bounds: index 7, len 3
        \\  at: not a frame
        \\end
        \\
    ;
    const rs = parse("a.txt", zig);
    try T.expectEqual(@as(usize, 1), rs.len);
    try T.expectEqualStrings("index out of bounds: index 7, len 3", rs[0].message);
    try T.expectEqual(@as(usize, 3), rs[0].frames.len);
    try T.expectEqualStrings("src/game.yum", rs[0].frames[0].path);
    try T.expectEqual(@as(u32, 2), rs[0].frames[0].line);
    try T.expectEqualStrings("pick", rs[0].frames[0].name);
    try T.expectEqual(@as(u32, 0), rs[0].frames[1].line);
    const c = "yumc crash report\ntime: 1\ntarget: c\nmessage: game.yum line 12: index 7 is outside a list of 3\nend\n" ++
        "yumc crash report\ntime: 2\ntarget: c\nmessage: game.yum line 12: index 9 is outside a list of 4\nend\n";
    const cs = parse("b.txt", c);
    try T.expectEqual(@as(usize, 2), cs.len);
    try T.expectEqualStrings("game.yum", cs[0].frames[0].path);
    try T.expectEqual(@as(u32, 12), cs[0].frames[0].line);
    // the same crash with other numbers
    try T.expectEqualStrings(key(cs[0]), key(cs[1]));
}

test "a hole gets its new code, and keeps its children" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const text =
        \\pub fn f() void {
        \\    // yum:hole L4 for each item {
        \\    for (xs) |x| {
        \\        // yum:children
        \\        g(x); // L5
        \\        // yum:end children
        \\    }
        \\    // yum:end hole
        \\    // yum:hole L7 pick one
        \\    const y = xs[9];
        \\    // yum:end hole
        \\}
    ;
    const a = try replaceHole(text, 7, "if (xs.len > 9) {\n    const y = xs[9];\n}");
    try T.expect(std.mem.indexOf(u8, a, "    // yum:hole L7 pick one\n    if (xs.len > 9) {\n        const y = xs[9];\n    }\n    // yum:end hole\n}") != null);
    const b = try replaceHole(text, 4, "for (xs[0..n]) |x| {\n    // yum:children\n}");
    try T.expect(std.mem.indexOf(u8, b, "    for (xs[0..n]) |x| {\n        // yum:children\n        g(x); // L5\n        // yum:end children\n    }\n    // yum:end hole\n    // yum:hole L7") != null);
    try T.expectError(error.ChildrenLost, replaceHole(text, 4, "for (xs) |x| {}"));
    try T.expectError(error.NoHole, replaceHole(text, 99, "x"));
}

test "the answer is read as blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const bs = parseAnswer("=== hole L7\n```zig\nif (a) b();\n```\n\n=== hint L7\nthe list may be empty\n=== skip 2\nthe file is missing\n");
    try T.expectEqual(@as(usize, 3), bs.len);
    try T.expectEqualStrings("hole", bs[0].kind);
    try T.expectEqualStrings("L7", bs[0].arg);
    try T.expectEqualStrings("if (a) b();", bs[0].body);
    try T.expectEqualStrings("the list may be empty", bs[1].body);
    try T.expectEqualStrings("2", bs[2].arg);
}
