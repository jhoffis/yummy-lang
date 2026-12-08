//! `.yumconfig` reader (SPEC.md section 9).
const std = @import("std");
const u = @import("util.zig");

pub const Backend = enum { claude_cli, api };

pub const Config = struct {
    target: []const u8 = "zig",
    main: ?[]const u8 = null,
    out: []const u8 = "gen",
    deps: [][]const u8 = &.{},
    backend: Backend = .claude_cli,
    model: []const u8 = "claude-opus-5-5",
    effort: []const u8 = "medium",
    /// Cheap model that decides whether reworded prose needs regenerating ("off" = always regenerate).
    triage: []const u8 = "claude-haiku-5-5",
    /// Before paying for generation, ask the triage model for contradictions: stop | warn | off.
    contradictions: []const u8 = "stop",
    max_repairs: u32 = 3,
    filler: [][]const u8 = &.{},
    /// Extra words the spelling check (W110) accepts.
    words: [][]const u8 = &.{},
    build: ?[]const u8 = null,
    run: ?[]const u8 = null,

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
        return null;
    }

    pub fn runCmd(c: Config) ?[]const u8 {
        if (c.run) |r| return r;
        if (u.eql(c.target, "zig")) return "zig build run";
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
        } else if (u.eql(key, "triage")) {
            cfg.triage = val;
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
