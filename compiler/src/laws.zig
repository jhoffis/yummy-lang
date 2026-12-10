//! Law checking (SPEC.md 5.6), after lawc's "Proof Driven Development".
//!
//! yumc writes the tests for laws itself; the AI never sees or edits them,
//! so it can't make a law pass by weakening its test. A law ranges over the
//! function's parameters: every combination of edge values is tried (when
//! that's under a size limit), then random samples from a fixed seed. A law
//! whose `given` rules out every case is "vacuous" and fails: it checked
//! nothing. A failing law prints the inputs that break it.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const Config = @import("config.zig").Config;
const emit = @import("emit.zig");

const exhaustive_limit = 200_000;
const random_samples = 2_000;

pub fn hasLaws(file: ast.File) bool {
    for (file.fns) |f| if (countLaws(f.body, false) > 0) return true;
    return false;
}

/// Number of laws in `stmts` (only prose laws when `prose_only`).
pub fn countLaws(stmts: []const ast.Stmt, prose_only: bool) usize {
    var n: usize = 0;
    for (stmts) |s| switch (s) {
        .law => |l| {
            if (!prose_only or l.expr == null) n += 1;
        },
        .intent => |it| n += countLaws(it.children, prose_only),
        .@"if" => |f| {
            n += countLaws(f.then, prose_only);
            if (f.else_body) |eb| n += countLaws(eb, prose_only);
        },
        else => {},
    };
    return n;
}

fn collect(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Law)) void {
    for (stmts) |s| switch (s) {
        .law => |l| if (l.expr != null) u.append(ast.Law, out, l),
        .intent => |it| collect(it.children, out),
        .@"if" => |f| {
            collect(f.then, out);
            if (f.else_body) |eb| collect(eb, out);
        },
        else => {},
    };
}

/// Parameters a law actually mentions, in declaration order.
fn usedParams(f: ast.Fn, l: ast.Law) []const ast.Param {
    var list: std.ArrayList(ast.Param) = .empty;
    for (f.params) |p| {
        if (mentions(l.expr.?, p.name) or (l.given != null and mentions(l.given.?, p.name))) u.append(ast.Param, &list, p);
    }
    return list.items;
}

fn mentions(e: ast.Expr, name: []const u8) bool {
    return switch (e.kind) {
        .ident => u.eql(e.text, name),
        .call => blk: {
            for (e.call.?.args) |a| if (mentions(a, name)) break :blk true;
            break :blk false;
        },
        .unary => mentions(e.lhs.?.*, name),
        .binary => mentions(e.lhs.?.*, name) or mentions(e.rhs.?.*, name),
        else => false,
    };
}

fn edgeCount(file: ast.File, ty: []const u8) usize {
    // an enum: every value is an edge
    if (ast.findType(file, ty)) |td| return td.fields.len;
    if (u.eql(ty, "bool")) return 2;
    if (ast.isInt(ty)) return 19;
    if (u.eql(ty, "float")) return 11;
    return 10; // str
}

fn edgeArray(ty: []const u8) []const u8 {
    if (u.eql(ty, "bool")) return "yum_law.bools";
    if (u.eql(ty, "int")) return "yum_law.ints";
    // the edge values that fit the specific integer type
    if (ast.isInt(ty)) return u.fmt("yum_law.intsOf({s})", .{ty});
    if (u.eql(ty, "float")) return "yum_law.floats";
    if (!u.eql(ty, "str")) return u.fmt("std.enums.values({s})", .{ty});
    return "yum_law.strs";
}

fn randomValue(ty: []const u8) []const u8 {
    if (u.eql(ty, "bool")) return "yum_rng.boolean()";
    if (ast.isInt(ty)) return u.fmt("yum_law.randInt({s}, yum_rng)", .{zigType(ty)});
    if (u.eql(ty, "float")) return "(yum_rng.float(f64) - 0.5) * 2_000_000.0";
    if (!u.eql(ty, "str")) return u.fmt("std.enums.values({s})[yum_rng.uintLessThan(usize, std.enums.values({s}).len)]", .{ ty, ty });
    return "yum_law.strs[yum_rng.uintLessThan(usize, yum_law.strs.len)]";
}

