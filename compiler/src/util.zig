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
    var child = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", cmd } });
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
pub fn bold(s: []const u8) []const u8 {
    return paint("1", s);
}
pub fn dim(s: []const u8) []const u8 {
    return paint("2", s);
}

pub fn print(comptime f: []const u8, args: anytype) void {
    std.debug.print(f, args);
}
