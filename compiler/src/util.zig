//! Process-wide helpers. yumc is a short-lived CLI, so everything is
//! allocated from one arena that is freed when the process exits.
const std = @import("std");

pub var gpa: std.mem.Allocator = undefined;
pub var io: std.Io = undefined;
pub var color: bool = true;

pub const Str = std.ArrayList(u8);

pub fn oom() noreturn {
    @panic("out of memory");
}

pub fn fmt(comptime f: []const u8, args: anytype) []u8 {
    return std.fmt.allocPrint(gpa, f, args) catch oom();
}

pub fn dupe(s: []const u8) []u8 {
    return gpa.dupe(u8, s) catch oom();
}

pub fn put(s: *Str, text: []const u8) void {
    s.appendSlice(gpa, text) catch oom();
}

pub fn putf(s: *Str, comptime f: []const u8, args: anytype) void {
    s.print(gpa, f, args) catch oom();
}

pub fn append(comptime T: type, list: *std.ArrayList(T), item: T) void {
    list.append(gpa, item) catch oom();
}

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

pub fn trimRight(s: []const u8) []const u8 {
    return std.mem.trimEnd(u8, s, " \t\r\n");
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn startsWith(s: []const u8, prefix: []const u8) bool {
    return std.mem.startsWith(u8, s, prefix);
}

pub fn endsWith(s: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, s, suffix);
}

pub fn isIdentStart(ch: u8) bool {
    return std.ascii.isAlphabetic(ch) or ch == '_';
}

pub fn isIdentChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// True if `s` starts with the keyword `word` followed by a non-identifier character.
pub fn startsWithWord(s: []const u8, word: []const u8) bool {
    if (!startsWith(s, word)) return false;
    return s.len == word.len or !isIdentChar(s[word.len]);
}

pub fn isIdent(s: []const u8) bool {
    if (s.len == 0 or !isIdentStart(s[0])) return false;
    for (s) |ch| if (!isIdentChar(ch)) return false;
    return true;
}

/// Split on '\n' and drop a trailing '\r' from each line.
pub fn splitLines(s: []const u8) [][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |line| {
        append([]const u8, &list, std.mem.trimEnd(u8, line, "\r"));
    }
    return list.toOwnedSlice(gpa) catch oom();
}

/// First 16 hex characters of the SHA-256 of `s`.
pub fn hash(s: []const u8) []u8 {
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(s, &out, .{});
    const hex = std.fmt.bytesToHex(out, .lower);
    return dupe(hex[0..16]);
}

// ---- files ------------------------------------------------------------------

pub fn readFile(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20));
}

pub fn readFileOrNull(path: []const u8) ?[]u8 {
    return readFile(path) catch null;
}

