//! Crash reports in Yum terms: when a program built for the zig target stops
//! with a panic or an error, `yumc run` shows where that is in the Yum source
//! instead of a stack trace through the generated code.
//!
//! The emitter tags the first line of every compiled statement with its Yum
//! line (`// L12`), and holes carry theirs (`// yum:hole L74 ...`). The
//! program's stderr goes through `Filter`, which rewrites the frames that
//! point into the generated file and drops the ones inside Zig's own library.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const emit = @import("emit.zig");

/// Yum line of every line of the generated file (index 0 = line 1); 0 = unknown.
pub fn lineMap(generated: []const u8) []const u32 {
    const lines = u.splitLines(generated);
    const map = u.gpa.alloc(u32, lines.len) catch u.oom();
    var cur: u32 = 0;
    // a hole's line holds for all of its code; the compiled children inside it have their own
    var stack: std.ArrayList(u32) = .empty;
    for (lines, 0..) |line, i| {
        const t = u.trim(line);
        if (u.startsWith(t, "// yum:begin ")) {
            cur = 0;
            stack.clearRetainingCapacity();
        } else if (u.startsWith(t, "// yum:hole L")) {
            u.append(u32, &stack, cur);
            cur = number(t["// yum:hole L".len..]);
        } else if (u.eql(t, "// yum:children")) {
            u.append(u32, &stack, cur);
        } else if (u.eql(t, "// yum:end children") or u.eql(t, "// yum:end hole")) {
            if (stack.pop()) |before| cur = before;
        } else if (u.startsWith(t, "// yum:L")) {
            cur = number(t["// yum:L".len..]);
        } else {
            const tag = emit.markOf(line);
            if (tag != 0) cur = tag;
        }
        map[i] = cur;
    }
    return map;
}

fn number(text: []const u8) u32 {
    var k: usize = 0;
    while (k < text.len and std.ascii.isDigit(text[k])) k += 1;
    return std.fmt.parseInt(u32, text[0..k], 10) catch 0;
}

pub const Filter = struct {
    /// `gen/main.zig:`: what a frame in the generated code holds.
    needle: []const u8,
    map: []const u32,
    main_path: []const u8,
    out: u.Str = .empty,
    /// Lines after a frame that show its source: dropped.
    excerpt: u8 = 0,
    last: []const u8 = "",
    crashed: bool = false,
    /// For the crash report (`save`): what stopped the program, and where.
    message: []const u8 = "",
    frames: std.ArrayList([]const u8) = .empty,
    /// The last lines of stderr as the program wrote them.
    raw: std.ArrayList([]const u8) = .empty,

    /// One whole line of the program's stderr (without its line break).
    pub fn feed(f: *Filter, line: []const u8) void {
        if (f.raw.items.len >= 60) _ = f.raw.orderedRemove(0);
        u.append([]const u8, &f.raw, u.dupe(line));
        const frame = std.mem.indexOf(u8, line, ": 0x") != null and std.mem.indexOf(u8, line, " in ") != null;
        if (u.eql(u.trim(line), "aborting due to recursive panic")) return; // noise from the Zig runtime
        if (!frame) {
            if (f.excerpt > 0) {
                f.excerpt -= 1;
                return;
            }
            if (std.mem.indexOf(u8, line, " panic: ")) |at| if (u.startsWith(line, "thread ")) {
                f.crashed = true;
                f.last = "";
                if (f.message.len == 0) f.message = u.dupe(line[at + " panic: ".len ..]);
                u.putf(&f.out, "{s} {s}\n", .{ u.red("the program stopped:"), line[at + " panic: ".len ..] });
                return;
            };
            if (u.startsWith(line, "error: ")) {
                f.crashed = true;
                f.last = "";
                if (f.message.len == 0) f.message = u.dupe(line);
            }
            u.putf(&f.out, "{s}\n", .{line});
            return;
        }
        f.excerpt = 2;
        const at = std.mem.indexOf(u8, line, f.needle) orelse return; // Zig's own library, or a C file
        const n = number(line[at + f.needle.len ..]);
        const in = std.mem.lastIndexOf(u8, line, " in ").?;
        var name = line[in + 4 ..];
        if (std.mem.indexOf(u8, name, " (")) |p| name = name[0..p];
        // generic helpers show up as `yum_fs.read_file` or `test.law ...`
        const yum_line = if (n >= 1 and n <= f.map.len) f.map[n - 1] else 0;
        const shown = if (yum_line == 0)
            u.fmt("    in {s}  ({s}{d}, code yumc wrote itself)", .{ name, f.needle, n })
        else
            u.fmt("    at {s}  (fn {s})", .{ f.where(yum_line), name });
        if (u.eql(shown, f.last)) return;
        f.last = shown;
        u.putf(&f.out, "{s}\n", .{shown});
        if (f.crashed and f.frames.items.len < 8)
            u.append([]const u8, &f.frames, if (yum_line == 0) u.fmt("? {s}", .{name}) else u.fmt("{s} {s}", .{ f.where(yum_line), name }));
    }

    /// The crash as a report for `yumc fix` (fix.zig reads it back).
    pub fn report(f: *Filter, target: []const u8, program: []const u8, generated: []const u8) []const u8 {
        var s: u.Str = .empty;
        u.putf(&s, "yumc crash report\ntime: {d}\ntarget: {s}\nprogram: {s}\ngen: {s}\nmessage: {s}\n", .{ nowSeconds(), target, program, u.hash(generated), f.message });
        for (f.frames.items) |fr| u.putf(&s, "at: {s}\n", .{fr});
        u.put(&s, "trace:\n");
        for (f.raw.items) |l| u.putf(&s, "  {s}\n", .{l});
        u.put(&s, "end\n");
        return s.items;
    }

    fn where(f: *Filter, line: u32) []const u8 {
        if (ast.sourceOf(line)) |s| return u.fmt("{s}:{d}", .{ s.path, line - s.base });
        return u.fmt("{s}:{d}", .{ f.main_path, line });
    }

    /// What `feed` has produced since the last call.
    pub fn take(f: *Filter) []const u8 {
        const s = f.out.items;
        f.out = .empty;
        return s;
    }
};

