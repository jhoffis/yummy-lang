//! yumc: the Yum compiler. See SPEC.md.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const check = @import("check.zig");
const canon = @import("canon.zig");
const config = @import("config.zig");
const gen = @import("gen.zig");
const lockfile = @import("lock.zig");
const diff = @import("diff.zig");
const backend = @import("backend.zig");
const project = @import("project.zig");
const toolchain = @import("toolchain.zig");
const crash = @import("crash.zig");
const nav = @import("nav.zig");
const fmt = @import("fmt.zig");
const fill = @import("fill.zig");
const fix = @import("fix.zig");

/// The entry file when neither the command line nor `main` in .yumconfig names one.
const default_main = "src/main.yum";

const usage =
    \\yumc - the Yum compiler (see SPEC.md)
    \\
    \\usage: yumc <command> [file.yum] [flags]
    \\
    \\commands:
    \\  init      start a project here (or in the folder given): .yumconfig, a hello
    \\              world in src/main.yum, and .gitignore; existing files are kept
    \\  check     parse and check the source; no AI
    \\  build     check, regenerate changed functions, build
    \\              --force    compile everything again and fill every prose hole again (costs tokens)
    \\              --redo=NAME,...  fill the prose holes of these functions again (when you
    \\                         don't like what the AI wrote; the other functions cost nothing)
    \\              --dry-run  print the prompt instead of calling the AI
    \\  run       build, then run the program; arguments after `--` go to the program
    \\              (`yumc run -- Ada Linus` fills `main(args)`)
    \\  test      build, then check the laws
    \\  debug     build, then open the program in gdb or lldb; with target = c you step
    \\              through the Yum source (`break game.yum:12`)
    \\  fix       the AI fixes the crashes kept in .yumc-errors/ (`yumc run` and programs
    \\              built with target = c keep them there), then builds
    \\              --dry-run  print the prompt instead of calling the AI
    \\  diff      show what changed since the last build, and hand edits
    \\  adopt     write yum.lock for the existing output, without the AI
    \\  fmt       lay the source files out the usual way (indentation, empty lines); no AI,
    \\              and nothing is compiled again because of it
    \\              --check    change nothing; fail if a file would change
    \\  clean     delete the build output (zig-out/, .zig-cache/, programs in gen/); the
    \\              generated source, yum.lock and the AI caches stay, so nothing costs tokens
    \\              --all      also delete .yum/ (the AI caches: later builds may cost tokens)
    \\  def FILE:LINE:COL   where the name at that place is declared (for editors)
    \\  refs FILE:LINE:COL  every place that name is used
    \\
    \\The file defaults to `main` in .yumconfig, and without one to src/main.yum.
    \\
;

pub fn main(init: std.process.Init) !void {
    u.gpa = init.arena.allocator();
    u.io = init.io;
    u.color = init.environ_map.get("NO_COLOR") == null;
    backend.env = init.environ_map;
    u.environ = init.environ_map;
    // the progress tree (builds, laws, AI calls); draws nothing unless a task runs
    // and stderr is a terminal
    u.progress = std.Progress.start(init.io, .{});
    defer u.progress.end();

    const args = try init.minimal.args.toSlice(u.gpa);
    if (args.len < 2 or u.eql(args[1], "-h") or u.eql(args[1], "--help") or u.eql(args[1], "help")) {
        u.print("{s}", .{usage});
        return;
    }
    const cmd = args[1];
    var file_arg: ?[]const u8 = null;
    var opts: gen.BuildOptions = .{};
    // everything after `--` belongs to the program that `run` starts
    var program_args: []const []const u8 = &.{};
    var fmt_check = false;
    var clean_all = false;
    for (args[2..], 2..) |a, i| {
        if (u.eql(a, "--")) {
            const rest = u.gpa.alloc([]const u8, args.len - i - 1) catch u.oom();
            for (args[i + 1 ..], 0..) |x, k| rest[k] = x;
            program_args = rest;
            break;
        } else if (u.eql(a, "--force")) {
            opts.force = true;
        } else if (u.startsWith(a, "--redo=")) {
            var names: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, a["--redo=".len..], ',');
            while (it.next()) |n| if (u.trim(n).len > 0) u.append([]const u8, &names, u.trim(n));
            opts.redo = names.items;
        } else if (u.eql(a, "--check") and u.eql(cmd, "fmt")) {
            fmt_check = true;
        } else if (u.eql(a, "--all") and u.eql(cmd, "clean")) {
            clean_all = true;
        } else if (u.eql(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (u.startsWith(a, "-")) {
            u.print("{s} unknown flag `{s}`\n\n{s}", .{ u.red("error:"), a, usage });
            std.process.exit(2);
        } else {
            file_arg = a;
        }
    }

    // before .yumconfig is read: there may not be one yet
    if (u.eql(cmd, "init")) std.process.exit(if (cmdInit(file_arg)) 0 else 1);

    var cfg = config.load(".yumconfig") catch std.process.exit(2);
    // needs no source file: it only deletes what builds leave behind
    if (u.eql(cmd, "clean")) std.process.exit(if (cmdClean(cfg, clean_all)) 0 else 1);
    if (u.eql(cmd, "def") or u.eql(cmd, "refs")) {
        const pos = nav.parsePos(file_arg orelse "") orelse {
            u.print("{s} `yumc {s}` needs a place: `yumc {s} game.yum:12:5`\n", .{ u.red("error:"), cmd, cmd });
            std.process.exit(2);
        };
        std.process.exit(if (cmdNav(cfg, pos, if (u.eql(cmd, "def")) .def else .refs)) 0 else 1);
    }
    const path = file_arg orelse cfg.main orelse blk: {
        if (u.exists(default_main)) break :blk default_main;
        u.print("{s} no source file: there is no `{s}`; create it, pass a file (`yumc {s} game.yum`), or set `main = ...` in .yumconfig\n", .{ u.red("error:"), default_main, cmd });
        std.process.exit(2);
    };

    const ok = if (u.eql(cmd, "check"))
        cmdCheck(cfg, path)
    else if (u.eql(cmd, "build"))
        cmdBuild(&cfg, path, opts)
    else if (u.eql(cmd, "run"))
        cmdRun(&cfg, path, opts, false, program_args)
    else if (u.eql(cmd, "test"))
        cmdRun(&cfg, path, opts, true, &.{})
    else if (u.eql(cmd, "debug"))
        cmdDebug(&cfg, path, opts, program_args)
    else if (u.eql(cmd, "fmt"))
        cmdFmt(path, fmt_check)
    else if (u.eql(cmd, "fix"))
        cmdFix(&cfg, path, opts)
    else if (u.eql(cmd, "diff"))
        cmdDiff(cfg, path)
    else if (u.eql(cmd, "adopt"))
        cmdAdopt(cfg, path)
    else blk: {
        u.print("{s} unknown command `{s}`\n\n{s}", .{ u.red("error:"), cmd, usage });
        break :blk false;
    };
    std.process.exit(if (ok) 0 else 1);
}

const Loaded = struct { file: ast.File, diags: ast.Diags };

/// Parse and check, printing diagnostics. Null if the file can't be read.
fn load(cfg: config.Config, path: []const u8) ?Loaded {
    var l = loadQuiet(cfg, path) orelse return null;
    l.diags.report(path, l.file.lines);
    return l;
}

/// Parse and check without printing anything yet.
fn loadQuiet(cfg: config.Config, path: []const u8) ?Loaded {
    var d: ast.Diags = .{};
    gen.configure(cfg);
    const file = project.load(path, &d) orelse return null;
    if (d.errorCount() == 0) {
        check.check(file, cfg, &d);
    } else checkUnbroken(file, cfg, &d);
    return .{ .file = file, .diags = d };
}

/// With errors from parsing, the functions that parsed without one are still
/// checked, so their mistakes show now and not one round later. Only what
/// is found inside them is kept, and not unknown names, which may well be
/// declarations that didn't parse.
fn checkUnbroken(file: ast.File, cfg: config.Config, d: *ast.Diags) void {
    var found: ast.Diags = .{};
    check.check(file, cfg, &found);
    for (found.list.items) |x| {
        if (u.eql(x.code, "E002") or u.eql(x.code, "E010") or u.eql(x.code, "E020") or u.eql(x.code, "E033")) continue;
        const f = for (file.fns) |fun| {
            if (!fun.is_extern and x.line >= fun.line and x.line <= fun.end_line) break fun;
        } else continue;
        const broken = for (d.list.items) |pe| {
            if (pe.severity == .err and pe.line >= f.line and pe.line <= f.end_line) break true;
        } else false;
        if (!broken) u.append(ast.Diag, &d.list, x);
    }
}

/// Load for a build: `@` lines without Yum code get theirs from the AI first
/// (fill.zig), and code of theirs that doesn't compile is written again, up
/// to `max_repairs` times. Then the program is plain Yum, and is reported and
/// compiled as such. Null if it can't be read, the AI can't be reached, or
/// this is a dry run that showed the request for the `@` lines.
fn loadFilled(cfg: config.Config, path: []const u8, opts: gen.BuildOptions) ?Loaded {
    fill.forget(opts.force, opts.redo);
    var l = loadQuiet(cfg, path) orelse return null;
    var round: u32 = 0;
    while (fill.wanted(l.diags) and round <= cfg.max_repairs) : (round += 1) {
        if (opts.dry_run) {
            fill.dryRun(cfg, l.file, l.diags);
            return null;
        }
        fill.ask(cfg, l.file, l.diags, round > 0) catch |e| {
            if (e != error.BackendFailed) u.print("{s} {s}\n", .{ u.red("error:"), @errorName(e) });
            return null;
        };
        l = loadQuiet(cfg, path) orelse return null;
    }
    // code that compiles goes into the source, in place of its `@` line
    if (!opts.dry_run and fill.inlineCode(l.diags) > 0) {
        const before = l.diags;
        l = loadQuiet(cfg, path) orelse return null;
        // a `~` that only shaped those `@` lines has nothing left to shape: it becomes a comment
        if (fill.retireMoods(before, l.diags) > 0) l = loadQuiet(cfg, path) orelse return null;
    }
    l.diags.report(path, l.file.lines);
    if (l.diags.errorCount() > 0 or fill.pending() > 0) {
        fill.explain(l.diags);
        // an `@` line can't be compiled as it is: it has to become Yum first
        if (l.diags.errorCount() == 0) l.diags.err("E048", 0, 0, "an `@` line has no Yum code");
    }
    return l;
}

fn summary(d: ast.Diags) void {
    const e = d.errorCount();
    const w = d.warningCount();
    if (e > 0) {
        u.print("{s}\n", .{u.red(u.fmt("{d} error(s), {d} warning(s)", .{ e, w }))});
    } else if (w > 0) {
        u.print("{s}\n", .{u.yellow(u.fmt("{d} warning(s)", .{w}))});
    } else {
        u.print("{s}\n", .{u.green("no problems")});
    }
}

fn cmdCheck(cfg: config.Config, path: []const u8) bool {
    const l = load(cfg, path) orelse return false;
    summary(l.diags);
    if (fill.pending() > 0) u.print("{s} {d} `@` line(s) have no Yum code yet: `yumc build` asks the AI for it\n", .{ u.cyan("yumc:"), fill.pending() });
    return l.diags.errorCount() == 0;
}

/// `cfg` may change: when the build tool of the target is missing, the user
/// can pick another target (toolchain.zig).
fn cmdBuild(cfg: *config.Config, path: []const u8, opts: gen.BuildOptions) bool {
    const l = loadFilled(cfg.*, path, opts) orelse return opts.dry_run and fill.sites.items.len > 0;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        return false;
    }
    if (!opts.dry_run and !toolchain.ensure(cfg)) return false;
    return gen.build(cfg.*, l.file, l.diags.list.items, opts) catch |e| {
        if (e == error.GenFailed) {
            u.print("{s} {s}\n", .{ u.red("error:"), gen.last_error });
        } else if (u.shellHelp(e)) |help| {
            u.print("{s} {s}\n", .{ u.red("error:"), help });
        } else if (e != error.BackendFailed) {
            u.print("{s} {s}\n", .{ u.red("error:"), @errorName(e) });
        }
        return false;
    };
}

/// `s` as one word for `sh`.
fn shellQuote(s: []const u8) []const u8 {
    var out: u.Str = .empty;
    u.put(&out, "'");
    for (s) |ch| {
        if (ch == '\'') u.put(&out, "'\\''") else out.append(u.gpa, ch) catch u.oom();
    }
    u.put(&out, "'");
    return out.items;
}

fn cmdRun(cfg: *config.Config, path: []const u8, opts: gen.BuildOptions, tests: bool, program_args: []const []const u8) bool {
    if (!cmdBuild(cfg, path, opts)) return false;
    if (opts.dry_run) return true;
    if (cfg.kind == .lib and !tests and cfg.run == null) {
        u.print("{s} a library (kind = lib) has no program to run: link zig-out/lib into yours, or set `run = ...` in .yumconfig\n", .{u.red("error:")});
        return false;
    }
    var run_cmd: []const u8 = if (tests)
        gen.testCommand(cfg.*) orelse {
            u.print("{s} `yumc test` needs target = zig or target = c\n", .{u.red("error:")});
            return false;
        }
    else
        cfg.runCmd() orelse {
            u.print("{s} no run command for target `{s}`; set `run = ...` in .yumconfig\n", .{ u.red("error:"), cfg.target });
            return false;
        };
    // The zig target: yumc built the program a moment ago, so it is started directly (a
    // second `zig build` would only cost seconds). Off Windows its stderr is read too, so
    // that a crash is reported as a line of the Yum source.
    const windows = @import("builtin").os.tag == .windows;
    const exe_path = u.fmt("./zig-out/bin/{s}{s}", .{ std.fs.path.stem(path), if (windows) ".exe" else "" });
    // (a build command of your own may put the program elsewhere: then `zig build run` as before)
    const started = !tests and cfg.run == null and u.eql(cfg.target, "zig") and u.exists(exe_path[2..]);
    const direct = started and !windows;
    if (started) run_cmd = exe_path;
    if (program_args.len > 0) {
        var with: u.Str = .empty;
        u.put(&with, run_cmd);
        // `zig build run` passes on what comes after `--`; a program started directly takes them as they are
        if (u.eql(run_cmd, "zig build run")) u.put(&with, " --");
        for (program_args) |a| u.putf(&with, " {s}", .{shellQuote(a)});
        run_cmd = with.items;
    }
    // the build that just ran (or the one this program comes from) checked the laws
    if (tests and gen.laws_held) {
        u.print("{s} all laws hold\n", .{u.green("ok:")});
        return true;
    }
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), run_cmd });
    const before = fix.loadAll("").len;
    const ok = if (direct) crash.run(run_cmd, cfg.outFile(), path) catch false else u.runInteractive(run_cmd) catch false;
    // a program built with target = c keeps its crash itself
    if (!ok and !direct and fix.loadAll("").len > before) u.print("{s} the crash is saved in {s}/: `yumc fix` asks the AI to fix it\n", .{ u.cyan("yumc:"), fix.dir });
    if (tests and ok) u.print("{s} all laws hold\n", .{u.green("ok:")});
    return ok;
}