pub fn writeFile(path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| try mkdirp(dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

pub fn mkdirp(path: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, path);
}

pub fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

// ---- processes --------------------------------------------------------------

pub const RunResult = struct {
    ok: bool,
    stdout: []u8,
    stderr: []u8,
};

/// The process environment, for finding a shell (set by main).
pub var environ: ?*const std.process.Environ.Map = null;

/// The shell found by `shell()`, once looked for.
var found_shell: ?[]const u8 = null;

/// Whether `path` names a file that exists, as a whole path of the machine.
fn existsAbs(path: []const u8) bool {
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return false;
    return true;
}

/// The whole path of the program `name` on PATH, or null. Nothing is started
/// (starting a program just to see that it exists costs a noticeable part of
/// a second on some machines). Null too when the environment is not known.
pub fn onPath(name: []const u8) ?[]const u8 {
    const path = (environ orelse return null).get("PATH") orelse return null;
    const exts: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{ ".exe", ".cmd", ".bat", "" } else &.{""};
    var dirs = std.mem.tokenizeScalar(u8, path, std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        for (exts) |ext| {
            const full = fmt("{s}{c}{s}{s}", .{ dir, std.fs.path.sep, name, ext });
            if (existsAbs(full)) return full;
        }
    }
    return null;
}

/// The `sh` that build and run commands go through. Elsewhere it is `sh` on
/// PATH. On Windows a terminal such as PowerShell often has none on PATH, so
/// yumc also looks where Git for Windows puts one. Error.NoShell when there
/// is none at all (the caller explains what to do).
pub fn shell() ![]const u8 {
    if (found_shell) |s| return s;
    if (@import("builtin").os.tag != .windows) {
        found_shell = "sh";
        return "sh";
    }
    // on PATH already (Git Bash, MSYS2, WSL-style setups)
    if (onPath("sh") != null) {
        found_shell = "sh";
        return "sh";
    }
    var candidates: std.ArrayList([]const u8) = .empty;
    // next to `git` on PATH: <git>\cmd\git.exe has <git>\bin\sh.exe
    if (onPath("git")) |git| if (std.fs.path.dirname(git)) |git_dir| {
        var dir = git_dir;
        // ...\Git\cmd or ...\Git\mingw64\bin or ...\Git\ucrt64\bin: go up to ...\Git
        while (std.fs.path.dirname(dir)) |up| {
            if (std.ascii.eqlIgnoreCase(std.fs.path.basename(dir), "git")) break;
            dir = up;
        }
        append([]const u8, &candidates, fmt("{s}\\bin\\sh.exe", .{dir}));
        append([]const u8, &candidates, fmt("{s}\\usr\\bin\\sh.exe", .{dir}));
    };
    if (environ) |env| {
        for ([_][]const u8{ "ProgramFiles", "ProgramW6432", "ProgramFiles(x86)" }) |key| if (env.get(key)) |pf| {
            append([]const u8, &candidates, fmt("{s}\\Git\\bin\\sh.exe", .{pf}));
        };
        if (env.get("LOCALAPPDATA")) |la| append([]const u8, &candidates, fmt("{s}\\Programs\\Git\\bin\\sh.exe", .{la}));
    }
    append([]const u8, &candidates, "C:\\msys64\\usr\\bin\\sh.exe");
    for (candidates.items) |c| if (existsAbs(c)) {
        found_shell = c;
        return c;
    };
    return error.NoShell;
}

/// What to say when a command can't be started, or null to show the error as it is.
pub fn shellHelp(e: anyerror) ?[]const u8 {
    if (e != error.NoShell and e != error.FileNotFound) return null;
    return if (@import("builtin").os.tag == .windows)
        "yumc runs build and run commands through `sh`, and found none: not on PATH, and not where Git for Windows puts it. " ++
            "Install Git for Windows (https://git-scm.com/download/win), or add the folder holding sh.exe to PATH (for Git: C:\\Program Files\\Git\\bin)."
    else
        "yumc runs build and run commands through `sh`, and it isn't on PATH.";
}

/// Run a command line through the shell, collecting its output.
pub fn runShell(cmd: []const u8) !RunResult {
    return run(&.{ try shell(), "-c", cmd });
}

pub fn run(argv: []const []const u8) !RunResult {
    const r = try std.process.run(gpa, io, .{ .argv = argv });
    const ok = switch (r.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .ok = ok, .stdout = r.stdout, .stderr = r.stderr };
}

/// Run a command line through `sh -c`, letting the child use our terminal.
pub fn runInteractive(cmd: []const u8) !bool {
    var child = try std.process.spawn(io, .{ .argv = &.{ try shell(), "-c", cmd } });
    const term = try child.wait(io);
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

// ---- terminal colours -------------------------------------------------------

fn paint(comptime code: []const u8, s: []const u8) []const u8 {
    if (!color) return s;
    return fmt("\x1b[" ++ code ++ "m{s}\x1b[0m", .{s});
}
pub fn red(s: []const u8) []const u8 {
    return paint("31;1", s);
}
pub fn yellow(s: []const u8) []const u8 {
    return paint("33;1", s);
}
pub fn green(s: []const u8) []const u8 {
    return paint("32", s);
}
pub fn cyan(s: []const u8) []const u8 {
    return paint("36", s);
}
pub fn dim(s: []const u8) []const u8 {
    return paint("2", s);
}

pub fn print(comptime f: []const u8, args: anytype) void {
    // std.debug.print takes the lock std.Progress draws under, so a progress
    // line on screen is wiped before this text and drawn again below it
    std.debug.print(f, args);
}

// ---- progress while yumc waits ------------------------------------------------------

/// The root of the progress tree (std.Progress), started by main. `.none` when
/// stderr isn't a terminal: then nothing is drawn and a log stays clean.
pub var progress: std.Progress.Node = .none;

/// Something that takes a while: a build, the laws, an AI call. While it runs
/// it is a line of the progress tree. A child process given its node (see
/// `runIn`) adds its own lines under it: `zig build` shows its steps and how
/// many of them are done, as it does on its own.
pub const Task = struct {
    node: std.Progress.Node,
    start: std.Io.Timestamp,

    pub fn begin(label: []const u8) Task {
        return .{ .node = progress.start(label, 0), .start = std.Io.Timestamp.now(io, .awake) };
    }

    /// Take the line away, and say how long it took when that was long
    /// enough to be worth knowing.
    pub fn end(t: Task) void {
        t.node.end();
        const ms = t.start.untilNow(io, .awake).toMilliseconds();
        if (ms < 2000) return;
        const s: u64 = @intCast(@divTrunc(ms, 1000));
        const text = if (s < 60) fmt("  took {d}.{d}s", .{ s, @as(u64, @intCast(@divTrunc(@mod(ms, 1000), 100))) }) else fmt("  took {d}m{d:0>2}s", .{ s / 60, s % 60 });
        print("{s}\n", .{dim(text)});
    }
};

/// `run`, with the child's progress shown under `task`.
pub fn runIn(task: Task, argv: []const []const u8) !RunResult {
    const r = try std.process.run(gpa, io, .{ .argv = argv, .progress_node = task.node });
    return .{ .ok = r.term == .exited and r.term.exited == 0, .stdout = r.stdout, .stderr = r.stderr };
}

/// `runShell`, with the child's progress shown under `task`.
pub fn runShellIn(task: Task, cmd: []const u8) !RunResult {
    return runIn(task, &.{ try shell(), "-c", cmd });
}