/// Run `cmd` through `sh -c` with our terminal, its stderr filtered.
pub fn run(cmd: []const u8, generated_path: []const u8, main_path: []const u8) !bool {
    const text = u.readFileOrNull(generated_path) orelse return u.runInteractive(cmd);
    var filter: Filter = .{ .needle = u.fmt("{s}:", .{generated_path}), .map = lineMap(text), .main_path = main_path };
    var child = try std.process.spawn(u.io, .{ .argv = &.{ try u.shell(), "-c", cmd }, .stderr = .pipe });
    const errs = child.stderr.?;
    const sink = std.Io.File.stderr();
    var pending: u.Str = .empty;
    // a line that was shown before it ended (a prompt, say): its rest follows as it is
    var raw_tail = false;
    var buf: [4096]u8 = undefined;
    while (true) {
        var bufs = [_][]u8{&buf};
        const got = errs.readStreaming(u.io, &bufs) catch break;
        if (got == 0) break;
        var rest: []const u8 = buf[0..got];
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            if (raw_tail) {
                sink.writeStreamingAll(u.io, rest[0 .. nl + 1]) catch {};
                raw_tail = false;
            } else {
                u.put(&pending, rest[0..nl]);
                filter.feed(pending.items);
                pending = .empty;
                sink.writeStreamingAll(u.io, filter.take()) catch {};
            }
            rest = rest[nl + 1 ..];
        }
        if (rest.len == 0) continue;
        // no line break yet: a trace line always comes whole, so this is the program's own text
        if (raw_tail or (pending.items.len == 0 and got < buf.len and !filter.crashed)) {
            sink.writeStreamingAll(u.io, rest) catch {};
            raw_tail = true;
        } else u.put(&pending, rest);
    }
    if (pending.items.len > 0) {
        filter.feed(pending.items);
        sink.writeStreamingAll(u.io, filter.take()) catch {};
    }
    const term = try child.wait(u.io);
    const ok = switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok and filter.crashed) {
        if (save(filter.report("zig", cmd, text))) |p| u.print("{s} saved in {s}: `yumc fix` asks the AI to fix it\n", .{ u.cyan("yumc:"), p });
    }
    return ok;
}

/// Where crash reports are kept until `yumc fix` deals with them.
pub const errors_dir = ".yumc-errors";

pub fn nowSeconds() i64 {
    const ns = std.Io.Timestamp.now(u.io, .real).nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_s));
}

/// Write a report into `errors_dir`; its path, or null if it can't be written.
pub fn save(text: []const u8) ?[]const u8 {
    const ns = std.Io.Timestamp.now(u.io, .real).nanoseconds;
    const path = u.fmt("{s}/crash-{d}-{d}.txt", .{ errors_dir, @divTrunc(ns, std.time.ns_per_s), @mod(ns, std.time.ns_per_s) });
    u.writeFile(path, text) catch return null;
    return path;
}