/// `yumc fix`: the crashes in .yumc-errors/ go to the AI with the functions they
/// happened in; its fix goes into the generated code (and a bit into the Yum
/// source), and the program is built again. If that build fails, every file is
/// put back as it was and the reports stay (fix.zig).
fn cmdFix(cfg: *config.Config, path: []const u8, opts: gen.BuildOptions) bool {
    const reports = fix.loadAll("");
    if (reports.len == 0) {
        u.print("{s} no crashes in {s}/: nothing to fix\n", .{ u.green("ok:"), fix.dir });
        return true;
    }
    if (!gen.compiles(cfg.*)) {
        u.print("{s} `yumc fix` needs target = zig or target = c\n", .{u.red("error:")});
        return false;
    }
    const l = load(cfg.*, path) orelse return false;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        u.print("{s} the program has errors: fix those first, then `yumc fix`\n", .{u.red("error:")});
        return false;
    }
    const current = u.readFileOrNull(cfg.outFile()) orelse {
        u.print("{s} {s} isn't there: build the program first (`yumc build`)\n", .{ u.red("error:"), cfg.outFile() });
        return false;
    };
    const sections = gen.parseSections(current, cfg.comment()) catch null;
    const all = fix.group(l.file, reports, current);

    // only a crash with a place in the source can be fixed; the rest costs nothing
    var todo: std.ArrayList(fix.Crash) = .empty;
    var nowhere: std.ArrayList(fix.Crash) = .empty;
    for (all) |c| u.append(fix.Crash, if (c.fns.items.len > 0) &todo else &nowhere, c);
    u.print("{s} {d} crash report(s), {d} different crash(es)\n", .{ u.cyan("yumc:"), reports.len, all.len });
    for (all, 0..) |c, i| {
        const fns = blk: {
            var s: u.Str = .empty;
            for (c.fns.items, 0..) |f, k| u.putf(&s, "{s}{s}", .{ if (k > 0) ", " else "", f.name });
            break :blk s.items;
        };
        u.print("  {d}. {s}{s}  {s}\n", .{ i + 1, c.first().message, if (c.reports.items.len > 1) u.fmt(" (x{d})", .{c.reports.items.len}) else "", u.dim(if (fns.len > 0) u.fmt("in fn {s}", .{fns}) else "no place in the source known: not sent") });
    }
    if (todo.items.len == 0) {
        if (!opts.dry_run) fix.archive(nowhere.items, "skipped", "no place in the Yum source known");
        u.print("{s} none of them points into the Yum source, so there is nothing to send to the AI; moved to {s}/skipped/\n", .{ u.yellow("warning:"), fix.dir });
        return true;
    }

    const system = fix.systemPrompt(cfg.*);
    const user = fix.userPrompt(cfg.*, l.file, todo.items, sections);
    if (opts.dry_run) {
        u.print("{s}\n\n---\n\n{s}\n", .{ backend.withPreamble(system), user });
        u.print("{s} would send ~{s} tokens; nothing was sent\n", .{ u.cyan("yumc:"), backend.kilo((system.len + user.len) / 4) });
        return true;
    }
    const answer = backend.generate(cfg.*, .{ .model = cfg.model, .effort = cfg.effort, .system = system, .user = user, .label = u.fmt("fixing {d} crash(es)", .{todo.items.len}) }) catch |e| {
        if (e != error.BackendFailed) u.print("{s} {s}\n", .{ u.red("error:"), @errorName(e) });
        return false;
    };
    const r = fix.apply(cfg.*, l.file, fix.parseAnswer(answer));

    // the crashes the AI could do nothing about
    var skipped: std.ArrayList(fix.Crash) = .empty;
    var fixed: std.ArrayList(fix.Crash) = .empty;
    for (todo.items, 1..) |c, n| {
        const why = for (r.skipped.items) |s| {
            if (s.n == n) break s.why;
        } else null;
        if (why) |w| {
            u.print("  {s} crash {d}: {s}\n", .{ u.dim("skip"), n, w });
            u.append(fix.Crash, &skipped, c);
            fix.archive(&.{c}, "skipped", w);
        } else u.append(fix.Crash, &fixed, c);
    }
    fix.archive(nowhere.items, "skipped", "no place in the Yum source known");
    if (r.changed() == 0) {
        u.print("{s} the AI changed nothing{s}\n", .{ u.yellow("warning:"), if (fixed.items.len > 0) "; the reports stay for another try" else "" });
        u.print("{s} cost: {s}\n", .{ u.cyan("yumc:"), backend.total.report() });
        return skipped.items.len > 0 and fixed.items.len == 0;
    }
    u.print("{s} {d} hole(s), {d} helper block(s) and {d} Yum place(s) changed, {d} `§` hint(s) added\n", .{ u.cyan("yumc:"), r.holes, r.helpers, r.yums, r.hints });
    for (r.paths.items) |p| u.print("  {s} {s}\n", .{ u.yellow("~"), p });

    // the fixed source must still be Yum without errors, and build
    const again = loadQuiet(cfg.*, path);
    const sound = if (again) |a| a.diags.errorCount() == 0 else false;
    var build_opts = opts;
    build_opts.fixed = r.fns.items;
    const ok = sound and cmdBuild(cfg, path, build_opts);
    if (!ok) {
        if (!sound) if (again) |a| {
            var d = a.diags;
            d.report(path, a.file.lines);
        };
        r.undo();
        u.print("{s} the fixed program {s}, so every file was put back as it was; the reports stay in {s}/\n", .{ u.red("error:"), if (sound) "doesn't build" else "has errors", fix.dir });
        u.print("{s} cost: {s}\n", .{ u.cyan("yumc:"), backend.total.report() });
        return false;
    }
    fix.archive(fixed.items, "fixed", "");
    u.print("{s} {d} crash(es) fixed (reports moved to {s}/fixed/); run the program again to see\n", .{ u.green("ok:"), fixed.items.len, fix.dir });
    return true;
}

