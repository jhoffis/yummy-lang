//! The build tool of the target language (SPEC.md 9.2).
//!
//! Before a build, yumc looks for the tool that the target needs (`zig`,
//! `rustc`, a C compiler, ...). When it is missing, yumc doesn't fail in the
//! middle of the build: it asks what to do, with the tools it did find as
//! choices:
//!
//!   yumc: can't find `zig`, which builds the target `zig`. What now?
//!     1) use rust instead (rustc found)
//!     2) use c instead (gcc found)
//!     3) install zig (winget install -e --id zig.zig)
//!     4) another language
//!     5) stop
//!
//! Without a terminal to ask in (CI, a pipe) the same choices are printed as
//! an error.
const std = @import("std");
const builtin = @import("builtin");
const u = @import("util.zig");
const Config = @import("config.zig").Config;

const Tool = struct {
    target: []const u8,
    /// Programs that can build the target, the default one first.
    exes: []const []const u8,
    /// Argument that makes the program print its version and exit.
    probe: []const u8 = "--version",
    winget: ?[]const u8 = null,
    brew: ?[]const u8 = null,
    url: []const u8,
};

const tools = [_]Tool{
    .{ .target = "zig", .exes = &.{"zig"}, .probe = "version", .winget = "zig.zig", .brew = "zig", .url = "https://ziglang.org/download/" },
    .{ .target = "rust", .exes = &.{"rustc"}, .winget = "Rustlang.Rustup", .brew = "rust", .url = "https://rustup.rs" },
    .{ .target = "c", .exes = &.{ "cc", "gcc", "clang" }, .winget = "LLVM.LLVM", .brew = "llvm", .url = "https://clang.llvm.org/get_started.html" },
    .{ .target = "cpp", .exes = &.{ "c++", "g++", "clang++" }, .winget = "LLVM.LLVM", .brew = "llvm", .url = "https://clang.llvm.org/get_started.html" },
    .{ .target = "go", .exes = &.{"go"}, .probe = "version", .winget = "GoLang.Go", .brew = "go", .url = "https://go.dev/dl/" },
};

fn findTool(target: []const u8) ?Tool {
    for (tools) |t| if (u.eql(t.target, target)) return t;
    return null;
}

/// The first program of `t` that is on this machine: looked up on PATH, and
/// only started (to print its version) when the environment is not known.
fn probe(t: Tool) ?[]const u8 {
    for (t.exes) |exe| {
        if (u.onPath(exe) != null) return exe;
        if (u.environ != null) continue;
        const r = u.run(&.{ exe, t.probe }) catch continue;
        if (r.ok) return exe;
    }
    return null;
}

/// The command that installs `t` here, if yumc knows one.
fn installCmd(t: Tool) ?[]const u8 {
    return switch (builtin.os.tag) {
        .windows => if (t.winget) |id| u.fmt("winget install -e --id {s}", .{id}) else null,
        .macos => if (t.brew) |f| u.fmt("brew install {s}", .{f}) else null,
        else => null,
    };
}

/// One line typed by the user, or null when there is nothing to read.
fn readLine() ?[]const u8 {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        var one: [1]u8 = undefined;
        var bufs = [_][]u8{&one};
        const got = std.Io.File.stdin().readStreaming(u.io, &bufs) catch break;
        if (got == 0) break;
        if (one[0] == '\n') return u.dupe(u.trim(buf[0..n]));
        buf[n] = one[0];
        n += 1;
    }
    return if (n > 0) u.dupe(u.trim(buf[0..n])) else null;
}

fn isInteractive() bool {
    return std.Io.File.stdin().isTty(u.io) catch false;
}

/// The build command when the compiler found is not the default one (gcc for cc).
fn buildWith(cfg: *Config, tool: Tool, exe: []const u8) void {
    // yumc runs the C compiler itself (include paths, law tests): only its name changes
    if (u.eql(tool.target, "c")) {
        if (cfg.cc.len == 0 and !u.eql(exe, tool.exes[0])) cfg.cc = exe;
        return;
    }
    if (!u.eql(exe, tool.exes[0])) cfg.build = u.fmt("{s} {s} -o {s}/main", .{ exe, cfg.outFile(), cfg.out });
}

/// Switch `cfg` to `target`, built with `exe` if one was found.
fn useTarget(cfg: *Config, target: []const u8, exe: ?[]const u8) void {
    cfg.target = target;
    cfg.build = null;
    cfg.run = null;
    if (exe) |e| if (findTool(target)) |t| buildWith(cfg, t, e);
}

/// Write `target = ...` into .yumconfig, keeping everything else.
fn saveTarget(target: []const u8) void {
    const path = ".yumconfig";
    var out: u.Str = .empty;
    var done = false;
    if (u.readFileOrNull(path)) |text| {
        for (u.splitLines(u.trimRight(text))) |line| {
            const eq = std.mem.indexOfScalar(u8, line, '=');
            if (!done and eq != null and u.eql(u.trim(line[0..eq.?]), "target")) {
                u.putf(&out, "target = {s}\n", .{target});
                done = true;
            } else u.putf(&out, "{s}\n", .{line});
        }
    }
    if (!done) u.putf(&out, "target = {s}\n", .{target});
    u.writeFile(path, out.items) catch {
        u.print("{s} could not write {s}\n", .{ u.yellow("warning:"), path });
        return;
    };
    u.print("{s} saved `target = {s}` in {s}\n", .{ u.cyan("yumc:"), target, path });
}

