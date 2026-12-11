//! Imports and `priv` (SPEC.md section 4.5).
//!
//! `import abc: abc.yum` lets a file use what abc.yum declares through the
//! name: `abc.triangle(5)`, `abc.LETTERS`, `[abc.Point]`, `abc.Loot.coins(3)`,
//! `$abc.triangle` in prose. `import: abc.yum` (silent) lets the names be used
//! as they are. A `priv` declaration can't be used from another file (E045).
//!
//! Each file has its own names, so two files may both declare `LIMIT`. The
//! files are still merged into one program (one output file, one yum.lock), so
//! a name declared in more than one file gets an internal name per file
//! (`LIMIT__xyz`); a name declared once keeps its own, and nothing about it
//! changes. This pass runs on the merged program, before checking: it checks
//! every name that crosses a file (E044, E045, E046), and rewrites it to the
//! declaration it means, so `abc.triangle(5)` reads `triangle(5)` from here on.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const refs = @import("refs.zig");

/// One import line, with the path resolved against the importing file.
pub const Alias = struct {
    /// "" for a silent import (`import: abc.yum`).
    name: []const u8,
    /// Normalized path of the imported file.
    path: []const u8,
    line: u32,
    col: u32,
    used: bool = false,
    /// `import: abc.yum`: the file's names are used without a name.
    silent: bool = false,
};

/// The imports of one file of the program.
pub const Unit = struct {
    path: []const u8,
    aliases: []Alias,
};

/// A function, type, constant or global, and the file that declares it.
const Decl = struct {
    /// As written.
    name: []const u8,
    /// In the merged program: `name`, or `name__file` when another file
    /// declares the same name.
    internal: []const u8,
    path: []const u8,
    priv: bool,
    /// `extern` functions and types keep their name: it is the C name.
    fixed: bool,
};