fn cmdDiff(cfg: config.Config, path: []const u8) bool {
    const l = load(cfg, path) orelse return false;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        return false;
    }
    const file = l.file;
    const filler = canon.fillerList(cfg);
    const lock = lockfile.load() orelse {
        u.print("no {s} yet: every function is new. Run `yumc build` (or `yumc adopt`).\n", .{lockfile.path});
        return true;
    };
    const out_text = u.readFileOrNull(cfg.outFile());
    const secs: ?gen.Sections = if (out_text) |t| gen.parseSections(t, cfg.comment()) catch null else null;

    var changes: usize = 0;
    for (file.fns) |f| {
        const text = canon.fnText(f, filler, false);
        const h = canon.fnHash(file, f, cfg, filler);
        if (lock.find(f.name)) |lf| {
            if (u.eql(lf.hash, h)) {
                u.print("  {s}\n", .{u.dim(u.fmt("= fn {s}", .{f.name}))});
            } else {
                changes += 1;
                if (u.eql(lf.canon, text)) {
                    u.print("  {s} {s}\n", .{ u.yellow(u.fmt("~ fn {s}", .{f.name})), u.dim("(a callee's signature, a file attribute, a let, the target or the deps changed)") });
                } else {
                    u.print("  {s}\n", .{u.yellow(u.fmt("~ fn {s}", .{f.name}))});
                    diff.show(lf.canon, text);
                }
            }
            if (secs) |s| if (s.get(f.name)) |sec| {
                if (!u.eql(u.hash(sec), lf.gen_hash)) {
                    u.print("    {s} the generated code for {s} was edited by hand\n", .{ u.yellow("!"), f.name });
                }
            };
        } else {
            changes += 1;
            u.print("  {s}\n", .{u.green(u.fmt("+ fn {s} (new)", .{f.name}))});
        }
    }
    for (lock.fns) |lf| {
        if (file.findFn(lf.name) == null) {
            changes += 1;
            u.print("  {s}\n", .{u.red(u.fmt("- fn {s} (removed)", .{lf.name}))});
        }
    }
    if (changes == 0) u.print("{s}\n", .{u.green("no changes since the last build")}) else u.print("{d} function(s) will be regenerated by `yumc build`\n", .{changes});
    return true;
}

