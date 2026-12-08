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

const usage =
    \\yumc - the Yum compiler (see SPEC.md)
    \\
    \\usage: yumc <command> [file.yum] [flags]
    \\
    \\commands:
    \\  check     parse and check the source; no AI
    \\  build     check, regenerate changed functions, build
    \\              --force    regenerate every function
    \\              --dry-run  print the prompt instead of calling the AI
    \\  run       build, then run the program
    \\  test      build, then check the laws
    \\  diff      show what changed since the last build, and hand edits
    \\  adopt     write yum.lock for the existing output, without the AI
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
    for (args[2..]) |a| {
        if (u.eql(a, "--force")) {
            opts.force = true;
        } else if (u.eql(a, "--dry-run")) {
            opts.dry_run = true;
        } else if (u.startsWith(a, "-")) {
            u.print("{s} unknown flag `{s}`\n\n{s}", .{ u.red("error:"), a, usage });
            std.process.exit(2);
        } else {
            file_arg = a;
        }
    }

    const cfg = config.load(".yumconfig") catch std.process.exit(2);
    const path = file_arg orelse cfg.main orelse {
        u.print("{s} no source file: pass one (`yumc {s} idea.yum`) or set `main = ...` in .yumconfig\n", .{ u.red("error:"), cmd });
        std.process.exit(2);
    };

    const ok = if (u.eql(cmd, "check"))
        cmdCheck(cfg, path)
    else if (u.eql(cmd, "build"))
        cmdBuild(cfg, path, opts)
    else if (u.eql(cmd, "run"))
        cmdRun(cfg, path, opts, false)
    else if (u.eql(cmd, "test"))
        cmdRun(cfg, path, opts, true)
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

fn cmdBuild(cfg: config.Config, path: []const u8, opts: gen.BuildOptions) bool {
    const l = load(cfg, path) orelse return false;
    if (l.diags.errorCount() > 0) {
        summary(l.diags);
        return false;
    }
    return gen.build(cfg, l.file, l.diags.list.items, opts) catch |e| {
        if (e == error.GenFailed) {
            u.print("{s} {s}\n", .{ u.red("error:"), gen.last_error });
        } else if (e != error.BackendFailed) {
            u.print("{s} {s}\n", .{ u.red("error:"), @errorName(e) });
        }
        return false;
    };
}

fn cmdRun(cfg: config.Config, path: []const u8, opts: gen.BuildOptions, tests: bool) bool {
    if (!cmdBuild(cfg, path, opts)) return false;
    if (opts.dry_run) return true;
    const run_cmd = if (tests)
        (if (u.eql(cfg.target, "zig")) "zig build test" else {
            u.print("{s} `yumc test` needs target = zig in v0.1\n", .{u.red("error:")});
            return false;
        })
    else
        cfg.runCmd() orelse {
            u.print("{s} no run command for target `{s}`; set `run = ...` in .yumconfig\n", .{ u.red("error:"), cfg.target });
            return false;
        };
    u.print("{s} {s}\n", .{ u.cyan("yumc:"), run_cmd });
    const ok = u.runInteractive(run_cmd) catch false;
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
    _ = project;
}