const Found = struct { tool: Tool, exe: []const u8 };

const Choice = union(enum) {
    use: Found,
    install: []const u8,
    other,
    stop,
};

/// Make sure the tool that builds `cfg.target` is there. When it isn't, ask
/// what to do; the answer may change `cfg.target`. False = stop the build.
pub fn ensure(cfg: *Config) bool {
    // a `build = ...` command in .yumconfig is the user's own business
    while (cfg.build == null) {
        const tool = findTool(cfg.target) orelse return true; // no tool yumc knows about
        if (u.eql(cfg.target, "c")) {
            if (cfg.cc.len > 0) return true; // `cc = ...` in .yumconfig
            // no C compiler, but zig is one too
            if (probe(tool) == null) if (findTool("zig")) |z| if (probe(z) != null) {
                cfg.cc = "zig cc";
                u.print("{s} no C compiler found: using `zig cc` (set `cc = ...` in .yumconfig for another)\n", .{u.cyan("yumc:")});
                return true;
            };
        }
        if (probe(tool)) |exe| {
            buildWith(cfg, tool, exe);
            return true;
        }

        var found: std.ArrayList(Found) = .empty;
        for (tools) |t| {
            if (u.eql(t.target, tool.target)) continue;
            if (probe(t)) |exe| u.append(Found, &found, .{ .tool = t, .exe = exe });
        }
        const install = installCmd(tool);

        var choices: std.ArrayList(Choice) = .empty;
        var labels: std.ArrayList([]const u8) = .empty;
        for (found.items) |f| {
            u.append(Choice, &choices, .{ .use = f });
            u.append([]const u8, &labels, u.fmt("use {s} instead ({s} found)", .{ f.tool.target, f.exe }));
        }
        if (install) |cmd| {
            u.append(Choice, &choices, .{ .install = cmd });
            u.append([]const u8, &labels, u.fmt("install {s} ({s})", .{ tool.target, cmd }));
        }
        u.append(Choice, &choices, .other);
        u.append([]const u8, &labels, "another language");
        u.append(Choice, &choices, .stop);
        u.append([]const u8, &labels, "stop");

        if (!isInteractive()) {
            u.print("{s} can't find `{s}`, which builds the target `{s}`. Do one of these:\n", .{ u.red("error:"), tool.exes[0], tool.target });
            for (found.items) |f| u.print("  - set `target = {s}` in .yumconfig ({s} was found)\n", .{ f.tool.target, f.exe });
            if (install) |cmd| u.print("  - install {s}: {s}\n", .{ tool.target, cmd }) else u.print("  - install {s}: {s}\n", .{ tool.target, tool.url });
            u.print("  - set another `target`, with its `build = ...` command, in .yumconfig\n", .{});
            return false;
        }

        u.print("{s} can't find `{s}`, which builds the target `{s}`. What now?\n", .{ u.cyan("yumc:"), tool.exes[0], tool.target });
        for (labels.items, 1..) |l, i| u.print("  {d}) {s}\n", .{ i, l });
        if (install == null) u.print("  {s}\n", .{u.dim(u.fmt("(to install {s} yourself: {s})", .{ tool.target, tool.url }))});
        u.print("choice [1-{d}]: ", .{labels.items.len});
        const answer = readLine() orelse return false;
        const n = std.fmt.parseInt(usize, answer, 10) catch 0;
        if (n < 1 or n > choices.items.len) {
            u.print("{s} `{s}` is not one of the choices\n", .{ u.yellow("yumc:"), answer });
            continue;
        }
        switch (choices.items[n - 1]) {
            .stop => return false,
            .use => |f| {
                useTarget(cfg, f.tool.target, f.exe);
                if (!u.eql(f.tool.target, "zig") and !u.eql(f.tool.target, "c")) {
                    u.print("{s} only the zig and c targets are compiled by yumc itself; for `{s}` the AI writes all of the code, which costs more tokens\n", .{ u.yellow("note:"), f.tool.target });
                }
                u.print("save `target = {s}` in .yumconfig? [y/N]: ", .{f.tool.target});
                const yes = readLine() orelse "";
                if (yes.len > 0 and (yes[0] == 'y' or yes[0] == 'Y')) saveTarget(f.tool.target);
                return true;
            },
            .install => |cmd| {
                u.print("{s} {s}\n", .{ u.cyan("yumc:"), cmd });
                const ok = u.runInteractive(cmd) catch false;
                if (!ok) {
                    u.print("{s} the install did not finish; see {s}\n", .{ u.red("error:"), tool.url });
                    continue;
                }
                if (probe(tool) == null) {
                    u.print("{s} {s} is installed, but this terminal doesn't see it yet: open a new terminal and run yumc again\n", .{ u.cyan("yumc:"), tool.target });
                    return false;
                }
                return true;
            },
            .other => {
                u.print("language (for example rust, c, cpp, go): ", .{});
                const name = readLine() orelse return false;
                if (name.len == 0) continue;
                const lower = std.ascii.allocLowerString(u.gpa, name) catch u.oom();
                useTarget(cfg, lower, null);
                if (findTool(lower) == null and cfg.buildCmd() == null) {
                    u.print("{s} yumc has no build command for `{s}`: it will write {s} and stop there. Set `build = ...` and `run = ...` in .yumconfig to build it.\n", .{ u.yellow("note:"), lower, cfg.outFile() });
                    return true;
                }
                // a known language: the loop checks that its tool is there
            },
        }
    }
    return true;
}