fn cmdAdopt(cfg: config.Config, path: []const u8) bool {
    const l = load(cfg, path) orelse return false;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        return false;
    }
    const out_path = cfg.outFile();
    const text = u.readFileOrNull(out_path) orelse {
        u.print("{s} {s} doesn't exist; nothing to adopt\n", .{ u.red("error:"), out_path });
        return false;
    };
    var all: std.ArrayList([]const u8) = .empty;
    for (l.file.fns) |f| u.append([]const u8, &all, f.name);
    gen.writeLock(cfg, l.file, text, canon.fillerList(cfg), null, all.items) catch {
        u.print("{s} {s}\n", .{ u.red("error:"), gen.last_error });
        return false;
    };
    u.print("{s} wrote {s}: {d} function(s) in {s} are now tracked\n", .{ u.green("ok:"), lockfile.path, l.file.fns.len, out_path });
    return true;
}

test {
    _ = parser;
    _ = canon;
    _ = @import("same.zig");
    _ = @import("laws.zig");
    _ = @import("spell.zig");
    _ = @import("logic.zig");
    _ = @import("emit.zig");
    _ = @import("emit_c.zig");
    _ = @import("crash.zig");
    _ = @import("nav.zig");
    _ = @import("imports.zig");
    _ = @import("fmt.zig");
    _ = @import("members.zig");
    _ = @import("reach.zig");
    _ = @import("autofree.zig");
    _ = @import("gen.zig");
    _ = @import("refs.zig");
    _ = @import("lower.zig");
    _ = fill;
    _ = fix;
    _ = project;
}

