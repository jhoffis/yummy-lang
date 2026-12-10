//! A Yum program made of several files (SPEC.md section 4.5). The main file
//! and every file it imports, directly or not, are parsed and merged into one
//! ast.File, compiled into one output file. A file uses another through the
//! name it imports it as (`abc.triangle`; see imports.zig). Each file gets its
//! own range of line numbers, so diagnostics still point at the right file.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const imports = @import("imports.zig");
const fill = @import("fill.zig");

/// Parse `main_path` and everything it imports. Null if the main file can't
/// be read; a missing imported file is a diagnostic (E032).
pub fn load(main_path: []const u8, d: *ast.Diags) ?ast.File {
    var sources: std.ArrayList(ast.Source) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    var fns: std.ArrayList(ast.Fn) = .empty;
    var lets: std.ArrayList(ast.Let) = .empty;
    var types: std.ArrayList(ast.TypeDecl) = .empty;
    var consts: std.ArrayList(ast.Const) = .empty;
    var main_attrs: []ast.Attr = &.{};
    var main_source: []const u8 = "";
    var units: std.ArrayList(imports.Unit) = .empty;
    fill.begin();

    // breadth first, each file once (imports may form cycles)
    const Item = struct { path: []const u8, from: ?ast.Import };
    var queue: std.ArrayList(Item) = .empty;
    u.append(Item, &queue, .{ .path = normalize(main_path), .from = null });
    var qi: usize = 0;
    while (qi < queue.items.len) : (qi += 1) {
        const item = queue.items[qi];
        const src = u.readFile(item.path) catch |e| {
            if (item.from) |im| {
                d.err("E032", im.line, im.col, u.fmt("can't import `{s}`: {s} ({s})", .{ im.path, item.path, if (e == error.FileNotFound) "no such file" else @errorName(e) }));
                continue;
            }
            u.print("{s} can't read {s}: {s}\n", .{ u.red("error:"), item.path, @errorName(e) });
            return null;
        };
        const base: u32 = @intCast(lines.items.len);
        var f = parser.parseAt(item.path, src, base, d);
        // `@` lines become the Yum code written for them (fill.zig)
        fill.expand(&f, item.path, d);
        u.append(ast.Source, &sources, .{ .path = item.path, .base = base, .count = @intCast(f.lines.len) });
        ast.sources = sources.items;
        for (f.lines) |l| u.append([]const u8, &lines, l);

        const file_fns = f.fns;
        if (qi == 0) {
            main_attrs = f.attrs;
            main_source = src;
        } else if (f.attrs.len > 0) {
            // an imported file's `~` attributes set the mood of that file's functions only
            for (file_fns) |*fun| {
                const body = u.gpa.alloc(ast.Stmt, f.attrs.len + fun.body.len) catch u.oom();
                for (f.attrs, 0..) |a, k| body[k] = .{ .attr = a };
                @memcpy(body[f.attrs.len..], fun.body);
                fun.body = body;
            }
        }
        for (file_fns) |fun| u.append(ast.Fn, &fns, fun);
        for (f.lets) |x| u.append(ast.Let, &lets, x);
        for (f.types) |x| u.append(ast.TypeDecl, &types, x);
        for (f.consts) |x| u.append(ast.Const, &consts, x);

        const dir = std.fs.path.dirname(item.path) orelse ".";
        var aliases: std.ArrayList(imports.Alias) = .empty;
        defer u.append(imports.Unit, &units, .{ .path = item.path, .aliases = aliases.items });
        for (f.imports) |im| {
            const p = normalize(if (std.fs.path.isAbsolute(im.path)) im.path else u.fmt("{s}/{s}", .{ dir, im.path }));
            if (!u.eql(p, item.path)) u.append(imports.Alias, &aliases, .{ .name = im.name, .silent = im.silent, .path = p, .line = im.line, .col = im.col });
            var seen = false;
            for (queue.items) |q| if (u.eql(q.path, p)) {
                seen = true;
            };
            if (u.eql(p, normalize(main_path)) or seen) {
                if (u.eql(p, item.path)) d.warn("W116", im.line, im.col, "this file imports itself");
                continue;
            }
            u.append(Item, &queue, .{ .path = p, .from = im });
        }
    }

    var file: ast.File = .{
        .path = main_path,
        .source = main_source,
        .lines = lines.items,
        .fns = fns.items,
        .lets = lets.items,
        .attrs = main_attrs,
        .types = types.items,
        .consts = consts.items,
    };

    // only a file that was read can be used through its import name (a
    // missing one is already E032)
    for (units.items) |*un| {
        var kept: std.ArrayList(imports.Alias) = .empty;
        for (un.aliases) |a| for (sources.items) |s| if (u.eql(s.path, a.path)) {
            u.append(imports.Alias, &kept, a);
            break;
        };
        un.aliases = kept.items;
    }
    imports.resolve(&file, units.items, d);
    ast.noteClasses(file);
    return file;
}

/// `./a/../b.yum` -> `b.yum`, kept relative so messages stay short.
fn normalize(p: []const u8) []const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    const abs = std.fs.path.isAbsolute(p);
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |part| {
        if (u.eql(part, ".")) continue;
        if (u.eql(part, "..") and parts.items.len > 0 and !u.eql(parts.items[parts.items.len - 1], "..")) {
            _ = parts.pop();
            continue;
        }
        u.append([]const u8, &parts, part);
    }
    const joined = std.mem.join(u.gpa, "/", parts.items) catch u.oom();
    return if (abs) u.fmt("/{s}", .{joined}) else if (joined.len == 0) "." else joined;
}

test "normalize" {
    u.gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    try std.testing.expectEqualStrings("b.yum", normalize("./a/../b.yum"));
    try std.testing.expectEqualStrings("lib/x.yum", normalize("lib/./x.yum"));
    try std.testing.expectEqualStrings("../x.yum", normalize("../x.yum"));
}
