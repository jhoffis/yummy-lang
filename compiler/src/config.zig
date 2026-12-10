//! `.yumconfig` reader (SPEC.md section 9).
const std = @import("std");
const u = @import("util.zig");

pub const Backend = enum { claude_cli, api };

pub const Config = struct {
    target: []const u8 = "zig",
    main: ?[]const u8 = null,
    out: []const u8 = "gen",
    deps: [][]const u8 = &.{},
    /// `exe`: a program with a `main`. `lib`: a static library with a C header (SPEC.md 9.1).
    kind: Kind = .exe,
    /// Put before every exported C name in a library (`prefix = yum_`).
    prefix: []const u8 = "",
    /// Your own C headers, for `extern` declarations and prose (`c_headers = board.h`).
    c_headers: [][]const u8 = &.{},
    /// Folders the C headers are looked up in.
    c_include: [][]const u8 = &.{},
    /// C files compiled into the program.
    c_sources: [][]const u8 = &.{},
    /// `NAME` or `NAME=value` for the C code.
    c_defines: [][]const u8 = &.{},
    /// The C compiler for `target = c` (default `cc`), e.g. `zig cc` or `clang`.
    cc: []const u8 = "",
    backend: Backend = .claude_cli,
    model: []const u8 = "claude-sonnet-5-5",
    effort: []const u8 = "medium",
    /// Effort of the first attempt at a prose hole; repairs use `effort` ("off" = always `effort`).
    first_effort: []const u8 = "low",
    /// Cheap model that decides whether reworded prose needs regenerating ("off" = always regenerate).
    triage: []const u8 = "claude-haiku-5-5",
    /// Cheap model that fills the simple prose holes ("off" = the main model fills every hole).
    simple: []const u8 = "claude-haiku-5-5",
    /// Before paying for generation, ask the triage model for contradictions: stop | warn | off.
    contradictions: []const u8 = "stop",
    max_repairs: u32 = 3,
    /// How many calls away from a function with holes the prompt still shows context
    /// (signatures going down, call sites going up). 0 = names only.
    context: u32 = 1,
    filler: [][]const u8 = &.{},
    /// Extra words the spelling check (W110) accepts.
    words: [][]const u8 = &.{},
    build: ?[]const u8 = null,
    run: ?[]const u8 = null,

    pub const Kind = enum { exe, lib };

    /// File extension of the generated code.
    pub fn ext(c: Config) []const u8 {
        const table = .{
            .{ "zig", "zig" },  .{ "c", "c" },    .{ "cpp", "cpp" }, .{ "rust", "rs" },
            .{ "go", "go" },    .{ "js", "js" },  .{ "ts", "ts" },   .{ "odin", "odin" },
            .{ "java", "java" }, .{ "swift", "swift" }, .{ "lua", "lua" },
        };
        inline for (table) |row| if (u.eql(c.target, row[0])) return row[1];
        return c.target;
    }

    /// Line-comment prefix in the target language, used for yum markers.
    pub fn comment(c: Config) []const u8 {
        const hash_langs = [_][]const u8{ "ruby", "sh", "bash", "nim", "elixir", "julia", "r", "perl" };
        for (hash_langs) |l| if (u.eql(c.target, l)) return "#";
        if (u.eql(c.target, "lua") or u.eql(c.target, "haskell") or u.eql(c.target, "sql")) return "--";
        return "//";
    }

    pub fn outFile(c: Config) []const u8 {
        return u.fmt("{s}/main.{s}", .{ c.out, c.ext() });
    }

    pub fn buildCmd(c: Config) ?[]const u8 {
        if (c.build) |b| return b;
        if (u.eql(c.target, "zig")) return "zig build";
        const src = c.outFile();
        const exe = u.fmt("{s}/main", .{c.out});
        if (u.eql(c.target, "c")) return u.fmt("cc {s} -o {s}", .{ src, exe });
        if (u.eql(c.target, "cpp")) return u.fmt("c++ {s} -o {s}", .{ src, exe });
        if (u.eql(c.target, "rust")) return u.fmt("rustc {s} -o {s}", .{ src, exe });
        if (u.eql(c.target, "go")) return u.fmt("go build -o {s} {s}", .{ exe, src });
        return null;
    }

    pub fn runCmd(c: Config) ?[]const u8 {
        if (c.run) |r| return r;
        if (u.eql(c.target, "zig")) return "zig build run";
        for ([_][]const u8{ "c", "cpp", "rust", "go" }) |t| {
            if (u.eql(c.target, t)) return u.fmt("./{s}/main", .{c.out});
        }
        return null;
    }
};