/// `yumc def` and `yumc refs`. The program is the one of `.yumconfig`; a file
/// that is not part of it is looked at on its own.
fn cmdNav(cfg: config.Config, pos: nav.Pos, mode: nav.Mode) bool {
    gen.configure(cfg);
    var d: ast.Diags = .{};
    if (cfg.main) |m| if (project.load(m, &d)) |file| {
        for (ast.sources) |s| if (std.mem.endsWith(u8, pos.path, std.fs.path.basename(s.path))) return nav.run(file, pos, mode);
    };
    var d2: ast.Diags = .{};
    const file = project.load(pos.path, &d2) orelse return false;
    return nav.run(file, pos, mode);
}

/// `yumc debug`: the program in a debugger. For the c target the debug build
/// carries `#line` directives, so breakpoints and steps are in Yum lines.
fn cmdDebug(cfg: *config.Config, path: []const u8, opts: gen.BuildOptions, program_args: []const []const u8) bool {
    if (!cmdBuild(cfg, path, opts)) return false;
    if (opts.dry_run) return true;
    if (cfg.kind == .lib) {
        u.print("{s} a library (kind = lib) has no program to debug\n", .{u.red("error:")});
        return false;
    }
    var exe: []const u8 = undefined;
    if (u.eql(cfg.target, "c")) {
        const text = u.readFileOrNull(cfg.outFile()) orelse return false;
        u.writeFile(gen.debugFile(cfg.*), crash.debugSource(text, cfg.outFile(), path)) catch return false;
        const cc = gen.cCommand(cfg.*, path, .debug);
        if (!(u.runInteractive(cc) catch false)) {
            u.print("{s} the debug build failed: {s}\n", .{ u.red("error:"), cc });
            return false;
        }
        exe = u.fmt("./{s}/main_debug", .{cfg.out});
        u.print("{s} built {s}: lines are those of the Yum source (`break {s}:12`, `next`, `print name`; a variable `x` may be `x_` when C has that name)\n", .{ u.cyan("yumc:"), exe, std.fs.path.basename(path) });
    } else if (u.eql(cfg.target, "zig")) {
        // the program is built optimized; a debugger wants it built as written
        if (!(u.runInteractive("zig build -Doptimize=Debug") catch false)) {
            u.print("{s} the debug build failed: zig build -Doptimize=Debug\n", .{u.red("error:")});
            return false;
        }
        exe = u.fmt("./zig-out/bin/{s}", .{std.fs.path.stem(path)});
        u.print("{s} the zig target is debugged in {s}: a `// L12` at the end of a line is its Yum line. With `target = c` the debugger steps through the Yum source itself.\n", .{ u.cyan("yumc:"), cfg.outFile() });
    } else {
        u.print("{s} `yumc debug` needs target = zig or target = c\n", .{u.red("error:")});
        return false;
    }
    const dbg: []const u8 = if (u.runInteractive("command -v gdb >/dev/null 2>&1") catch false)
        "gdb -q --args"
    else if (u.runInteractive("command -v lldb >/dev/null 2>&1") catch false)
        "lldb --"
    else {
        u.print("{s} no gdb or lldb found; the program to debug is {s}\n", .{ u.yellow("warning:"), exe });
        return true;
    };
    var cmd: u.Str = .empty;
    u.putf(&cmd, "{s} {s}", .{ dbg, exe });
    for (program_args) |a| u.putf(&cmd, " {s}", .{shellQuote(a)});
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), cmd.items });
    return u.runInteractive(cmd.items) catch false;
}

