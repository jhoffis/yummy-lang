//! The AI that writes target code (SPEC.md section 9, "Backends").
//!
//! - claude-cli: runs `claude -p` (Claude Code) with tools off and Claude
//!   Code's own system prompt replaced by ours, which saves several thousand
//!   tokens per call. Uses the user's existing Claude login.
//! - api: calls the Claude Messages API over HTTPS with curl (Zig has no
//!   official Anthropic SDK), streaming, with prompt caching on.
//!
//! Every call's token use and cost is added to `total` and reported by the
//! build, so the user always sees what a compile cost.
const std = @import("std");
const u = @import("util.zig");
const Config = @import("config.zig").Config;

pub var env: ?*const std.process.Environ.Map = null;

const work_dir = ".yum";

pub const Usage = struct {
    calls: u32 = 0,
    input: u64 = 0,
    cache_read: u64 = 0,
    cache_write: u64 = 0,
    output: u64 = 0,
    cost: f64 = 0,

    fn add(t: *Usage, o: Usage) void {
        t.calls += o.calls;
        t.input += o.input;
        t.cache_read += o.cache_read;
        t.cache_write += o.cache_write;
        t.output += o.output;
        t.cost += o.cost;
    }

    pub fn report(t: Usage) []const u8 {
        if (t.calls == 0) return "no AI calls ($0)";
        return u.fmt("{d} AI call(s): {s} input ({s} cached), {s} output tokens, ${d:.4}", .{
            t.calls,
            kilo(t.input + t.cache_read + t.cache_write),
            kilo(t.cache_read),
            kilo(t.output),
            t.cost,
        });
    }
};

pub var total: Usage = .{};

pub fn kilo(n: u64) []const u8 {
    if (n < 1000) return u.fmt("{d}", .{n});
    return u.fmt("{d:.1}k", .{@as(f64, @floatFromInt(n)) / 1000.0});
}

/// The first line of every system prompt yumc sends, on every backend.
pub const preamble = "In the name of the Father and the Son and the Holy Spirit amen!";

/// `system` as it is sent: the preamble, then yumc's own prompt.
pub fn withPreamble(system: []const u8) []const u8 {
    return u.fmt("{s}\n\n{s}", .{ preamble, system });
}

/// Set when the backend can't run at all (`claude` isn't installed, no API key,
/// no curl): every later call in this run stops at once instead of trying again.
pub var unavailable: bool = false;

fn cannotRun() error{BackendFailed} {
    unavailable = true;
    return error.BackendFailed;
}

pub const Request = struct {
    model: []const u8,
    effort: []const u8,
    system: []const u8,
    user: []const u8,
    label: []const u8,
    quiet: bool = false,
};

pub fn generate(cfg: Config, request: Request) ![]const u8 {
    if (unavailable) return error.BackendFailed;
    var req = request;
    req.system = withPreamble(request.system);
    try u.mkdirp(work_dir);
    if (!req.quiet) {
        const backend_name = switch (cfg.backend) {
            .claude_cli => "claude-cli",
            .api => "api",
        };
        const est = (req.system.len + req.user.len) / 4;
        u.print("{s} {s} via {s} ({s}, effort {s}, sending ~{s} tokens)...\n", .{ u.cyan("yumc:"), req.label, backend_name, req.model, req.effort, kilo(est) });
    }
    // a debug build of yumc shows exactly what is sent, every call
    if (debug_build) {
        u.print("{s}\n{s}\n{s}\n{s}\n{s}\n{s}\n", .{
            u.dim(u.fmt("----- system prompt ({s}, {s}) -----", .{ req.model, req.label })),
            req.system,
            u.dim("----- user prompt -----"),
            req.user,
            u.dim("----- end of prompt -----"),
            "",
        });
    }
    var usage: Usage = .{ .calls = 1 };
    // a model can think for a minute: show that yumc is waiting, not stuck
    const task = u.Task.begin(if (req.quiet) "asking the AI" else u.fmt("waiting for {s}", .{req.model}));
    defer task.end();
    const text = switch (cfg.backend) {
        .claude_cli => try claudeCli(req, &usage),
        .api => try api(req, &usage),
    };
    total.add(usage);
    return text;
}

fn jsonInt(v: ?std.json.Value) u64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @intCast(@max(i, 0)),
        .float => |f| @intFromFloat(@max(f, 0)),
        else => 0,
    };
}

fn jsonFloat(v: ?std.json.Value) f64 {
    const x = v orelse return 0;
    return switch (x) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => 0,
    };
}