fn escapeZig(s: []const u8) []const u8 {
    var out: u.Str = .empty;
    for (s) |ch| switch (ch) {
        '"' => u.put(&out, "\\\""),
        '\\' => u.put(&out, "\\\\"),
        '\n' => u.put(&out, "\\n"),
        '{' => u.put(&out, "{{"),
        '}' => u.put(&out, "}}"),
        else => out.append(u.gpa, ch) catch u.oom(),
    };
    return out.items;
}

/// Zig test for one law: the check body, run over edge values then samples.
fn lawTest(out: *u.Str, file: ast.File, f: ast.Fn, l: ast.Law) void {
    var cx: emit.Cx = .{ .file = file, .f = f, .param_prefix = "yum_" };
    const claim = cx.expr(l.expr.?);
    const given = if (l.given) |g| cx.expr(g) else null;
    const params = usedParams(f, l);
    const label = escapeZig(u.fmt("{s}:{d}", .{ file.path, l.line }));
    const text = escapeZig(l.text);

    u.putf(out, "\ntest \"law {s} ({s}): {s}\" {{\n", .{ label, f.name, text });
    u.put(out, "    var yum_checked: usize = 0;\n");

    // the check, as a local function so both loops share it
    u.put(out, "    const Check = struct {\n        fn run(");
    for (params, 0..) |p, i| {
        if (i > 0) u.put(out, ", ");
        u.putf(out, "yum_{s}: {s}", .{ p.name, zigType(p.ty) });
    }
    u.put(out, ") !bool {\n");
    if (given) |g| u.putf(out, "            if (!({s})) return false;\n", .{g});
    u.putf(out, "            if (!({s})) {{\n", .{claim});
    u.putf(out, "                std.debug.print(\"\\nLAW FAILED  {s}  in fn {s}\\n    {s}\\n  is false for\\n\", .{{}});\n", .{ label, f.name, text });
    for (params) |p| {
        const fmt_spec, const arg = valueFormat(p);
        u.putf(out, "                std.debug.print(\"      {s} = {s}\\n\", .{{{s}}});\n", .{ p.name, fmt_spec, arg });
    }
    u.put(out, "                return error.LawFailed;\n            }\n            return true;\n        }\n    };\n");

    var product: usize = 1;
    for (params) |p| product *|= edgeCount(file, p.ty);
    const call_args = blk: {
        var s: u.Str = .empty;
        for (params, 0..) |p, i| {
            if (i > 0) u.put(&s, ", ");
            u.putf(&s, "yum_{s}", .{p.name});
        }
        break :blk s.items;
    };

    if (params.len == 0) {
        u.putf(out, "    if (try Check.run()) yum_checked += 1;\n", .{});
    } else {
        if (product <= exhaustive_limit) {
            u.put(out, "    // every combination of edge values\n    ");
            for (params) |p| u.putf(out, "for ({s}) |yum_{s}| {{ ", .{ edgeArray(p.ty), p.name });
            u.putf(out, "\n        if (try Check.run({s})) yum_checked += 1;\n    ", .{call_args});
            for (params) |_| u.put(out, "}");
            u.put(out, "\n");
        }
        const samples: usize = if (product <= exhaustive_limit) random_samples else random_samples * 10;
        u.putf(out, "    // random samples (fixed seed, so failures are reproducible)\n", .{});
        u.putf(out, "    var yum_prng = std.Random.DefaultPrng.init(0x59554d);\n    const yum_rng = yum_prng.random();\n", .{});
        u.putf(out, "    for (0..{d}) |_| {{\n", .{samples});
        for (params) |p| u.putf(out, "        const yum_{s}: {s} = {s};\n", .{ p.name, zigType(p.ty), randomValue(p.ty) });
        u.putf(out, "        if (try Check.run({s})) yum_checked += 1;\n    }}\n", .{call_args});
    }
    u.putf(out,
        \\    if (yum_checked == 0) {{
        \\        std.debug.print("\nLAW VACUOUS  {s}  in fn {s}\n    {s}\n  no input satisfied `given`, so nothing was checked\n", .{{}});
        \\        return error.LawVacuous;
        \\    }}
        \\}}
        \\
    , .{ label, f.name, text });
}