/// `yumc fmt`: the file and everything it imports.
/// The files `yumc init` writes: the smallest project that builds and runs.
const init_files = [_]struct { path: []const u8, text: []const u8 }{
    .{ .path = ".yumconfig", .text =
    \\# Yum project settings (SPEC.md section 9)
    \\target = zig             # or c
    \\main   = src/main.yum
    \\
    },
    .{ .path = default_main, .text =
    \\// Your program starts here: `yumc run` builds and runs it.
    \\// Code like this compiles without the AI. A line starting with `|` is plain
    \\// language for the AI to turn into code (see SPEC.md section 5.1).
    \\
    \\main {
    \\    print("Hello, world!");
    \\}
    \\
    },
    .{ .path = ".gitignore", .text =
    \\# Zig build output and caches: rebuilt by `zig build` (yumc runs it for you)
    \\zig-out/
    \\.zig-cache/
    \\
    \\# yumc's local caches. Commit yum.lock and gen/: they let a fresh clone
    \\# build without calling the AI.
    \\.yum/
    \\
    \\# crashes of the program, until `yumc fix` deals with them
    \\.yumc-errors/
    \\
    \\# secrets (the API backend reads ANTHROPIC_API_KEY)
    \\.env
    \\*.key
    \\
    },
};

/// `yumc init [dir]`: a new project with a hello world. A file that is
/// already there is left alone, so running it twice changes nothing.
/// Delete what builds leave behind. The generated source in `out`, yum.lock and
/// yum.fill are kept: a fresh clone builds from them without the AI. The AI
/// caches in .yum/ go only with --all.
fn cmdClean(cfg: config.Config, all: bool) bool {
    // zig-out/ could be anyone's (yumc's own lives in one): touch nothing
    // unless this folder is a Yum project
    if (!u.exists(".yumconfig") and !u.exists(lockfile.path) and !u.exists(default_main)) {
        u.print("{s} nothing to clean: this is not a Yum project (no .yumconfig, {s} or {s})\n", .{ u.cyan("yumc:"), lockfile.path, default_main });
        return true;
    }
    const cwd = std.Io.Dir.cwd();
    var removed: std.ArrayList([]const u8) = .empty;
    var ok = true;

    var trees: std.ArrayList([]const u8) = .empty;
    if (cfg.build == null) {
        u.append([]const u8, &trees, "zig-out");
        u.append([]const u8, &trees, ".zig-cache");
    }
    if (all) u.append([]const u8, &trees, ".yum");
    for (trees.items) |t| {
        if (!u.exists(t)) continue;
        cwd.deleteTree(u.io, t) catch |e| {
            u.print("{s} could not delete {s}/: {s}\n", .{ u.red("error:"), t, @errorName(e) });
            ok = false;
            continue;
        };
        u.append([]const u8, &removed, u.fmt("{s}/", .{t}));
    }

    var files: std.ArrayList([]const u8) = .empty;
    if (!all) {
        u.append([]const u8, &files, ".yum/built");
        u.append([]const u8, &files, u.fmt(".yum/failed.{s}", .{cfg.ext()}));
    }
    // programs and objects the C-like targets compile next to the generated source
    if (cfg.build == null) {
        for ([_][]const u8{ "main", "main_test", "main_debug" }) |exe| {
            u.append([]const u8, &files, u.fmt("{s}/{s}", .{ cfg.out, exe }));
            u.append([]const u8, &files, u.fmt("{s}/{s}.exe", .{ cfg.out, exe }));
        }
        u.append([]const u8, &files, gen.debugFile(cfg));
        if (cwd.openDir(u.io, cfg.out, .{ .iterate = true })) |d| {
            defer d.close(u.io);
            var it = d.iterate();
            while (it.next(u.io) catch null) |e| {
                if (e.kind != .file) continue;
                const n = e.name;
                if (u.endsWith(n, ".o") or u.endsWith(n, ".obj") or (u.startsWith(n, "lib") and u.endsWith(n, ".a")))
                    u.append([]const u8, &files, u.fmt("{s}/{s}", .{ cfg.out, n }));
            }
        } else |_| {}
    }
    for (files.items) |f| {
        if (!u.exists(f)) continue;
        cwd.deleteFile(u.io, f) catch |e| {
            u.print("{s} could not delete {s}: {s}\n", .{ u.red("error:"), f, @errorName(e) });
            ok = false;
            continue;
        };
        u.append([]const u8, &removed, f);
    }

    if (removed.items.len == 0) {
        u.print("{s}\n", .{u.green("already clean")});
    } else {
        for (removed.items) |r| u.print("  removed {s}\n", .{r});
        u.print("{s} {d} item(s) removed{s}\n", .{ u.green("ok:"), removed.items.len, if (all) "; the AI caches are gone, so the next build may cost tokens" else "" });
    }
    if (cfg.build != null) u.print("{s} `build = ...` in .yumconfig is your own build, so its output was left alone\n", .{u.cyan("yumc:")});
    return ok;
}