test "a panic trace is shown as Yum lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const T = std.testing;
    const generated =
        \\// yum:begin fn pick
        \\// yum:compiled
        \\// yum:L1
        \\fn pick(xs: std.ArrayList(i64), i: i64) i64 {
        \\    return xs.items[@intCast(i)]; // L2
        \\}
        \\// yum:end fn pick
        \\// yum:begin fn main
        \\// yum:compiled
        \\// yum:L5
        \\pub fn main() void {
        \\    const xs = make(); // L6
        \\    // yum:hole L7 show the seventh item
        \\    std.debug.print("{d}\n", .{pick(xs, 7)});
        \\    // yum:end hole
        \\}
        \\// yum:end fn main
    ;
    const map = lineMap(generated);
    try T.expectEqual(@as(u32, 2), map[4]);
    try T.expectEqual(@as(u32, 7), map[13]);
    try T.expectEqual(@as(u32, 6), map[15]); // after the hole: back to the statement before it
    var f: Filter = .{ .needle = "gen/main.zig:", .map = map, .main_path = "t.yum" };
    f.feed("thread 4242 panic: index out of bounds: index 7, len 3");
    f.feed("/home/x/gen/main.zig:5:20: 0x1038a2 in pick (main.zig)");
    f.feed("    return xs.items[@intCast(i)]; // L2");
    f.feed("                   ^");
    f.feed("/home/x/gen/main.zig:14:36: 0x1039b1 in main (main.zig)");
    f.feed("    std.debug.print(\"{d}\\n\", .{pick(xs, 7)});");
    f.feed("                                   ^");
    f.feed("/usr/lib/zig/std/start.zig:627:22: 0x103a00 in posixCallMainAndExit (std.zig)");
    f.feed("    root.main();");
    f.feed("             ^");
    const out = f.take();
    try T.expect(std.mem.indexOf(u8, out, "index out of bounds: index 7, len 3") != null);
    try T.expect(std.mem.indexOf(u8, out, "    at t.yum:2  (fn pick)\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "    at t.yum:7  (fn main)\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "posixCallMainAndExit") == null);
    try T.expect(std.mem.indexOf(u8, out, "xs.items") == null);
}

/// The generated C with `#line` directives, so that a debugger steps through
/// the Yum source: a compiled statement is at its own line, the code of a `|`
/// hole at the line of its prose. The rest (yumc's runtime) stays in `gen_path`.
pub fn debugSource(generated: []const u8, gen_path: []const u8, main_path: []const u8) []const u8 {
    const map = lineMap(generated);
    var out: u.Str = .empty;
    var mapped = false;
    var prev: []const u8 = "";
    for (u.splitLines(generated), 0..) |line, i| {
        const t = u.trim(line);
        // never inside a macro that runs over several lines
        const free = !(prev.len > 0 and prev[prev.len - 1] == '\\');
        const yum = if (i < map.len) map[i] else 0;
        const code = t.len > 0 and !u.startsWith(t, "//");
        if (free and code) {
            if (yum != 0) {
                const src = ast.sourceOf(yum);
                u.putf(&out, "#line {d} \"{s}\"\n", .{ if (src) |s| yum - s.base else yum, if (src) |s| s.path else main_path });
                mapped = true;
            } else if (mapped) {
                u.putf(&out, "#line {d} \"{s}\"\n", .{ i + 1, gen_path });
                mapped = false;
            }
        }
        u.putf(&out, "{s}\n", .{line});
        prev = u.trimRight(line);
    }
    return out.items;
}

test "debug source maps statements to Yum lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    ast.sources = &.{};
    const generated =
        \\#include <stdio.h>
        \\// yum:begin fn main
        \\int main(void) {
        \\    int64_t n = 1; // L3
        \\    // yum:hole L4 say it
        \\    puts("it");
        \\    // yum:end hole
        \\}
        \\// yum:end fn main
        \\// yum:begin laws
        \\static void laws(void) {}
    ;
    const out = debugSource(generated, "gen/main.c", "t.yum");
    const T = std.testing;
    try T.expect(std.mem.indexOf(u8, out, "#line 3 \"t.yum\"\n    int64_t n = 1; // L3\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "#line 4 \"t.yum\"\n    puts(\"it\");\n") != null);
    try T.expect(std.mem.indexOf(u8, out, "#line 11 \"gen/main.c\"\nstatic void laws") != null);
    try T.expect(u.startsWith(out, "#include <stdio.h>\n"));
}