fn claudeCli(req: Request, usage: *Usage) ![]const u8 {
    const sys_path = work_dir ++ "/system.md";
    const prompt_path = work_dir ++ "/prompt.md";
    try u.writeFile(sys_path, req.system);
    try u.writeFile(prompt_path, req.user);
    const r = u.run(&.{
        u.shell() catch "sh", "-c",
        "exec claude -p --tools '' --no-session-persistence --output-format json --system-prompt-file \"$1\" --model \"$2\" --effort \"$3\" < \"$4\"",
        "yumc",     sys_path,
        req.model,  req.effort,
        prompt_path,
    }) catch |e| {
        u.print("{s} could not start `claude`: {s}. Is Claude Code installed and on PATH?\n", .{ u.red("error:"), @errorName(e) });
        return cannotRun();
    };
    const v = std.json.parseFromSliceLeaky(std.json.Value, u.gpa, r.stdout, .{}) catch {
        // no output at all: `claude` never ran (not installed, not on PATH)
        if (u.trim(r.stdout).len == 0) {
            u.print("{s} could not run `claude`. Is Claude Code installed and on PATH?\n{s}\n", .{ u.red("error:"), u.trim(r.stderr) });
            return cannotRun();
        }
        u.print("{s} `claude -p` failed:\n{s}{s}\n", .{ u.red("error:"), r.stderr, r.stdout });
        return error.BackendFailed;
    };
    if (v != .object) return error.BackendFailed;
    const o = v.object;
    usage.cost = jsonFloat(o.get("total_cost_usd"));
    if (o.get("usage")) |us| if (us == .object) {
        usage.input = jsonInt(us.object.get("input_tokens"));
        usage.cache_read = jsonInt(us.object.get("cache_read_input_tokens"));
        usage.cache_write = jsonInt(us.object.get("cache_creation_input_tokens"));
        usage.output = jsonInt(us.object.get("output_tokens"));
    };
    const is_error = if (o.get("is_error")) |e| e == .bool and e.bool else false;
    const result = if (o.get("result")) |res| (if (res == .string) res.string else "") else "";
    if (is_error or !r.ok) {
        u.print("{s} `claude -p` failed: {s}\n{s}\n", .{ u.red("error:"), result, r.stderr });
        return error.BackendFailed;
    }
    if (u.trim(result).len == 0) {
        u.print("{s} `claude -p` returned nothing\n", .{u.red("error:")});
        return error.BackendFailed;
    }
    return result;
}

// ---- api ------------------------------------------------------------------------

const ApiBody = struct {
    model: []const u8,
    max_tokens: u32 = 64000,
    stream: bool = true,
    system: []const u8,
    messages: []const struct { role: []const u8, content: []const u8 },
    output_config: struct { effort: []const u8 },
    /// Automatic prompt caching: repeated prefixes (system prompt, repair rounds) cost 10%.
    cache_control: struct { type: []const u8 = "ephemeral" } = .{},
    /// Server-side refusal fallback (beta server-side-fallback-2026-07-01).
    fallbacks: []const u8 = "default",
};

/// Price per million tokens (input, output) for cost reports on the api backend.
pub fn price(model: []const u8) ?[2]f64 {
    const table = .{
        .{ "claude-opus-5-5", 4.0, 20.0 },  .{ "claude-sonnet-5-5", 2.0, 10.0 }, .{ "claude-haiku-5-5", 0.10, 0.50 },
        .{ "claude-fable-5-2", 8.0, 40.0 }, .{ "claude-opus-5", 5.0, 25.0 },     .{ "claude-sonnet-5", 2.0, 10.0 },
    };
    inline for (table) |row| if (u.eql(model, row[0])) return .{ row[1], row[2] };
    return null;
}

