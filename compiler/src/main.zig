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

const usage =
    \\yumc - the Yum compiler (see SPEC.md)
    \\
    \\usage: yumc <command> [file.yum] [flags]
    \\
    \\commands:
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
    \\  diff      show what changed since the last build, and hand edits
    \\  adopt     write yum.lock for the existing output, without the AI
    \\  fmt       lay the source files out the usual way (indentation, empty lines); no AI,
    \\              and nothing is compiled again because of it
    \\              --check    change nothing; fail if a file would change
    \\  def FILE:LINE:COL   where the name at that place is declared (for editors)
    \\  refs FILE:LINE:COL  every place that name is used
    \\
    \\The file defaults to `main` in .yumconfig.
    \\
;

pub fn main(init: std.process.Init) !void {
    u.gpa = init.arena.allocator();
    u.io = init.io;
    u.color = init.environ_map.get("NO_COLOR") == null;
    backend.env = init.environ_map;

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
        } else if (u.eql(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (u.startsWith(a, "-")) {
            u.print("{s} unknown flag `{s}`\n\n{s}", .{ u.red("error:"), a, usage });
            std.process.exit(2);
        } else {
            file_arg = a;
        }
    }

    var cfg = config.load(".yumconfig") catch std.process.exit(2);
    if (u.eql(cmd, "def") or u.eql(cmd, "refs")) {
        const pos = nav.parsePos(file_arg orelse "") orelse {
            u.print("{s} `yumc {s}` needs a place: `yumc {s} game.yum:12:5`\n", .{ u.red("error:"), cmd, cmd });
            std.process.exit(2);
        };
        std.process.exit(if (cmdNav(cfg, pos, if (u.eql(cmd, "def")) .def else .refs)) 0 else 1);
    }
    const path = file_arg orelse cfg.main orelse {
        u.print("{s} no source file: pass one (`yumc {s} idea.yum`) or set `main = ...` in .yumconfig\n", .{ u.red("error:"), cmd });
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
    var d: ast.Diags = .{};
    gen.configure(cfg);
    const file = project.load(path, &d) orelse return null;
    if (d.errorCount() == 0) check.check(file, cfg, &d);
    d.report(path, file.lines);
    return .{ .file = file, .diags = d };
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
    return l.diags.errorCount() == 0;
}

/// `cfg` may change: when the build tool of the target is missing, the user
/// can pick another target (toolchain.zig).
fn cmdBuild(cfg: *config.Config, path: []const u8, opts: gen.BuildOptions) bool {
    const l = load(cfg.*, path) orelse return false;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        return false;
    }
    if (!opts.dry_run and !toolchain.ensure(cfg)) return false;
    return gen.build(cfg.*, l.file, l.diags.list.items, opts) catch |e| {
        if (e == error.GenFailed) {
            u.print("{s} {s}\n", .{ u.red("error:"), gen.last_error });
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
    // The zig target: yumc built the program a moment ago, so it is started directly, and
    // its stderr is read so that a crash is reported as a line of the Yum source.
    const wants_direct = !tests and cfg.run == null and u.eql(cfg.target, "zig") and @import("builtin").os.tag != .windows;
    const exe_path = u.fmt("./zig-out/bin/{s}", .{std.fs.path.stem(path)});
    // (a build command of your own may put the program elsewhere: then `zig build run` as before)
    const direct = wants_direct and (u.runInteractive(u.fmt("[ -x {s} ]", .{shellQuote(exe_path)})) catch false);
    if (direct) run_cmd = exe_path;
    if (program_args.len > 0) {
        var with: u.Str = .empty;
        u.put(&with, run_cmd);
        // `zig build run` passes on what comes after `--`; a program started directly takes them as they are
        if (u.eql(run_cmd, "zig build run")) u.put(&with, " --");
        for (program_args) |a| u.putf(&with, " {s}", .{shellQuote(a)});
        run_cmd = with.items;
    }
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), run_cmd });
    const ok = if (direct) crash.run(run_cmd, cfg.outFile(), path) catch false else u.runInteractive(run_cmd) catch false;
    if (tests and ok) u.print("{s} all laws hold\n", .{u.green("ok:")});
    return ok;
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
    _ = @import("fmt.zig");
    _ = @import("gen.zig");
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