fn cmdInit(dir_arg: ?[]const u8) bool {
    const dir = dir_arg orelse ".";
    var wrote: usize = 0;
    for (init_files) |f| {
        const path = if (u.eql(dir, ".")) f.path else u.fmt("{s}/{s}", .{ dir, f.path });
        if (u.exists(path)) {
            u.print("  {s} {s} (already there, left as it is)\n", .{ u.dim("skip"), path });
            continue;
        }
        u.writeFile(path, f.text) catch |e| {
            u.print("{s} can't write {s}: {s}\n", .{ u.red("error:"), path, @errorName(e) });
            return false;
        };
        u.print("  {s} {s}\n", .{ u.green("create"), path });
        wrote += 1;
    }
    if (wrote == 0) {
        u.print("{s} nothing to do: the project is already set up\n", .{u.cyan("yumc:")});
        return true;
    }
    const cd = if (u.eql(dir, ".")) "" else u.fmt("cd {s} && ", .{dir});
    u.print("{s} ready. Try: {s}yumc run\n", .{ u.cyan("yumc:"), cd });
    return true;
}

fn cmdFmt(path: []const u8, check_only: bool) bool {
    var d: ast.Diags = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    if (project.load(path, &d) != null) {
        for (ast.sources) |s| u.append([]const u8, &paths, s.path);
    } else u.append([]const u8, &paths, path);
    var ok = true;
    var changed: usize = 0;
    for (paths.items) |p| {
        const src = u.readFileOrNull(p) orelse {
            u.print("{s} can't read {s}\n", .{ u.red("error:"), p });
            ok = false;
            continue;
        };
        const out = fmt.format(src);
        if (u.eql(out, src)) continue;
        if (!fmt.sameProgram(p, src, out)) {
            u.print("{s} {s}: left as it is, the new layout would not mean the same to yumc (please report this)\n", .{ u.yellow("warning:"), p });
            ok = false;
            continue;
        }
        changed += 1;
        if (check_only) {
            u.print("{s} {s} is not formatted\n", .{ u.yellow("fmt:"), p });
            ok = false;
        } else {
            u.writeFile(p, out) catch {
                u.print("{s} can't write {s}\n", .{ u.red("error:"), p });
                ok = false;
                continue;
            };
            u.print("{s} formatted {s}\n", .{ u.green("ok:"), p });
        }
    }
    if (changed == 0 and ok) u.print("{s} nothing to change in {d} file(s)\n", .{ u.green("ok:"), paths.items.len });
    return ok;
}