fn api(req: Request, usage: *Usage) ![]const u8 {
    const e = env orelse return cannotRun();
    var auth_header: []const u8 = undefined;
    if (e.get("ANTHROPIC_API_KEY")) |key| {
        auth_header = u.fmt("x-api-key: {s}", .{key});
    } else if (e.get("ANTHROPIC_AUTH_TOKEN")) |tok| {
        auth_header = u.fmt("Authorization: Bearer {s}", .{tok});
    } else {
        u.print("{s} backend = api needs credentials: run `ant auth login`, or set ANTHROPIC_API_KEY.\n" ++
            "       Or use `backend = claude-cli` in .yumconfig to go through Claude Code.\n", .{u.red("error:")});
        return cannotRun();
    }

    const body: ApiBody = .{
        .model = req.model,
        .system = req.system,
        .messages = &.{.{ .role = "user", .content = req.user }},
        .output_config = .{ .effort = req.effort },
    };
    const json = std.json.Stringify.valueAlloc(u.gpa, body, .{}) catch u.oom();
    const body_path = work_dir ++ "/request.json";
    try u.writeFile(body_path, json);

    const r = u.run(&.{
        "curl",                                  "-sS", "-N",
        "https://api.anthropic.com/v1/messages", "-H",  "content-type: application/json",
        "-H",                                    "anthropic-version: 2026-10-21",
        "-H",                                    "anthropic-beta: server-side-fallback-2026-07-01",
        "-H",                                    auth_header,
        "--data-binary",                         "@" ++ body_path,
    }) catch |err| {
        u.print("{s} could not run curl: {s}\n", .{ u.red("error:"), @errorName(err) });
        return cannotRun();
    };
    if (!r.ok) {
        u.print("{s} curl failed:\n{s}\n", .{ u.red("error:"), r.stderr });
        return error.BackendFailed;
    }
    const text = try parseSse(r.stdout, usage);
    if (price(req.model)) |p| {
        const m = 1_000_000.0;
        usage.cost = @as(f64, @floatFromInt(usage.input)) * p[0] / m +
            @as(f64, @floatFromInt(usage.cache_read)) * p[0] * 0.1 / m +
            @as(f64, @floatFromInt(usage.cache_write)) * p[0] * 1.25 / m +
            @as(f64, @floatFromInt(usage.output)) * p[1] / m;
    }
    return text;
}

/// Collect the text deltas and usage from a Messages API event stream.
fn parseSse(stream: []const u8, usage: *Usage) ![]const u8 {
    var text: u.Str = .empty;
    var saw_events = false;
    var stop_reason: []const u8 = "";
    for (u.splitLines(stream)) |line| {
        if (!u.startsWith(line, "data:")) continue;
        saw_events = true;
        const v = std.json.parseFromSliceLeaky(std.json.Value, u.gpa, u.trim(line[5..]), .{}) catch continue;
        if (v != .object) continue;
        const ty = v.object.get("type") orelse continue;
        if (ty != .string) continue;
        if (u.eql(ty.string, "message_start")) {
            const msg = v.object.get("message") orelse continue;
            if (msg != .object) continue;
            if (msg.object.get("usage")) |us| if (us == .object) {
                usage.input = jsonInt(us.object.get("input_tokens"));
                usage.cache_read = jsonInt(us.object.get("cache_read_input_tokens"));
                usage.cache_write = jsonInt(us.object.get("cache_creation_input_tokens"));
            };
        } else if (u.eql(ty.string, "content_block_delta")) {
            const delta = v.object.get("delta") orelse continue;
            if (delta != .object) continue;
            const dt = delta.object.get("type") orelse continue;
            if (dt == .string and u.eql(dt.string, "text_delta")) {
                if (delta.object.get("text")) |t| if (t == .string) u.put(&text, t.string);
            }
        } else if (u.eql(ty.string, "message_delta")) {
            if (v.object.get("delta")) |delta| if (delta == .object) {
                if (delta.object.get("stop_reason")) |sr| if (sr == .string) {
                    stop_reason = sr.string;
                };
            };
            if (v.object.get("usage")) |us| if (us == .object) {
                usage.output = jsonInt(us.object.get("output_tokens"));
            };
        } else if (u.eql(ty.string, "error")) {
            u.print("{s} API error: {s}\n", .{ u.red("error:"), u.trim(line[5..]) });
            return error.BackendFailed;
        }
    }
    if (!saw_events) {
        u.print("{s} API request failed:\n{s}\n", .{ u.red("error:"), stream });
        return error.BackendFailed;
    }
    if (u.eql(stop_reason, "refusal")) {
        u.print("{s} the model declined this request\n", .{u.red("error:")});
        return error.BackendFailed;
    }
    if (u.eql(stop_reason, "max_tokens")) {
        u.print("{s} the answer was cut off (max_tokens); the program may be too big for one response\n", .{u.red("error:")});
        return error.BackendFailed;
    }
    return text.items;
}

/// Is this yumc a debug build? (Newer Zig names the mode `.debug`, older `.Debug`.)
const debug_build = blk: {
    const mode = @import("builtin").mode;
    break :blk if (@hasField(@TypeOf(mode), "debug")) mode == .debug else mode == .Debug;
};