fn valueFormat(p: ast.Param) struct { []const u8, []const u8 } {
    const name = u.fmt("yum_{s}", .{p.name});
    if (u.eql(p.ty, "str")) return .{ "\\\"{s}\\\"", name };
    if (u.eql(p.ty, "bool")) return .{ "{s}", u.fmt("if ({s}) \"true\" else \"false\"", .{name}) };
    if (!ast.isInt(p.ty) and !u.eql(p.ty, "float")) return .{ "{s}", u.fmt("@tagName({s})", .{name}) };
    return .{ "{d}", name };
}

pub fn zigType(t: []const u8) []const u8 {
    return emit.zigType(t);
}

/// The compiler-owned `laws` section, or "" if there are no expression laws.
pub fn section(cfg: Config, file: ast.File) []const u8 {
    if (u.eql(cfg.target, "c")) return @import("emit_c.zig").lawsSection(cfg, file);
    if (!u.eql(cfg.target, "zig")) return "";
    var out: u.Str = .empty;
    var any = false;
    for (file.fns) |f| {
        var ls: std.ArrayList(ast.Law) = .empty;
        collect(f.body, &ls);
        for (ls.items) |l| {
            if (!any) {
                any = true;
                const cp = cfg.comment();
                u.putf(&out, "{s} yum:begin laws\n", .{cp});
                u.putf(&out, "{s} Written by yumc from the `law` lines, not by the AI. Regenerated on every build.\n", .{cp});
                u.put(&out,
                    \\const yum_law = struct {
                    \\    const ints = [_]i64{ 0, 1, -1, 2, -2, 3, -3, 7, 10, -10, 100, -100, 255, 256, 1000, -1000, 65535, 1_000_000, -1_000_000 };
                    \\    const floats = [_]f64{ 0, 1, -1, 0.5, -0.5, 3.14159, 100, -100, 1e6, -1e6, 1e-9 };
                    \\    const bools = [_]bool{ false, true };
                    \\    fn intsOf(comptime T: type) []const T {
                    \\        const vals = comptime blk: {
                    \\            var tmp: [ints.len]T = undefined;
                    \\            var n: usize = 0;
                    \\            for (ints) |v| if (std.math.cast(T, v)) |x| {
                    \\                tmp[n] = x;
                    \\                n += 1;
                    \\            };
                    \\            const out: [n]T = tmp[0..n].*;
                    \\            break :blk out;
                    \\        };
                    \\        return &vals;
                    \\    }
                    \\    fn randInt(comptime T: type, r: std.Random) T {
                    \\        return r.intRangeAtMost(T, @max(std.math.minInt(T), -1_000_000), @min(std.math.maxInt(T), 1_000_000));
                    \\    }
                    \\    const strs = [_][]const u8{ "", "a", "A", "hello", "Hei verden", " leading", "trailing ", "\xc3\x86\xc3\x98\xc3\x85 \xc3\xa6\xc3\xb8\xc3\xa5", "line\nbreak", "a somewhat longer string with several words in it" };
                    \\};
                    \\
                );
            }
            lawTest(&out, file, f, l);
        }
    }
    if (!any) return "";
    u.putf(&out, "{s} yum:end laws", .{cfg.comment()});
    return out.items;
}