fn splitList(s: []const u8) [][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |part| {
        const t = u.trim(part);
        if (t.len > 0) u.append([]const u8, &list, t);
    }
    return list.toOwnedSlice(u.gpa) catch u.oom();
}

/// Read `.yumconfig` from the current directory. A missing file means defaults.
pub fn load(path: []const u8) !Config {
    var cfg: Config = .{};
    const text = u.readFileOrNull(path) orelse return cfg;
    for (u.splitLines(text), 1..) |raw, n| {
        const line = u.trim(if (std.mem.indexOfScalar(u8, raw, '#')) |h| raw[0..h] else raw);
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            u.print("{s}:{d}: expected `key = value`\n", .{ path, n });
            return error.BadConfig;
        };
        const key = u.trim(line[0..eq]);
        const val = u.trim(line[eq + 1 ..]);
        if (u.eql(key, "target")) {
            cfg.target = val;
        } else if (u.eql(key, "main")) {
            cfg.main = val;
        } else if (u.eql(key, "out")) {
            cfg.out = val;
        } else if (u.eql(key, "deps")) {
            cfg.deps = splitList(val);
        } else if (u.eql(key, "kind")) {
            if (u.eql(val, "exe")) {
                cfg.kind = .exe;
            } else if (u.eql(val, "lib")) {
                cfg.kind = .lib;
            } else {
                u.print("{s}:{d}: kind must be `exe` or `lib`\n", .{ path, n });
                return error.BadConfig;
            }
        } else if (u.eql(key, "prefix")) {
            cfg.prefix = val;
        } else if (u.eql(key, "c_headers")) {
            cfg.c_headers = splitList(val);
        } else if (u.eql(key, "c_include")) {
            cfg.c_include = splitList(val);
        } else if (u.eql(key, "c_sources")) {
            cfg.c_sources = splitList(val);
        } else if (u.eql(key, "cc")) {
            cfg.cc = val;
        } else if (u.eql(key, "c_defines")) {
            cfg.c_defines = splitList(val);
        } else if (u.eql(key, "backend")) {
            if (u.eql(val, "claude-cli")) {
                cfg.backend = .claude_cli;
            } else if (u.eql(val, "api")) {
                cfg.backend = .api;
            } else {
                u.print("{s}:{d}: backend must be `claude-cli` or `api`\n", .{ path, n });
                return error.BadConfig;
            }
        } else if (u.eql(key, "model")) {
            cfg.model = val;
        } else if (u.eql(key, "effort")) {
            cfg.effort = val;
        } else if (u.eql(key, "first_effort")) {
            cfg.first_effort = val;
        } else if (u.eql(key, "triage")) {
            cfg.triage = val;
        } else if (u.eql(key, "simple")) {
            cfg.simple = val;
        } else if (u.eql(key, "contradictions")) {
            if (!u.eql(val, "stop") and !u.eql(val, "warn") and !u.eql(val, "off")) {
                u.print("{s}:{d}: contradictions must be stop, warn or off\n", .{ path, n });
                return error.BadConfig;
            }
            cfg.contradictions = val;
        } else if (u.eql(key, "max_repairs")) {
            cfg.max_repairs = std.fmt.parseInt(u32, val, 10) catch {
                u.print("{s}:{d}: max_repairs must be a number\n", .{ path, n });
                return error.BadConfig;
            };
        } else if (u.eql(key, "context")) {
            cfg.context = std.fmt.parseInt(u32, val, 10) catch {
                u.print("{s}:{d}: context must be a number\n", .{ path, n });
                return error.BadConfig;
            };
        } else if (u.eql(key, "filler")) {
            cfg.filler = splitList(val);
        } else if (u.eql(key, "words")) {
            cfg.words = splitList(val);
        } else if (u.eql(key, "build")) {
            cfg.build = val;
        } else if (u.eql(key, "run")) {
            cfg.run = val;
        } else {
            u.print("{s}:{d}: warning: unknown key `{s}`\n", .{ path, n, key });
        }
    }
    return cfg;
}