const Resolver = struct {
    file: *ast.File,
    d: *ast.Diags,
    decls: []Decl = &.{},
    /// True when some name was given an internal name.
    renamed: bool = false,
    /// The file being resolved.
    here: []const u8 = "",
    aliases: []Alias = &.{},
    /// Parameters and locals of the function being resolved (any block).
    locals: std.ArrayList([]const u8) = .empty,

    fn alias(r: *Resolver, name: []const u8) ?*Alias {
        for (r.aliases) |*a| if (!a.silent and u.eql(a.name, name)) return a;
        return null;
    }

    fn isLocal(r: *Resolver, name: []const u8) bool {
        for (r.locals.items) |l| if (u.eql(l, name)) return true;
        return false;
    }

    /// `name` as declared in the file `path`.
    fn find(r: *Resolver, name: []const u8, path: []const u8) ?*const Decl {
        for (r.decls) |*dl| if (u.eql(dl.name, name) and u.eql(dl.path, path)) return dl;
        return null;
    }

    /// `name` as declared in any file, for messages.
    fn anywhere(r: *Resolver, name: []const u8) ?*const Decl {
        for (r.decls) |*dl| if (u.eql(dl.name, name)) return dl;
        return null;
    }

    fn private(r: *Resolver, name: []const u8, from: []const u8, line: u32, col: u32) void {
        r.d.err("E045", line, col, u.fmt("`{s}` is `priv` in {s}: only that file can use it", .{ name, from }));
    }

    /// What a bare `name` means here, without reporting anything: this file's
    /// own declaration first, then a public one from a silent import.
    fn quiet(r: *Resolver, name: []const u8) ?*const Decl {
        if (r.find(name, r.here)) |dl| return dl;
        for (r.aliases) |a| if (a.silent) if (r.find(name, a.path)) |dl| if (!dl.priv) return dl;
        return null;
    }

    /// `a.name`: `name` must be a public declaration of the file `a` names.
    /// Gives the internal name.
    fn member(r: *Resolver, a: *Alias, name: []const u8, line: u32, col: u32) []const u8 {
        a.used = true;
        if (r.find(name, a.path)) |dl| {
            if (dl.priv) r.private(name, a.path, line, col);
            return dl.internal;
        }
        if (r.anywhere(name)) |dl| {
            r.d.err("E044", line, col, u.fmt("`{s}` is not in {s} (`{s}`), it is declared in {s}", .{ name, a.path, a.name, dl.path }));
        } else r.d.err("E044", line, col, u.fmt("{s} (`{s}`) declares no `{s}`", .{ a.path, a.name, name }));
        return name;
    }

    /// A name written without an import name. Gives the internal name; a name
    /// nobody declares (a builtin, or a mistake the checker reports) is kept.
    fn bare(r: *Resolver, name: []const u8, line: u32, col: u32) []const u8 {
        if (r.find(name, r.here)) |dl| return dl.internal;
        var hidden: ?*const Decl = null;
        for (r.aliases) |*a| if (a.silent) if (r.find(name, a.path)) |dl| {
            a.used = true;
            if (!dl.priv) return dl.internal;
            hidden = dl;
        };
        if (hidden) |dl| {
            r.private(name, dl.path, line, col);
            return name;
        }
        for (r.aliases) |*a| if (!a.silent) if (r.find(name, a.path)) |dl| {
            a.used = true;
            if (dl.priv) {
                r.private(name, a.path, line, col);
            } else r.d.err("E044", line, col, u.fmt("`{s}` comes from {s}: write `{s}.{s}`", .{ name, a.path, a.name, name }));
            return name;
        };
        const dl = r.anywhere(name) orelse return name;
        if (dl.priv) {
            r.private(name, dl.path, line, col);
            return name;
        }
        const stem = std.fs.path.stem(dl.path);
        const rel = relative(r.here, dl.path);
        r.d.err("E044", line, col, u.fmt("`{s}` is declared in {s}, which this file doesn't import: add `import {s}: {s}` at the top and write `{s}.{s}` (or `import: {s}` to use it as `{s}`)", .{ name, dl.path, stem, rel, stem, name, rel, name }));
        return name;
    }

    /// A dotted name as written (`abc.Loot.coins`, `Loot.coins`, `triangle`):
    /// checked, and given back as the program knows it (`Loot.coins`).
    fn dotted(r: *Resolver, name: []const u8, line: u32, col: u32) []const u8 {
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse {
            if (r.isLocal(name)) return name;
            if (r.alias(name)) |a| {
                a.used = true;
                r.d.err("E044", line, col, u.fmt("`{s}` is the name of an import ({s}), not a value: write `{s}.something`", .{ name, a.path, name }));
                return name;
            }
            return r.bare(name, line, col);
        };
        const first = name[0..dot];
        if (r.isLocal(first)) return name;
        if (r.alias(first)) |a| {
            const rest = name[dot + 1 ..];
            const end = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
            const internal = r.member(a, rest[0..end], line, col);
            return if (end == rest.len) internal else u.fmt("{s}{s}", .{ internal, rest[end..] });
        }
        const internal = r.bare(first, line, col);
        return if (internal.ptr == first.ptr) name else u.fmt("{s}{s}", .{ internal, name[dot..] });
    }

    /// A type as written (`[abc.Point]`, `?abc.Loot`, `int`): checked, and
    /// given back as the program knows it.
    fn typeName(r: *Resolver, ty: []const u8, line: u32, col: u32) []const u8 {
        var out: u.Str = .empty;
        var changed = false;
        var i: usize = 0;
        while (i < ty.len) {
            if (!u.isIdentStart(ty[i]) or (i > 0 and (u.isIdentChar(ty[i - 1]) or ty[i - 1] == '.'))) {
                out.append(u.gpa, ty[i]) catch u.oom();
                i += 1;
                continue;
            }
            var end = i;
            while (end < ty.len and (u.isIdentChar(ty[end]) or (ty[end] == '.' and end + 1 < ty.len and u.isIdentStart(ty[end + 1])))) end += 1;
            const word = ty[i..end];
            const plain = r.dotted(word, line, col);
            if (!u.eql(plain, word)) changed = true;
            u.put(&out, plain);
            i = end;
        }
        return if (changed) out.items else ty;
    }

    /// Source text as the program knows it, outside strings: `abc.x` becomes
    /// the internal name of `x`, and a renamed name its internal name, so the
    /// canonical form and the prompts match the code. Reports nothing.
    fn strip(r: *Resolver, text: []const u8) []const u8 {
        if (!r.renamed) {
            var any = false;
            for (r.aliases) |a| if (!a.silent and std.mem.indexOf(u8, text, a.name) != null) {
                any = true;
            };
            if (!any) return text;
        }
        var out: u.Str = .empty;
        var changed = false;
        var in_str = false;
        var i: usize = 0;
        while (i < text.len) {
            const ch = text[i];
            if (in_str) {
                out.append(u.gpa, ch) catch u.oom();
                if (ch == '\\' and i + 1 < text.len) {
                    out.append(u.gpa, text[i + 1]) catch u.oom();
                    i += 2;
                    continue;
                }
                if (ch == '"') in_str = false;
                i += 1;
                continue;
            }
            if (ch == '"') in_str = true;
            if (u.isIdentStart(ch) and (i == 0 or !(u.isIdentChar(text[i - 1]) or text[i - 1] == '.'))) {
                var end = i;
                while (end < text.len and u.isIdentChar(text[end])) end += 1;
                const word = text[i..end];
                if (!r.isLocal(word)) {
                    if (r.alias(word)) |a| if (end + 1 < text.len and text[end] == '.' and u.isIdentStart(text[end + 1])) {
                        var m = end + 1;
                        while (m < text.len and u.isIdentChar(text[m])) m += 1;
                        const member_name = text[end + 1 .. m];
                        u.put(&out, if (r.find(member_name, a.path)) |dl| dl.internal else member_name);
                        changed = true;
                        i = m;
                        continue;
                    };
                    if (r.renamed) if (r.quiet(word)) |dl| if (!u.eql(dl.internal, word)) {
                        u.put(&out, dl.internal);
                        changed = true;
                        i = end;
                        continue;
                    };
                }
                u.put(&out, word);
                i = end;
                continue;
            }
            out.append(u.gpa, ch) catch u.oom();
            i += 1;
        }
        return if (changed) out.items else text;
    }

    /// Prose: `$abc.triangle` is checked and becomes `$triangle` (its internal
    /// name); `$triangle` from another file is checked like a bare name in code.
    fn prose(r: *Resolver, text: []const u8, line: u32, col: u32) []const u8 {
        if (!refs.has(text)) return text;
        var out: u.Str = .empty;
        var changed = false;
        var i: usize = 0;
        for (refs.scan(text)) |ref| {
            u.put(&out, text[i..ref.start]);
            i = ref.start + ref.len;
            const whole = text[ref.start .. ref.start + ref.len];
            if (r.isLocal(ref.root)) {
                u.put(&out, whole);
                continue;
            }
            if (r.alias(ref.root)) |a| {
                if (ref.path.len == 0) {
                    a.used = true;
                    r.d.err("E041", line, col, u.fmt("`${s}` names an import ({s}), not something in it: write `${s}.something`", .{ ref.root, a.path, ref.root }));
                    u.put(&out, whole);
                    continue;
                }
                const internal = r.member(a, ref.path[0], line, col);
                const after = ref.start + 2 + ref.root.len + ref.path[0].len; // past `$abc.name`
                u.putf(&out, "${s}{s}", .{ internal, text[after .. ref.start + ref.len] });
                changed = true;
                continue;
            }
            const internal = r.bare(ref.root, line, col);
            if (!u.eql(internal, ref.root)) {
                u.putf(&out, "${s}{s}", .{ internal, text[ref.start + 1 + ref.root.len .. ref.start + ref.len] });
                changed = true;
            } else u.put(&out, whole);
        }
        u.put(&out, text[i..]);
        return if (changed) out.items else text;
    }

    fn expr(r: *Resolver, e: *ast.Expr, line: u32, col: u32) void {
        switch (e.kind) {
            .ident => {
                e.text = r.dotted(e.text, line, col);
                return;
            },
            .call => r.call(e.call.?, line, col),
            .field => {
                const base = e.lhs.?;
                if (base.kind == .ident and !r.isLocal(base.text)) if (r.alias(base.text)) |a| {
                    // `abc.LETTERS` is the name `LETTERS` (or its internal name)
                    const internal = r.member(a, e.op, line, col);
                    e.* = .{ .kind = .ident, .text = internal };
                    return;
                };
                r.expr(base, line, col);
            },
            .struct_lit => {
                e.op = r.typeName(e.op, line, col);
                for (e.fields) |*fi| r.expr(@constCast(&fi.value), line, col);
            },
            .binary, .unary, .index => {
                if (e.lhs) |l| r.expr(l, line, col);
                if (e.rhs) |x| r.expr(x, line, col);
            },
            .list => for (e.items) |*it| r.expr(@constCast(it), line, col),
            .string, .int, .float, .boolean, .null_lit => {},
        }
        e.text = r.strip(e.text);
    }

    fn call(r: *Resolver, c: *ast.Call, line: u32, col: u32) void {
        // `hero.heal(5)`: the object is an expression like any other (but not
        // in `abc.triangle(5)`, where `abc` names an import)
        if (c.recv) |rv| {
            const first = c.name[0 .. std.mem.indexOfAny(u8, c.name, ".[(") orelse c.name.len];
            if (r.isLocal(first) or r.alias(first) == null) r.expr(rv, line, col);
        }
        c.name = r.dotted(c.name, c.line, c.col);
        for (c.args) |*a| r.expr(a, line, col);
    }

    fn cond(r: *Resolver, c: *ast.Cond, line: u32, col: u32) void {
        switch (c.*) {
            .expr => |*e| r.expr(e, line, col),
            .prose => |*p| p.* = r.prose(p.*, line, col),
        }
    }

    fn block(r: *Resolver, stmts: []const ast.Stmt) void {
        for (stmts) |*cs| r.stmt(@constCast(cs));
    }

    fn stmt(r: *Resolver, s: *ast.Stmt) void {
        switch (s.*) {
            .@"while" => |*w| {
                r.cond(&w.cond, w.line, w.col);
                r.block(w.body);
            },
            .@"for" => |*f| {
                r.expr(&f.iter, f.line, f.col);
                if (f.range_end) |*e| r.expr(e, f.line, f.col);
                r.block(f.body);
            },
            .@"break", .@"continue", .explicit, .attr => {},
            .intent => |*it| {
                it.text = r.prose(it.text, it.line, it.col);
                r.block(it.children);
            },
            .hint => |*h| h.text = r.prose(h.text, h.line, h.col),
            .ret => |*rt| if (rt.value) |*v| r.expr(v, rt.line, rt.col),
            .call => |*c| r.call(c, c.line, c.col),
            .@"defer" => |*d| r.block(d.body),
            .law => |*l| {
                if (l.expr) |*e| {
                    r.expr(e, l.line, l.col);
                    if (l.given) |*g| r.expr(g, l.line, l.col);
                    l.text = r.strip(l.text);
                } else l.text = r.prose(l.text, l.line, l.col);
            },
            .bind => |*b| {
                if (b.ty) |t| b.ty = r.typeName(t, b.line, b.col);
                r.expr(&b.value, b.line, b.col);
            },
            .@"if" => |*f| {
                r.cond(&f.cond, f.line, f.col);
                if (f.unless) |*c| r.cond(c, f.line, f.col);
                r.block(f.then);
                if (f.else_body) |eb| r.block(eb);
            },
            .assign => |*a| {
                r.expr(&a.target, a.line, a.col);
                r.expr(&a.value, a.line, a.col);
            },
            .match => |*m| {
                r.expr(&m.value, m.line, m.col);
                for (m.cases) |c| r.block(c.body);
            },
        }
    }

    /// Every name a function binds, in any block, so that a local is never
    /// taken for another file's declaration.
    fn collect(r: *Resolver, stmts: []const ast.Stmt) void {
        for (stmts) |s| switch (s) {
            .bind => |b| r.local(b.name, b.line, b.col),
            .@"for" => |f| {
                r.local(f.name, f.line, f.col);
                if (f.index) |ix| r.local(ix, f.line, f.col);
                r.collect(f.body);
            },
            .@"while" => |w| {
                if (w.bind) |n| r.local(n, w.line, w.col);
                r.collect(w.body);
            },
            .@"if" => |f| {
                if (f.bind) |n| r.local(n, f.line, f.col);
                r.collect(f.then);
                if (f.else_body) |eb| r.collect(eb);
            },
            .match => |m| for (m.cases) |c| {
                if (c.bind) |n| r.local(n, c.line, c.col);
                r.collect(c.body);
            },
            .intent => |it| r.collect(it.children),
            .@"defer" => |d| r.collect(d.body),
            else => {},
        };
    }

    fn local(r: *Resolver, name: []const u8, line: u32, col: u32) void {
        if (r.alias(name)) |a| {
            a.used = true;
            r.d.err("E043", line, col, u.fmt("`{s}` is already the name of the import of {s} in this file; pick another name", .{ name, a.path }));
        }
        u.append([]const u8, &r.locals, name);
    }

    fn enter(r: *Resolver, units: []Unit, line: u32) bool {
        const src = ast.sourceOf(line) orelse return false;
        r.here = src.path;
        r.aliases = &.{};
        for (units) |*un| if (u.eql(un.path, src.path)) {
            r.aliases = un.aliases;
        };
        r.locals.clearRetainingCapacity();
        return true;
    }
};

/// Check every name that crosses a file, give names declared in more than one
/// file an internal name each, and drop the import names.
pub fn resolve(file: *ast.File, units: []Unit, d: *ast.Diags) void {
    var r: Resolver = .{ .file = file, .d = d };

    // every declaration, with the file it is in
    var decls: std.ArrayList(Decl) = .empty;
    const add = struct {
        fn add(list: *std.ArrayList(Decl), name: []const u8, line: u32, priv: bool, fixed: bool) void {
            const src = ast.sourceOf(line) orelse return;
            u.append(Decl, list, .{ .name = name, .internal = name, .path = src.path, .priv = priv, .fixed = fixed or u.eql(name, "main") });
        }
    }.add;
    for (file.fns) |f| add(&decls, f.name, f.line, f.is_priv, f.is_extern);
    for (file.types) |t| add(&decls, t.name, t.line, t.is_priv, t.is_extern);
    for (file.consts) |k| add(&decls, k.name, k.line, k.is_priv, false);
    for (file.lets) |l| add(&decls, l.name, l.line, l.is_priv, false);

    // a name declared in more than one file gets an internal name in each
    for (decls.items) |*dl| {
        if (dl.fixed) continue;
        var shared = false;
        for (decls.items) |other| if (u.eql(other.name, dl.name) and !u.eql(other.path, dl.path)) {
            shared = true;
        };
        if (!shared) continue;
        var stem: u.Str = .empty;
        for (std.fs.path.stem(dl.path)) |ch| stem.append(u.gpa, if (u.isIdentChar(ch)) ch else '_') catch u.oom();
        var internal = u.fmt("{s}__{s}", .{ dl.name, stem.items });
        var n: usize = 2;
        while (taken(decls.items, internal)) : (n += 1) internal = u.fmt("{s}__{s}{d}", .{ dl.name, stem.items, n });
        dl.internal = internal;
        r.renamed = true;
    }
    r.decls = decls.items;
    if (r.renamed) {
        var k: usize = 0;
        for (file.fns) |*f| rename(&f.name, r.decls, &k);
        for (file.types) |*t| rename(&t.name, r.decls, &k);
        for (file.consts) |*c| rename(&c.name, r.decls, &k);
        for (file.lets) |*l| rename(&l.name, r.decls, &k);
    }

    for (units) |un| for (un.aliases, 0..) |a, i| {
        // the names themselves: no two alike in a file, none like a declaration of that file
        for (un.aliases[0..i]) |b| if (!a.silent and u.eql(a.name, b.name)) {
            d.err("E043", a.line, a.col, u.fmt("this file already imports {s} as `{s}`; give each import its own name", .{ b.path, a.name }));
            break;
        };
        for (un.aliases[0..i]) |b| if (u.eql(a.path, b.path) and !u.eql(a.name, b.name)) {
            d.warn("W118", a.line, a.col, if (b.silent) u.fmt("{s} is already imported (silently)", .{a.path}) else u.fmt("{s} is already imported as `{s}`", .{ a.path, b.name }));
            un.aliases[i].used = true; // said once is enough
            break;
        };
        if (!a.silent) if (r.find(a.name, un.path) != null) {
            d.err("E043", a.line, a.col, u.fmt("`{s}` is also declared in this file; give the import another name", .{a.name}));
        };
        // two silent imports may not bring in the same public name
        if (a.silent) for (un.aliases[0..i]) |b| {
            if (!b.silent or u.eql(a.path, b.path)) continue;
            for (r.decls) |dl| {
                if (dl.priv or !u.eql(dl.path, a.path)) continue;
                const twin = r.find(dl.name, b.path) orelse continue;
                if (twin.priv or r.find(dl.name, un.path) != null) continue;
                d.err("E046", a.line, a.col, u.fmt("`{s}` is in both {s} and {s}, and both are imported silently; give one of the imports a name (`import {s}: {s}`) or make one `priv`", .{ dl.name, b.path, a.path, std.fs.path.stem(a.path), relative(un.path, a.path) }));
                break;
            }
        };
    };

    for (file.fns) |*f| {
        if (!r.enter(units, f.line)) continue;
        for (f.params) |p| r.local(p.name, p.line, p.col);
        r.collect(f.body);
        for (f.params) |*p| p.ty = r.typeName(p.ty, p.line, p.col);
        if (f.ret_type) |t| f.ret_type = r.typeName(t, f.line, f.col);
        r.block(f.body);
    }
    for (file.lets) |*l| {
        if (!r.enter(units, l.line)) continue;
        l.ty = r.typeName(l.ty, l.line, l.col);
        if (l.value) |*v| r.expr(v, l.line, l.col);
        if (l.desc) |t| l.desc = r.prose(t, l.line, l.col);
    }
    for (file.consts) |*k| {
        if (!r.enter(units, k.line)) continue;
        if (k.ty.len > 0) k.ty = r.typeName(k.ty, k.line, k.col);
        r.expr(&k.value, k.line, k.col);
    }
    for (file.types) |*t| {
        if (!r.enter(units, t.line)) continue;
        if (t.desc) |x| t.desc = r.prose(x, t.line, t.col);
        for (t.fields) |*cf| {
            const fl = @constCast(cf);
            if (fl.ty) |x| fl.ty = r.typeName(x, fl.line, fl.col);
            if (fl.default) |*v| r.expr(v, fl.line, fl.col);
            if (fl.desc) |x| fl.desc = r.prose(x, fl.line, fl.col);
        }
    }

    for (units) |un| for (un.aliases) |a| {
        if (a.used) continue;
        if (a.silent) {
            d.warn("W119", a.line, a.col, u.fmt("nothing from {s} is used here; remove the import if nothing here needs it", .{a.path}));
        } else d.warn("W119", a.line, a.col, u.fmt("`{s}` ({s}) is never used; remove the import if nothing here needs it", .{ a.name, a.path }));
    };
}

fn taken(decls: []const Decl, name: []const u8) bool {
    for (decls) |dl| if (u.eql(dl.name, name) or u.eql(dl.internal, name)) return true;
    return false;
}

/// Give the next declaration (in the order `resolve` listed them) its internal name.
fn rename(name: *[]const u8, decls: []const Decl, k: *usize) void {
    if (k.* >= decls.len) return;
    // declarations without a known file were left out of the list
    if (u.eql(decls[k.*].name, name.*)) {
        name.* = decls[k.*].internal;
        k.* += 1;
    }
}

/// `to` as written from the directory of `from`, for a suggested import line.
fn relative(from: []const u8, to: []const u8) []const u8 {
    const dir = std.fs.path.dirname(from) orelse return to;
    if (u.startsWith(to, dir) and to.len > dir.len and to[dir.len] == '/') return to[dir.len + 1 ..];
    return to;
}
