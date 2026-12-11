//! Semantic checks (SPEC.md section 6). No AI involved.
//!
//! Yum is strict where you write code and free where you write prose: calls,
//! bindings, returns and types are checked like a strict language (unused
//! values and names are errors, as in Zig), while `|` text is only linted.
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const spell = @import("spell.zig");
const reach = @import("reach.zig");
const logic = @import("logic.zig");
const refs = @import("refs.zig");
const parser = @import("parser.zig");
const Config = @import("config.zig").Config;

/// A parameter or local visible at the current point.
const Local = struct {
    name: []const u8,
    ty: ?[]const u8,
    line: u32,
    col: u32,
    is_param: bool,
    used: bool = false,
    /// Declared with `:=` or `Type name = ...`: may be assigned again.
    mutable: bool = false,
    /// Declared with `::`.
    is_const: bool = false,
    /// A `for` loop variable.
    is_loop: bool = false,
    /// The value of `if name := maybe {`.
    is_some: bool = false,
    /// Its value was computed from `self`: using it is what uses `self`.
    feeds_self: bool = false,
};

/// What one call says about the type of a parameter written without one.
const Vote = struct {
    f: []const u8,
    idx: usize,
    ty: []const u8,
    line: u32,
    /// A second, different type given by another call.
    clash: ?[]const u8 = null,
    clash_line: u32 = 0,
};

/// `Vote.idx` of what a `<- value;` says about a return type written `?`, and
/// of a `<- null;` there (the type is then `?T`).
const ret_idx = std.math.maxInt(usize);
const ret_null_idx = ret_idx - 1;

const Infer = struct {
    votes: std.ArrayList(Vote) = .empty,

    fn add(inf: *Infer, f: []const u8, idx: usize, ty: []const u8, line: u32) void {
        for (inf.votes.items) |*v| if (v.idx == idx and u.eql(v.f, f)) {
            if (ast.unify(v.ty, ty)) |t| {
                v.ty = t;
            } else if (v.clash == null) {
                v.clash = ty;
                v.clash_line = line;
            }
            return;
        };
        u.append(Vote, &inf.votes, .{ .f = f, .idx = idx, .ty = ty, .line = line });
    }

    fn find(inf: Infer, f: []const u8, idx: usize) ?Vote {
        for (inf.votes.items) |v| if (v.idx == idx and u.eql(v.f, f)) return v;
        return null;
    }
};

const Checker = struct {
    file: ast.File,
    cfg: Config,
    d: *ast.Diags,
    filler: []const []const u8,
    speller: spell.Speller,
    f: *const ast.Fn = undefined,
    /// False while checking declarations, where `f` is not set.
    in_fn: bool = false,
    has_value_return: bool = false,
    /// Loops around the current statement (`while`, `for`, and `| text { }` blocks, which may be loops).
    loop_depth: u32 = 0,
    scope: std.ArrayList(Local) = .empty,
    lets_used: []bool = &.{},
    /// Set while working out the types of parameters written without one.
    infer: ?*Infer = null,
    /// Checking the prose of a law: it runs outside the function, so locals are out of reach.
    in_law: bool = false,
    /// `defer` blocks around the current statement: they can't leave anything.
    in_defer: u32 = 0,
    /// Blocks around the current statement whose rest never runs (after `<-`,
    /// `X`, `U` or a `never` call): a use of `self` there doesn't count.
    dead: u32 = 0,
    /// While a value is being kept in a local (or thrown away), a use of
    /// `self` in it is held back: it counts only once that local is used.
    capturing: u32 = 0,
    captured_self: bool = false,
    /// The method used `self` only where it has no effect (E013's wording).
    self_wasted: bool = false,

    fn lookup(c: *Checker, name: []const u8) ?*Local {
        var i = c.scope.items.len;
        while (i > 0) {
            i -= 1;
            if (u.eql(c.scope.items[i].name, name)) return &c.scope.items[i];
        }
        return null;
    }

    fn letIndex(c: *Checker, name: []const u8) ?usize {
        for (c.file.lets, 0..) |l, i| if (u.eql(l.name, name)) return i;
        return null;
    }

    /// Mark a name as used; false if it doesn't exist.
    fn use(c: *Checker, name: []const u8) bool {
        if (c.lookup(name)) |l| {
            if (l.is_param and c.in_fn and c.f.method != null and u.eql(l.name, "self")) {
                c.useSelf();
                return true;
            }
            l.used = true;
            if (l.feeds_self) c.useSelf();
            return true;
        }
        if (c.letIndex(name)) |i| {
            c.lets_used[i] = true;
            return true;
        }
        return false;
    }

    /// A use of `self` that has an effect: in code that runs, and not only in
    /// a value that is thrown away or kept in a local nobody uses.
    fn useSelf(c: *Checker) void {
        if (c.dead > 0) {
            c.self_wasted = true;
            return;
        }
        if (c.capturing > 0) {
            c.captured_self = true;
            return;
        }
        if (c.lookup("self")) |s| s.used = true;
    }

    /// Check `e`, holding back what it does with `self` (see `capturing`):
    /// true if it used `self`. A call may change the object, so a value with
    /// a call in it uses `self` for real.
    const Captured = struct { ty: ?[]const u8, used_self: bool };
    fn captureSelf(c: *Checker, e: ast.Expr, line: u32, col: u32) Captured {
        if (!c.in_fn or c.f.method == null or hasCall(e)) return .{ .ty = exprType(c, e, line, col), .used_self = false };
        const saved = c.captured_self;
        c.captured_self = false;
        c.capturing += 1;
        const t = exprType(c, e, line, col);
        c.capturing -= 1;
        const used = c.captured_self;
        c.captured_self = saved;
        if (used and c.capturing == 0) c.self_wasted = true;
        return .{ .ty = t, .used_self = used };
    }

    /// Prose and raw code count as using any name they mention as a word.
    fn useWords(c: *Checker, text: []const u8) void {
        for (c.scope.items) |*l| {
            if (!containsWord(text, l.name)) continue;
            l.used = true;
            if (l.feeds_self) c.useSelf();
        }
        for (c.file.lets, 0..) |l, i| {
            if (containsWord(text, l.name)) c.lets_used[i] = true;
        }
    }

    /// Drop locals declared after `mark`, noting the unused ones (W121, W122:
    /// only warnings; the program still compiles).
    fn popScope(c: *Checker, mark: usize) void {
        for (c.scope.items[mark..]) |l| {
            if (l.used) continue;
            if (l.is_param and c.f.method != null and u.eql(l.name, "self")) {
                const how = if (c.self_wasted) "doesn't really use" else "never uses";
                c.d.warn("W122", l.line, l.col, u.fmt("the method `{s}` {s} its `{s}`; it could be a plain function", .{ c.f.method.?, how, c.f.params[0].ty }));
            } else if (l.is_param) {
                c.d.warn("W121", l.line, l.col, u.fmt("parameter `{s}` of `{s}` is never used", .{ l.name, shownName(c.f.*) }));
            } else {
                c.d.warn("W121", l.line, l.col, u.fmt("`{s}` is never used", .{l.name}));
            }
        }
        c.scope.shrinkRetainingCapacity(mark);
    }
};

fn newChecker(file: ast.File, cfg: Config, d: *ast.Diags) Checker {
    var c: Checker = .{ .file = file, .cfg = cfg, .d = d, .filler = canon.fillerList(cfg), .speller = spell.Speller.init(file, cfg.words) };
    c.lets_used = u.gpa.alloc(bool, file.lets.len) catch u.oom();
    @memset(c.lets_used, false);
    return c;
}

pub fn check(file: ast.File, cfg: Config, d: *ast.Diags) void {
    ast.noteClasses(file);
    resolve(file, cfg, d);
    run(file, cfg, d, null);
}

/// Fill in what the source leaves out (SPEC.md 5.4c): the type of a constant
/// written `NAME :: value`, and the type of a parameter written without one,
/// which comes from the values the calls pass. A type that can't be worked
/// out, or that the calls disagree about, is an error (E033).
/// `main` is called by the system, not by the program, so its shape is fixed:
/// no parameters, or one `[str]` holding the command-line arguments.
fn checkMain(d: *ast.Diags, f: ast.Fn) void {
    if (f.params.len > 1) {
        const p = f.params[1];
        d.err("E035", p.line, p.col, u.fmt("`main` takes at most one parameter, the command-line arguments: `main({s})`", .{f.params[0].name}));
    } else if (f.params.len == 1 and !u.eql(f.params[0].ty, "[str]")) {
        const p = f.params[0];
        d.err("E035", p.line, p.col, u.fmt("the parameter of `main` holds the command-line arguments, a `[str]`, not `{s}`: write `main({s})`", .{ p.ty, p.name }));
    }
    if (f.ret_type) |t| if (!u.eql(t, "void") and !u.eql(t, "never") and !u.eql(t, "!void")) {
        d.err("E035", f.line, f.col, u.fmt("`main` can't return `{s}`: nothing receives the value. Print it, or leave the return type out", .{t}));
    };
}

pub fn resolve(file: ast.File, cfg: Config, d: *ast.Diags) void {
    {
        var scratch: ast.Diags = .{};
        var c = newChecker(file, cfg, &scratch);
        for (file.consts) |*k| {
            if (k.ty.len > 0) continue;
            const t = exprType(&c, k.value, k.line, k.col);
            if (t == null or u.eql(t.?, "[]") or u.eql(t.?, "void") or u.eql(t.?, "never")) {
                d.err("E033", k.line, k.col, u.fmt("can't tell the type of `{s}` from its value; write it: `Type {s} :: {s}`", .{ k.name, k.name, k.value.text }));
                k.ty = "?";
            } else k.ty = t.?;
        }
        // `x := 2`: a parameter without a type has the type of its default
        for (file.fns) |f| for (f.params) |*p| if (p.inferred) if (p.default) |dv| {
            const t = exprType(&c, dv, p.line, p.col) orelse continue;
            if (u.eql(t, "[]") or u.eql(t, "null") or u.eql(t, "void") or u.eql(t, "never")) continue;
            p.ty = t;
            p.inferred = false;
        };
    }

    // `main(args)`: nothing calls main, so its parameter can't be taken from a call.
    // It is the command line, a list of strings.
    for (file.fns) |f| if (u.eql(f.name, "main")) for (f.params) |*p| {
        if (!p.inferred) continue;
        p.ty = "[str]";
        p.inferred = false;
    };

    var open = false;
    for (file.fns) |f| {
        for (f.params) |p| if (p.inferred) {
            open = true;
        };
        if (inferredReturn(f)) open = true;
    }
    if (!open) return;

    var last: Infer = .{};
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        var scratch: ast.Diags = .{};
        var inf: Infer = .{};
        run(file, cfg, &scratch, &inf);
        var changed = false;
        for (file.fns) |f| for (f.params, 0..) |*p, i| {
            if (!u.eql(p.ty, "?")) continue;
            if (inf.find(f.name, i)) |v| if (v.clash == null) {
                p.ty = v.ty;
                changed = true;
            };
        };
        // `? name(...)`: the type of the values it returns
        for (file.fns) |*f| if (inferredReturn(f.*)) {
            if (inf.find(f.name, ret_idx)) |v| if (v.clash == null) {
                const may_be_null = inf.find(f.name, ret_null_idx) != null and v.ty[0] != '?';
                f.ret_type = if (may_be_null) u.fmt("?{s}", .{v.ty}) else v.ty;
                changed = true;
            };
        };
        last = inf;
        if (!changed) break;
    }
    for (file.fns) |f| for (f.params, 0..) |p, i| {
        if (!u.eql(p.ty, "?")) continue;
        var why: []const u8 = "no call gives it a value whose type is known";
        if (last.find(f.name, i)) |v| if (v.clash) |other| {
            why = u.fmt("it is given `{s}` on {s} but `{s}` on {s}", .{ v.ty, ast.at(v.line), other, ast.at(v.clash_line) });
        };
        d.err("E033", p.line, p.col, u.fmt("can't tell the type of parameter `{s}` of `{s}`: {s}. Write the type: `Type {s}`", .{ p.name, f.name, why, p.name }));
    };
    for (file.fns) |*f| if (inferredReturn(f.*)) {
        // nothing is returned: the function returns nothing
        if (!returnsSomething(f.body)) {
            f.ret_type = null;
            continue;
        }
        var why: []const u8 = "no `<- value;` in it has a type that is known";
        if (last.find(f.name, ret_idx)) |v| if (v.clash) |other| {
            why = u.fmt("it returns `{s}` on {s} but `{s}` on {s}", .{ v.ty, ast.at(v.line), other, ast.at(v.clash_line) });
        };
        d.err("E033", f.line, f.col, u.fmt("can't tell what `{s}` returns: {s}. Write the type: `Type {s}(...)`", .{ shownName(f.*), why, f.method orelse f.name }));
    };
}

/// `? name(...) {`: the return type is taken from the values it returns.
fn inferredReturn(f: ast.Fn) bool {
    const t = f.ret_type orelse return false;
    return u.eql(t, "?");
}

/// Does some `<- value;` in these statements (or the blocks in them) return a value?
fn returnsSomething(stmts: []const ast.Stmt) bool {
    for (stmts) |s| switch (s) {
        .ret => |r| if (r.value != null) return true,
        .@"while" => |w| if (returnsSomething(w.body)) return true,
        .@"for" => |f| if (returnsSomething(f.body)) return true,
        .intent => |it| if (returnsSomething(it.children)) return true,
        .@"defer" => |d| if (returnsSomething(d.body)) return true,
        .@"if" => |f| if (returnsSomething(f.then) or (f.else_body != null and returnsSomething(f.else_body.?))) return true,
        .match => |m| for (m.cases) |c| if (returnsSomething(c.body)) return true,
        else => {},
    };
    return false;
}

fn run(file: ast.File, cfg: Config, d: *ast.Diags, infer: ?*Infer) void {
    var c = newChecker(file, cfg, d);
    c.infer = infer;

    // E007: duplicates
    for (file.fns, 0..) |f, i| {
        for (file.fns[0..i]) |g| {
            if (!u.eql(f.name, g.name)) continue;
            if (f.method != null and g.method != null) {
                d.err("E007", f.line, f.col, u.fmt("class `{s}` already has a method `{s}` ({s})", .{ f.params[0].ty, f.method.?, ast.at(g.line) }));
            } else d.err("E007", f.line, f.col, u.fmt("function `{s}` is already defined on {s}", .{ f.name, ast.at(g.line) }));
        }
        for (f.params, 0..) |p, j| {
            for (f.params[0..j]) |q| {
                if (u.eql(p.name, q.name)) d.err("E007", p.line, p.col, u.fmt("parameter `{s}` appears twice in `{s}`", .{ p.name, f.name }));
            }
            if (file.findLet(p.name) != null) d.err("E007", p.line, p.col, u.fmt("parameter `{s}` of `{s}` has the same name as a global", .{ p.name, f.name }));
            if (!p.inferred) _ = checkType(&c, p.ty, p.line, p.col);
            if (p.default) |dv| {
                if (!isConstant(&c, dv)) {
                    d.err("E026", p.line, p.col, u.fmt("the default of parameter `{s}` of `{s}` must be a constant (computable while compiling, no calls)", .{ p.name, shownName(f) }));
                } else if (!u.eql(p.ty, "?")) if (exprType(&c, dv, p.line, p.col)) |got| if (!fits(p.ty, got, dv)) {
                    d.err("E014", p.line, p.col, u.fmt("parameter `{s}` of `{s}` is `{s}`, but its default `{s}` is `{s}`{s}", .{ p.name, shownName(f), p.ty, dv.text, got, mismatchHint(p.ty, got) }));
                };
            }
        }
        if (f.ret_type) |rt| if (!u.eql(rt, "?")) {
            _ = checkType(&c, rt, f.line, f.col);
        };
    }
    for (file.lets, 0..) |l, i| {
        for (file.lets[0..i]) |m| {
            if (u.eql(l.name, m.name)) d.err("E007", l.line, l.col, u.fmt("the global `{s}` is already declared on {s}", .{ l.name, ast.at(m.line) }));
        }
        checkWords(&c, l.desc orelse "", l.line, l.col);
    }

    checkDecls(&c);
    checkAttrDupes(&c, file.attrs);
    for (file.attrs) |a| {
        if (a.value.len == 0) d.warn("W106", a.line, a.col, u.fmt("attribute `~ {s}` has no value", .{a.key}));
        checkSpelling(&c, a.value, a.line, a.col + @as(u32, @intCast(3 + a.key.len)));
        // a mood shapes what the AI writes after it in the file (`|`, `@`, `§`): there must be some
        const end: u32 = if (ast.sourceOf(a.line)) |s| s.base + s.count else std.math.maxInt(u32);
        var after = false;
        for (file.fns) |f| after = after or (f.line > a.line and f.line <= end and ast.hasAiLine(f.body));
        for (file.types) |t| after = after or (t.line > a.line and t.line <= end and t.desc != null);
        for (file.fills) |fl| after = after or (fl.line > a.line and fl.line <= end);
        for (ast.filled_lines.items) |fl| after = after or (fl > a.line and fl <= end);
        if (!after) d.err("E053", a.line, a.col, u.fmt("`~ {s} {s}` sets the mood of what the AI writes after it in the file, but no `|`, `@` or `§` line comes after it: move it above one", .{ a.key, a.value }));
    }

    var has_main = false;
    c.in_fn = true;
    for (file.fns) |*f| {
        if (u.eql(f.name, "main")) {
            has_main = true;
            checkMain(d, f.*);
        }
        if (f.is_extern) {
            checkExtern(&c, f.*);
            continue;
        }
        c.f = f;
        c.has_value_return = false;
        c.self_wasted = false;
        for (f.params) |p| {
            // a parameter whose type isn't known yet has no type: nothing is checked against it
            // a parameter is the function's own copy, unless it is written `int x::`
            u.append(Local, &c.scope, .{ .name = p.name, .ty = if (u.eql(p.ty, "?")) null else p.ty, .line = p.line, .col = p.col, .is_param = true, .mutable = !p.is_const, .is_const = p.is_const });
        }
        checkBlock(&c, f.body);
        checkFnLogic(&c, f.*);
        c.popScope(0);

        if (f.returnsValue() and !inferredReturn(f.*) and !c.has_value_return) {
            d.err("E005", f.line, f.col, u.fmt("`{s}` returns `{s}` but never does: return a value with `<- value;`", .{ f.name, f.ret_type.? }));
        }
    }
    for (file.lets, 0..) |l, i| {
        if (!c.lets_used[i]) d.warn("W108", l.line, l.col, u.fmt("the global `{s}` is never used", .{l.name}));
    }
    // W120: a function the program can never run is left out of the output
    if (infer == null and has_main and cfg.kind == .exe) {
        const live = reach.liveFns(file, false);
        for (file.fns, 0..) |f, i| if (!live[i]) {
            d.warn("W120", f.line, f.col, u.fmt("{s} `{s}` is never called, so it is left out of the program (and costs no tokens); call it, give it a `law`, or delete it", .{ if (f.method != null) "method" else "function", shownName(f) }));
        };
    }
    // a program without `main` can't be built: say so here, not in the target compiler's words
    if (!has_main and cfg.kind == .exe) {
        const empty = file.fns.len == 0 and file.lets.len == 0 and file.types.len == 0 and file.consts.len == 0;
        if (empty) {
            d.err("E047", 1, 1, u.fmt("`{s}` is empty: a program starts at `main {{ ... }}`, as in `main {{ print(\"Hello, world!\"); }}`", .{file.path}));
        } else {
            d.err("E047", 1, 1, "no `main`: the program has no entry point; add `main { ... }` (a library sets `kind = lib` in .yumconfig)");
        }
    }
}

fn checkBlock(c: *Checker, stmts: []const ast.Stmt) void {
    const mark = c.scope.items.len;
    defer c.popScope(mark);

    // What made the rest of this block unreachable, if anything.
    var after_return = false;
    var after_what: []const u8 = "a returned value";
    var after_never: ?[]const u8 = null;
    var after_endless: ?[]const u8 = null;
    var reported = false;

    // the rest of the block after `<-` or a `never` call never runs
    var in_dead = false;
    defer if (in_dead) {
        c.dead -= 1;
    };
    for (stmts, 0..) |s, si| {
        if (!in_dead and (after_return or after_never != null)) {
            in_dead = true;
            c.dead += 1;
        }
        if (!reported and s != .attr) {
            if (after_return) {
                c.d.warn("W105", s.line(), s.col(), u.fmt("this comes after {s} and will never run", .{after_what}));
                reported = true;
            } else if (after_never) |name| {
                c.d.err("E008", s.line(), s.col(), u.fmt("this comes after `{s}()`, which never returns, so it can never run", .{name}));
                reported = true;
            } else if (after_endless) |name| {
                c.d.warn("W107", s.line(), s.col(), u.fmt("this comes after `{s}()`, which looks like an endless loop, so it may never run; give it the return type `never` or move this line into it", .{ name }));
                reported = true;
            }
        }

        switch (s) {
            .intent => |it| {
                if (it.text.len == 0) {
                    c.d.err("E011", it.line, it.col, "empty `|` line: say what should happen");
                } else {
                    const tc = if (it.text_col > 0) it.text_col else it.col + 2;
                    checkWords(c, it.text, it.line, tc);
                    checkTicks(c, it.text, it.line, tc);
                    c.useWords(it.text);
                }
                if (it.has_block) c.loop_depth += 1;
                checkBlock(c, it.children);
                if (it.has_block) c.loop_depth -= 1;
            },
            .hint => |h| {
                if (h.text.len > 0) {
                    checkWords(c, h.text, h.line, h.text_col);
                    checkTicks(c, h.text, h.line, h.text_col);
                    c.useWords(h.text);
                }
            },
            .explicit => |e| {
                if (e.lang) |lang| {
                    if (!u.eql(lang, c.cfg.target)) {
                        c.d.err("E009", e.line, e.col, u.fmt("`explicit {s}` code can't be used when the target is `{s}` (set in .yumconfig)", .{ lang, c.cfg.target }));
                    }
                }
                c.useWords(e.raw);
            },
            .ret => |r| {
                // a value alone on a line returns only from the last line of the function
                if (r.implicit and !(c.in_fn and stmts.ptr == c.f.body.ptr and si == stmts.len - 1)) {
                    const v = r.value.?;
                    _ = exprType(c, v, r.line, r.col);
                    c.d.err("E012", r.line, r.col, u.fmt("`{s}` alone on a line does nothing: only the last line of a function returns its value. Return it here with `<- {s};`, or discard it with `_ = {s};`", .{ v.text, v.text, v.text }));
                    continue;
                }
                if (c.in_defer > 0) c.d.err("E050", r.line, r.col, "a `defer` runs while its block is being left, so it can't return (`<-`) itself");
                checkReturn(c, r);
                after_return = true;
                if (r.value == null) after_what = "`<-`";
            },
            .@"defer" => |df| {
                // runs when the block ends: it can't leave the block, or the loop around it
                c.in_defer += 1;
                const loops = c.loop_depth;
                c.loop_depth = 0;
                checkBlock(c, df.body);
                c.loop_depth = loops;
                c.in_defer -= 1;
            },
            .call => {
                // `hero.heal(5)` becomes `Hero_heal(hero, 5)` here, for good
                const cp = &@constCast(stmts)[si].call;
                if (methodCall(c, cp) == .bad) continue;
                fillDefaults(c, cp);
                const call = cp.*;
                // the last line of a function that returns a value: a call there is what it returns
                if (c.in_fn and stmts.ptr == c.f.body.ptr and si == stmts.len - 1 and (c.f.returnsValue() or inferredReturn(c.f.*))) {
                    if (c.file.findFn(call.name)) |callee| if (callee.returnsValue() or inferredReturn(callee.*)) {
                        const callp = u.gpa.create(ast.Call) catch u.oom();
                        callp.* = call;
                        const r: ast.Ret = .{ .value = .{ .kind = .call, .text = callText(c.file, call), .call = callp }, .line = call.line, .col = call.col, .implicit = true };
                        @constCast(stmts)[si] = .{ .ret = r };
                        checkReturn(c, r);
                        after_return = true;
                        continue;
                    };
                }
                checkCall(c, call);
                if (c.file.findFn(call.name)) |callee| {
                    // E012: a returned value must be used, returned or discarded
                    if (callee.returnsValue()) {
                        const shown = callText(c.file, call);
                        c.d.err("E012", call.line, call.col, u.fmt("the `{s}` returned by `{s}` is ignored; use it (`result := {s}`), return it (`<- {s};`) or discard it (`_ = {s}`)", .{ callee.ret_type.?, shown, shown, shown, shown }));
                    }
                    if (callee.isNever()) {
                        after_never = call.name;
                    } else if (looksEndless(callee.body)) {
                        after_endless = call.name;
                    }
                } else if (ast.isValueBuiltin(call.name) or std.mem.indexOfScalar(u8, call.name, '.') != null) {
                    c.d.err("E012", call.line, call.col, u.fmt("the value of `{s}({s})` is ignored; use it or discard it with `_ = ...`", .{ call.name, argText(call) }));
                }
            },
            .bind => |b| checkBind(c, b),
            .@"while" => |w| checkWhile(c, w),
            .@"for" => |f| checkFor(c, f),
            .@"break", .@"continue" => |j| {
                const what = if (s == .@"break") "`X`" else "`U`";
                if (c.loop_depth == 0 and c.in_defer > 0) {
                    c.d.err("E050", j.line, j.col, u.fmt("a `defer` runs while its block is being left, so it can't leave a loop ({s}) itself", .{what}));
                } else if (c.loop_depth == 0) c.d.err("E031", j.line, j.col, u.fmt("{s} outside a loop", .{what}));
                after_return = true;
                after_what = what;
            },
            .assign => |a| checkAssign(c, a),
            .match => |m| checkMatch(c, m),
            .attr => |a| {
                if (a.value.len == 0) c.d.warn("W106", a.line, a.col, u.fmt("attribute `~ {s}` has no value", .{a.key}));
                checkSpelling(c, a.value, a.line, a.col + @as(u32, @intCast(3 + a.key.len)));
                // a mood shapes what the AI writes after it in its block (`|`, `@`, `§`): there must be some
                // (a file's moods put in front of each of its functions are checked with the file)
                const own = !c.in_fn or a.line >= c.f.line;
                if (own and !ast.hasAiLine(stmts[si + 1 ..])) c.d.err("E053", a.line, a.col, u.fmt("`~ {s} {s}` sets the mood of what the AI writes after it in this block, but no `|`, `@` or `§` line comes after it: move it above one", .{ a.key, a.value }));
            },
            .law => |l| {
                checkLaw(c, l);
                c.useWords(l.text);
            },
            .@"if" => |f| checkIf(c, f),
        }
    }
}

fn argText(call: ast.Call) []const u8 {
    var s: u.Str = .empty;
    for (call.args, 0..) |a, i| {
        if (i > 0) u.put(&s, ", ");
        u.put(&s, a.text);
    }
    return s.items;
}

/// A call as the source writes it: `hero.heal(5)` for a method (which is
/// called as `Hero_heal(hero, 5)` once checked), `name(args)` otherwise.
fn callText(file: ast.File, call: ast.Call) []const u8 {
    if (file.findFn(call.name)) |f| if (f.method) |m| if (call.args.len > 0) {
        var rest = call;
        rest.args = call.args[1..];
        return u.fmt("{s}.{s}({s})", .{ call.args[0].text, m, argText(rest) });
    };
    return u.fmt("{s}({s})", .{ call.name, argText(call) });
}

/// How a function is named in a message: `hero.heal` style for a method.
fn shownName(f: ast.Fn) []const u8 {
    if (f.method) |m| return u.fmt("{s}.{s}", .{ f.params[0].ty, m });
    return f.name;
}

/// Does `e` call anything? A call may change the object it is given.
fn hasCall(e: ast.Expr) bool {
    return switch (e.kind) {
        .call => true,
        .struct_lit => for (e.fields) |fi| {
            if (hasCall(fi.value)) break true;
        } else false,
        .list => for (e.items) |it| {
            if (hasCall(it)) break true;
        } else false,
        .binary, .unary, .index, .field => (e.lhs != null and hasCall(e.lhs.?.*)) or (e.rhs != null and hasCall(e.rhs.?.*)),
        .string, .int, .float, .boolean, .null_lit, .ident => false,
    };
}

/// Is the code being checked a method of the class `class`? Only there may
/// its `priv` fields and methods be used.
fn insideClass(c: *Checker, class: []const u8) bool {
    return c.in_fn and c.f.method != null and u.eql(c.f.params[0].ty, class);
}

/// `f(1)` where `f(int a, int b := 2)`: the parameters a call leaves out get
/// their defaults, as if the call had given them (`f(1, 2)` from here on).
fn fillDefaults(c: *Checker, call: *ast.Call) void {
    if (std.mem.indexOfScalar(u8, call.name, '.') != null) return;
    // `input()` asks with no prompt: `input("")`
    if (u.eql(call.name, "input") and call.args.len == 0 and c.file.findFn("input") == null) {
        const args = u.gpa.alloc(ast.Expr, 1) catch u.oom();
        args[0] = .{ .kind = .string, .text = "\"\"" };
        call.args = args;
        return;
    }
    const callee = c.file.findFn(call.name) orelse return;
    if (call.args.len >= callee.params.len) return;
    for (callee.params[call.args.len..]) |p| if (p.default == null) return;
    const args = u.gpa.alloc(ast.Expr, callee.params.len) catch u.oom();
    @memcpy(args[0..call.args.len], call.args);
    for (callee.params[call.args.len..], call.args.len..) |p, i| args[i] = p.default.?;
    call.args = args;
}

const MethodCall = enum { no, yes, bad };

/// `obj.method(args)`: when `obj` is an object, the call becomes a call of
/// the method's function with the object as its first argument, `self`:
/// `hero.heal(5)` is `Hero_heal(hero, 5)` from here on, for every later pass.
/// `no`: not a method call (`Loot.coins(3)`, `abc.triangle(5)`); `bad`: it
/// was meant as one, and what is wrong with it has been reported.
fn methodCall(c: *Checker, call: *ast.Call) MethodCall {
    const recv = call.recv orelse return .no;
    const dot = std.mem.lastIndexOfScalar(u8, call.name, '.') orelse return .no;
    const mname = call.name[dot + 1 ..];
    if (recv.kind == .ident) {
        // `Loot.coins(3)`: a union value; an unknown name is reported as an unknown function
        if (ast.findType(c.file, recv.text) != null) return .no;
        if (c.lookup(recv.text) == null and c.letIndex(recv.text) == null and ast.findConst(c.file, recv.text) == null) return .no;
    }
    const t = baseType(exprType(c, recv.*, call.line, call.col) orelse {
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return .bad;
    });
    if (optPayload(t)) |p| if (ast.isClass(p)) {
        c.d.err("E052", call.line, call.col, u.fmt("`{s}` may be null: take the object out first (`if obj := {s} {{`, then `obj.{s}(...)`), or give it a default with `orelse`", .{ recv.text, recv.text, mname }));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return .bad;
    };
    if (!ast.isClass(t)) {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` is `{s}`, which has no methods: only an object of a `class` does", .{ recv.text, t }));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return .bad;
    }
    const m = ast.findMethod(c.file, t, mname) orelse {
        var hint: []const u8 = "";
        if (userType(c, t)) |td| if (td.field(mname) != null) {
            hint = u.fmt("; `{s}` is a field: `{s}.{s}`, without `(...)`", .{ mname, recv.text, mname });
        };
        if (hint.len == 0) {
            var best: ?[]const u8 = null;
            for (c.file.fns) |f| if (f.method) |fm| if (u.eql(f.params[0].ty, t) and (spell.oneEdit(mname, fm) or spell.oneEdit(fm, mname))) {
                best = fm;
            };
            if (best) |b| hint = u.fmt("; did you mean `{s}`?", .{b});
        }
        c.d.err("E002", call.line, call.col, u.fmt("class `{s}` has no method `{s}`{s}", .{ t, mname, hint }));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return .bad;
    };
    const args = u.gpa.alloc(ast.Expr, call.args.len + 1) catch u.oom();
    args[0] = recv.*;
    @memcpy(args[1..], call.args);
    call.name = m.name;
    call.args = args;
    call.recv = null;
    return .yes;
}

// ---- types --------------------------------------------------------------------

fn baseType(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

/// The `T` of `?T` (a value that may be null), or null when `t` isn't optional.
fn optPayload(t: []const u8) ?[]const u8 {
    const b = baseType(t);
    return if (b.len > 1 and b[0] == '?') b[1..] else null;
}

/// Element type of `[T]`, or null.
fn listElem(t: []const u8) ?[]const u8 {
    const b = baseType(t);
    if (b.len >= 2 and b[0] == '[' and b[b.len - 1] == ']') return u.trim(b[1 .. b.len - 1]);
    return null;
}

/// Strict: the types must be the same, except that `int` (any integer) fits a
/// specific integer type and the other way round. (`!T` and `T` count as the
/// same here; whether failures are handled is checked separately.)
fn compatible(want: []const u8, got: []const u8) bool {
    const w = baseType(want);
    const g = baseType(got);
    if (u.eql(w, g)) return true;
    // `?T` takes a T, a `?T`, and `null`; a `?T` doesn't fit where a plain T is wanted
    if (optPayload(w)) |wp| {
        if (u.eql(g, "null")) return true;
        return compatible(wp, optPayload(g) orelse g);
    }
    if (u.eql(g, "null")) return false;
    if (ast.isInt(w) and ast.isInt(g) and (u.eql(w, "int") or u.eql(g, "int"))) return true;
    // `[]` (an empty list literal) fits any list
    if (u.eql(g, "[]") and listElem(w) != null) return true;
    // the items of two lists must have the very same type: a list isn't converted
    if (listElem(w)) |we| if (listElem(g)) |ge| return u.eql(baseType(we), baseType(ge)) or (listElem(we) != null and compatible(we, ge));
    return false;
}

fn isIntLiteral(e: ast.Expr) bool {
    if (e.kind == .int) return true;
    return e.kind == .unary and u.eql(e.op, "-") and isIntLiteral(e.lhs.?.*);
}

fn isNumberLiteral(e: ast.Expr) bool {
    if (e.kind == .int or e.kind == .float) return true;
    return e.kind == .unary and u.eql(e.op, "-") and isNumberLiteral(e.lhs.?.*);
}

/// Does expression `e` of type `got` fit where `want` is expected? Strict,
/// except that an integer literal like `3` may be used as a float, and a list
/// of integer literals as a list of any number type.
fn fits(want: []const u8, got: []const u8, e: ast.Expr) bool {
    if (compatible(want, got)) return true;
    if (optPayload(want)) |p| return fits(p, optPayload(got) orelse got, e);
    if (u.eql(baseType(want), "float") and ast.isInt(got) and isIntLiteral(e)) return true;
    if (e.kind == .list and e.items.len > 0) if (listElem(want)) |el| {
        if (!isNumeric(el)) return false;
        for (e.items) |it| if (!isIntLiteral(it)) return false;
        return true;
    };
    return false;
}

fn mismatchHint(want: []const u8, got: []const u8) []const u8 {
    const w = baseType(want);
    const g = baseType(got);
    if (optPayload(g)) |p| if (compatible(w, p)) return " (it may be null: give it a default with `orelse`)";
    if (u.eql(w, "float") and ast.isInt(g)) return " (convert it with `float(...)`)";
    if (ast.isInt(w) and u.eql(g, "float")) return u.fmt(" (convert it with `{s}(...)`, which truncates)", .{w});
    if (ast.isInt(w) and ast.isInt(g)) return u.fmt(" (two specific integer types don't mix; convert it with `{s}(...)`)", .{w});
    return "";
}

fn isNumeric(t: []const u8) bool {
    return ast.isInt(t) or u.eql(baseType(t), "float");
}

/// An integer and a float: they may be compared (`xp >= 4*level^1.5`), the
/// integer as a float. Nothing else mixes them.
fn intAndFloat(a: []const u8, b: []const u8) bool {
    return (ast.isInt(a) and u.eql(baseType(b), "float")) or (ast.isInt(b) and u.eql(baseType(a), "float"));
}

fn isBool(t: []const u8) bool {
    return u.eql(baseType(t), "bool");
}

fn isOneOf(op: []const u8, ops: []const []const u8) bool {
    for (ops) |o| if (u.eql(op, o)) return true;
    return false;
}

const builtin_types = [_][]const u8{ "int", "float", "bool", "str", "void", "never" } ++ ast.sized_ints;

/// E020: is `t` a type that exists? Reports and returns false if not.
fn checkType(c: *Checker, t: []const u8, line: u32, col: u32) bool {
    var b = baseType(t);
    if (ast.pointee(b)) |p| return checkType(c, p, line, col);
    if (optPayload(b)) |p| return checkType(c, p, line, col);
    if (listElem(b)) |e| b = e;
    if (b.len > 0 and (b[0] == '!' or b[0] == '[' or b[0] == '?')) return checkType(c, b, line, col);
    for (builtin_types) |bt| if (u.eql(b, bt)) return true;
    if (ast.findType(c.file, b) != null) return true;
    c.d.err("E020", line, col, u.fmt("unknown type `{s}`; types are int, i8..i64, u8..u64, float, bool, str, [T], !T, or a struct, enum or union you declare", .{b}));
    return false;
}

fn userType(c: *Checker, t: []const u8) ?*const ast.TypeDecl {
    return ast.findType(c.file, baseType(t));
}

/// The type of `a op b` for two numbers. Reports E014 when they can't be mixed.
fn numberMeet(c: *Checker, op: []const u8, l: ast.Expr, lt: []const u8, r: ast.Expr, rt: []const u8, line: u32, col: u32) []const u8 {
    if (ast.unify(lt, rt)) |t| return t;
    const a = baseType(lt);
    const b = baseType(rt);
    // an int literal next to a float is fine: 2 * speed
    if ((isIntLiteral(l) and u.eql(b, "float")) or (isIntLiteral(r) and u.eql(a, "float"))) return "float";
    // two integer types: the smaller one if the result provably fits it, else the type that holds both
    if (ast.isInt(a) and ast.isInt(b)) {
        const m = ast.mixInts(c.file, op, l, a, r, b, .{ .ctx = c, .f = peekCb });
        if (m.widened) c.d.warn("W123", line, col, u.fmt("`{s} {s} {s}` mixes `{s}` and `{s}`, so it is worked out as `{s}`", .{ l.text, op, r.text, a, b, m.ty }));
        return m.ty;
    }
    const int_side = if (ast.isInt(a)) l else r;
    c.d.err("E014", line, col, u.fmt("`{s}` mixes `{s}` and `{s}`; convert `{s}` with `float(...)` (Yum never converts between integers and floats silently)", .{ op, a, b, int_side.text }));
    return "float";
}

/// Builtin functions, when no user function has the same name.
fn builtinCall(c: *Checker, call: ast.Call) ?[]const u8 {
    const names = [_][]const u8{ "float", "int", "len", "print", "append", "min", "max", "abs", "assert", "str", "free", "destroy", "rand", "factorial" } ++ ast.sized_ints ++ ast.math_fns;
    var is_builtin = false;
    for (names) |n| if (u.eql(call.name, n)) {
        is_builtin = true;
    };
    const file_b = ast.findFileBuiltin(call.name);
    const text_b = ast.findTextBuiltin(call.name);
    const list_b = ast.isListMutator(call.name) and !u.eql(call.name, "append");
    if ((!is_builtin and file_b == null and text_b == null and !list_b) or c.file.findFn(call.name) != null) return null;
    const name = call.name;
    if (file_b) |fb| return fileBuiltinCall(c, call, fb);
    if (list_b) return listBuiltinCall(c, call);
    if (text_b) |tb| {
        // contains(list, value) and find(list, value) search a list
        if ((u.eql(name, "contains") or u.eql(name, "find")) and call.args.len > 0 and call.args[0].kind != .string) {
            if (peekType(c, call.args[0])) |t| if (listElem(t) != null) return listBuiltinCall(c, call);
        }
        return textBuiltinCall(c, call, tb);
    }
    if (u.eql(name, "free") or u.eql(name, "destroy")) {
        // `free obj;` gives the object's memory back; `destroy obj;` also that of every object it reaches
        if (call.args.len != 1) {
            c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 object but got {d}: write `{s} obj;`", .{ name, call.args.len, name }));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return "void";
        }
        const a = call.args[0];
        const t = baseType(exprType(c, a, call.line, call.col) orelse return "void");
        if (!ast.isClass(t) and !ast.isOptClass(t)) {
            c.d.err("E051", call.line, call.col, u.fmt("`{s}` gives back the memory of an object (of a `class`), but `{s}` is `{s}`{s}", .{ name, a.text, t, if (listElem(t) != null or userType(c, t) != null) ": a value like this is freed with the object that holds it" else "" }));
        }
        return "void";
    }
    if (u.eql(name, "str")) {
        // str(x): what `print` would show for x
        if (call.args.len != 1) {
            c.d.err("E003", call.line, call.col, u.fmt("`str` takes 1 argument but got {d}", .{call.args.len}));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return "str";
        }
        const t = exprType(c, call.args[0], call.line, call.col) orelse return "str";
        const printable = u.eql(baseType(t), "str") or isNumeric(t) or isBool(t) or (if (userType(c, t)) |td| td.kind == .@"enum" else false);
        if (!printable) c.d.err("E014", call.line, call.col, u.fmt("`str` turns a number, bool or enum value into text, but `{s}` is `{s}`", .{ call.args[0].text, t }));
        return "str";
    }
    if (u.eql(name, "append")) {
        // append(list, value): the list must be a variable or a global (or a field of one)
        if (call.args.len != 2) {
            c.d.err("E003", call.line, call.col, u.fmt("`append` takes 2 arguments (list, value) but got {d}", .{call.args.len}));
            return "void";
        }
        const list = call.args[0];
        const lt = exprType(c, list, call.line, call.col);
        const vt = exprType(c, call.args[1], call.line, call.col);
        if (ast.rootName(list)) |root| {
            if (c.lookup(root)) |loc| {
                if (!loc.mutable and !throughObject(c, list)) c.d.err("E024", call.line, call.col, u.fmt("can't append to `{s}`: `{s}` is {s}", .{ list.text, root, whyFixed(loc.*) }));
            }
        } else c.d.err("E024", call.line, call.col, u.fmt("`append` needs a list variable, not `{s}`", .{list.text}));
        if (lt) |t| {
            if (listElem(t)) |el| {
                if (vt) |v| if (!fits(el, v, call.args[1])) c.d.err("E014", call.line, call.col, u.fmt("`{s}` holds `{s}`, but `{s}` is `{s}`{s}", .{ list.text, el, call.args[1].text, v, mismatchHint(el, v) }));
            } else c.d.err("E014", call.line, call.col, u.fmt("`append` needs a list, but `{s}` is `{s}`", .{ list.text, t }));
        }
        return "void";
    }
    if (u.eql(name, "print")) {
        // print(a, b, ...): values separated by spaces, then a new line
        for (call.args) |a| {
            const t = exprType(c, a, call.line, call.col) orelse continue;
            const printable = u.eql(baseType(t), "str") or isNumeric(t) or isBool(t) or
                (if (userType(c, t)) |td| td.kind == .@"enum" else false);
            if (!printable) c.d.err("E014", call.line, call.col, u.fmt("`print` shows str, numbers, bool and enum values, but `{s}` is `{s}`; {s}", .{ a.text, t, if (ast.pointee(t) != null) u.fmt("print what it points at, `*{s}`", .{a.text}) else "print its fields" }));
        }
        return "void";
    }
    if (u.eql(name, "min") or u.eql(name, "max")) {
        if (call.args.len != 2) {
            c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 2 arguments but got {d}", .{ name, call.args.len }));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return null;
        }
        const at = exprType(c, call.args[0], call.line, call.col);
        const bt = exprType(c, call.args[1], call.line, call.col);
        for ([_]?[]const u8{ at, bt }, call.args) |t, a| {
            if (t) |tt| if (!isNumeric(tt)) {
                c.d.err("E014", call.line, call.col, u.fmt("`{s}` compares numbers, but `{s}` is `{s}`", .{ name, a.text, tt }));
                return null;
            };
        }
        return numberMeet(c, name, call.args[0], at orelse return null, call.args[1], bt orelse return null, call.line, call.col);
    }
    if (u.eql(name, "factorial")) {
        // `n!`: an integer in, the same integer type out
        if (call.args.len != 1) {
            c.d.err("E003", call.line, call.col, u.fmt("`factorial` takes 1 argument but got {d}", .{call.args.len}));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return "int";
        }
        const t = exprType(c, call.args[0], call.line, call.col) orelse return "int";
        if (!ast.isInt(t)) {
            c.d.err("E014", call.line, call.col, u.fmt("a factorial needs an integer, but `{s}` is `{s}`", .{ call.args[0].text, t }));
            return "int";
        }
        return baseType(t);
    }
    if (u.eql(name, "rand")) {
        // rand(): a float in [0, 1); rand(n): 0 to n-1; rand(a, b): a to b (a float below b)
        if (call.args.len > 2) {
            c.d.err("E003", call.line, call.col, u.fmt("`rand` takes 0, 1 or 2 arguments (`rand()`, `rand(n)`, `rand(a, b)`) but got {d}", .{call.args.len}));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return "int";
        }
        if (call.args.len == 0) return "float";
        var out: ?[]const u8 = null;
        for (call.args) |a| {
            const t = exprType(c, a, call.line, call.col) orelse continue;
            if (!isNumeric(t)) {
                c.d.err("E014", call.line, call.col, u.fmt("`rand` needs numbers, but `{s}` is `{s}`", .{ a.text, t }));
                continue;
            }
            if (u.eql(baseType(t), "float")) {
                out = "float";
            } else if (out == null) out = baseType(t);
        }
        return out orelse "int";
    }
    if (ast.isMathFn(name)) {
        // sqrt(x), sin(x), ...: a number in, a float out; floor, ceil and round give an int
        const out: []const u8 = if (u.eql(name, "floor") or u.eql(name, "ceil") or u.eql(name, "round")) "int" else "float";
        if (call.args.len != 1) {
            c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 argument but got {d}", .{ name, call.args.len }));
            for (call.args) |a| _ = exprType(c, a, call.line, call.col);
            return out;
        }
        if (exprType(c, call.args[0], call.line, call.col)) |t| if (!isNumeric(t)) {
            c.d.err("E014", call.line, call.col, u.fmt("`{s}` needs a number, but `{s}` is `{s}`", .{ name, call.args[0].text, t }));
        };
        return out;
    }
    const result: []const u8 = if (u.eql(name, "float"))
 "float" else if (u.eql(name, "len")) "int" else if (u.eql(name, "assert")) "void" else name;
    if (call.args.len != 1) {
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 argument but got {d}", .{ name, call.args.len }));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return if (u.eql(name, "abs")) null else result;
    }
    const a = call.args[0];
    const t = exprType(c, a, call.line, call.col) orelse return if (u.eql(name, "abs")) null else result;
    if (u.eql(name, "assert")) {
        if (!isBool(t)) c.d.err("E014", call.line, call.col, u.fmt("`assert` needs a `bool`, but `{s}` is `{s}`", .{ a.text, t }));
        return "void";
    }
    if (u.eql(name, "len")) {
        if (!u.eql(baseType(t), "str") and listElem(t) == null) c.d.err("E014", call.line, call.col, u.fmt("`len` needs a `str` or a list, but `{s}` is `{s}`", .{ a.text, t }));
        return "int";
    }
    // abs and the conversions: float(x), int(x), u32(x), ...
    if (!isNumeric(t)) {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` needs a number, but `{s}` is `{s}`", .{ name, a.text, t }));
        return if (u.eql(name, "abs")) null else result;
    }
    return if (u.eql(name, "abs")) baseType(t) else result;
}

/// `read_file(path)`, `write_file(path, text)`, ...: str arguments, and the
/// caller must be able to fail when the builtin can (E028).
/// The type of `e`, without reporting what is wrong with it (the caller
/// checks it again, with messages).
fn peekCb(ctx: *anyopaque, e: ast.Expr) ?[]const u8 {
    const c: *Checker = @ptrCast(@alignCast(ctx));
    return peekType(c, e);
}

fn peekType(c: *Checker, e: ast.Expr) ?[]const u8 {
    const n = c.d.list.items.len;
    const t = exprType(c, e, 0, 0);
    c.d.list.shrinkRetainingCapacity(n);
    return t;
}

/// The list builtins besides `append`: `remove(list, i)`, `insert(list, i, v)`,
/// `pop(list)`, `clear(list)`, `reverse(list)`, `sort(list)`, and
/// `contains(list, v)` / `find(list, v)` when the first argument is a list.
fn listBuiltinCall(c: *Checker, call: ast.Call) ?[]const u8 {
    const name = call.name;
    const search = u.eql(name, "contains") or u.eql(name, "find");
    const want: usize = if (u.eql(name, "insert")) 3 else if (u.eql(name, "remove") or search) 2 else 1;
    const result: ?[]const u8 = if (u.eql(name, "contains")) "bool" else if (u.eql(name, "find")) "?int" else if (u.eql(name, "pop")) null else "void";
    if (call.args.len != want) {
        const shape = if (want == 3) "(list, index, value)" else if (search) "(list, value)" else if (want == 2) "(list, index)" else "(list)";
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes {d} argument(s) {s} but got {d}", .{ name, want, shape, call.args.len }));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return result;
    }
    const list = call.args[0];
    const lt = exprType(c, list, call.line, call.col);
    var rest: [2]?[]const u8 = .{ null, null };
    for (call.args[1..], 0..) |a, i| rest[i] = exprType(c, a, call.line, call.col);
    const el = if (lt) |t| listElem(t) else null;
    if (lt != null and el == null) {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` needs a list, but `{s}` is `{s}`", .{ name, list.text, lt.? }));
        return result;
    }
    if (!search) {
        // the list is changed: it must be a variable or a global (or a field of one)
        if (ast.rootName(list)) |root| {
            if (c.lookup(root)) |loc| {
                if (!loc.mutable and !throughObject(c, list)) c.d.err("E024", call.line, call.col, u.fmt("`{s}` can't change `{s}`: `{s}` is {s}", .{ name, list.text, root, whyFixed(loc.*) }));
            }
        } else c.d.err("E024", call.line, call.col, u.fmt("`{s}` needs a list variable, not `{s}`", .{ name, list.text }));
    }
    const elem = el orelse return result;
    const simple = u.eql(elem, "str") or isNumeric(elem) or isBool(elem) or (if (userType(c, elem)) |td| td.kind == .@"enum" else false);
    if (u.eql(name, "remove") or u.eql(name, "insert")) {
        if (rest[0]) |t| if (!ast.isInt(baseType(t))) c.d.err("E014", call.line, call.col, u.fmt("the index of `{s}` must be an integer, but `{s}` is `{s}`", .{ name, call.args[1].text, t }));
    }
    if (u.eql(name, "insert") or search) {
        const vi: usize = if (search) 1 else 2;
        if (rest[vi - 1]) |v| if (!fits(elem, v, call.args[vi])) c.d.err("E014", call.line, call.col, u.fmt("`{s}` holds `{s}`, but `{s}` is `{s}`{s}", .{ list.text, elem, call.args[vi].text, v, mismatchHint(elem, v) }));
    }
    if (search and !simple) c.d.err("E014", call.line, call.col, u.fmt("`{s}` compares items, which works for numbers, str, bool and enum values, but `{s}` holds `{s}`; write a loop that compares fields", .{ name, list.text, elem }));
    if (u.eql(name, "sort") and !(u.eql(elem, "str") or isNumeric(elem))) c.d.err("E014", call.line, call.col, u.fmt("`sort` orders numbers and str, but `{s}` holds `{s}`", .{ list.text, elem }));
    if (u.eql(name, "pop")) return elem;
    return result;
}

/// A text builtin: `contains(s, part)`, `split(s, sep)`, ...
fn textBuiltinCall(c: *Checker, call: ast.Call, tb: ast.FileBuiltin) []const u8 {
    if (call.args.len != tb.params.len) {
        var want: u.Str = .empty;
        for (tb.params, 0..) |p, i| u.putf(&want, "{s}{s}", .{ if (i > 0) ", " else "", p });
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes {d} argument(s) ({s}) but got {d}", .{ tb.name, tb.params.len, want.items, call.args.len }));
    }
    for (call.args, 0..) |a, i| {
        const t = exprType(c, a, call.line, call.col) orelse continue;
        if (i >= tb.params.len) continue;
        if (!fits(tb.params[i], t, a)) c.d.err("E014", call.line, call.col, u.fmt("argument {d} of `{s}` is a `{s}`, but `{s}` is `{s}`{s}", .{ i + 1, tb.name, tb.params[i], a.text, t, if (u.eql(tb.params[i], "str") and (isNumeric(t) or isBool(t))) u.fmt(": write `str({s})`", .{a.text}) else "" }));
    }
    return tb.ret;
}

fn fileBuiltinCall(c: *Checker, call: ast.Call, fb: ast.FileBuiltin) []const u8 {
    if (call.args.len != fb.params.len) {
        const what = if (fb.params.len == 2) "2 arguments (path, text)" else "1 argument (path)";
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes {s} but got {d}", .{ fb.name, what, call.args.len }));
    }
    for (call.args, 0..) |a, i| {
        const t = exprType(c, a, call.line, call.col) orelse continue;
        if (i >= fb.params.len) continue;
        if (!fits(fb.params[i], t, a)) c.d.err("E014", call.line, call.col, u.fmt("`{s}` needs a `str` {s}, but `{s}` is `{s}`", .{ fb.name, if (i == 0) "path" else "text", a.text, t }));
    }
    if (c.in_fn and fb.ret[0] == '!') {
        const mine = c.f.ret_type orelse "";
        if (mine.len == 0 or mine[0] != '!') {
            c.d.err("E028", call.line, call.col, u.fmt("`{s}` can fail (`{s}`), so `{s}` must be able to fail too: give it the return type `!{s}`", .{ fb.name, fb.ret, c.f.name, baseType(c.f.ret_type orelse "void") }));
        }
    }
    return fb.ret;
}

/// Does changing `e` change an object it reaches through a reference
/// (`node.value`, `node.kids`) rather than the variable at its root? An
/// object can be changed through any name for it, a parameter or a constant too.
fn throughObject(c: *Checker, e: ast.Expr) bool {
    // `*p = 3` changes what `p` points at
    if (ast.isDeref(e)) return true;
    if (e.kind != .field and e.kind != .index) return false;
    const base = e.lhs.?.*;
    if (peekType(c, base)) |t| if (ast.isClass(baseType(t)) or ast.pointee(t) != null) return true;
    return throughObject(c, base);
}

/// Why a local can't be assigned.
fn whyFixed(l: Local) []const u8 {
    if (l.is_param and u.eql(l.name, "self")) return "the object the method was called on; change its fields instead (`self.field = ...`)";
    if (l.is_param) return u.fmt("a constant parameter (`{s}::`); drop the `::` to let the function change its own copy", .{l.name});
    if (l.is_loop) return "a loop variable";
    if (l.is_const) return "a constant (declared with `::`)";
    if (l.is_some) return u.fmt("the value taken out by `if {s} := ...`; copy it first: `my_{s} := {s}`", .{ l.name, l.name, l.name });
    return "bound by a `match` case";
}

/// `Type.variant(value)`: a union value.
fn unionCall(c: *Checker, call: ast.Call) ?[]const u8 {
    const dot = std.mem.indexOfScalar(u8, call.name, '.') orelse return null;
    const tname = call.name[0..dot];
    const vname = call.name[dot + 1 ..];
    const td = ast.findType(c.file, tname) orelse {
        c.d.err("E002", call.line, call.col, u.fmt("unknown function `{s}`", .{call.name}));
        return null;
    };
    if (td.kind != .@"union") {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` is a {s}; only union variants take a value like `{s}(...)`", .{ tname, @tagName(td.kind), call.name }));
        return null;
    }
    const v = td.field(vname) orelse {
        c.d.err("E022", call.line, call.col, u.fmt("union `{s}` has no variant `{s}`", .{ tname, vname }));
        return null;
    };
    const payload = v.ty orelse {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}.{s}` carries no value: write `{s}.{s}` without `(...)`", .{ tname, vname, tname, vname }));
        return tname;
    };
    if (call.args.len != 1) {
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes 1 value but got {d}", .{ call.name, call.args.len }));
        return tname;
    }
    if (exprType(c, call.args[0], call.line, call.col)) |got| if (!fits(payload, got, call.args[0])) {
        c.d.err("E014", call.line, call.col, u.fmt("`{s}` carries a `{s}`, but `{s}` is `{s}`{s}", .{ call.name, payload, call.args[0].text, got, mismatchHint(payload, got) }));
    };
    return tname;
}

/// Check an expression (names, calls, operator types) and return its static
/// type, or null when it can't be known.
fn exprType(c: *Checker, e: ast.Expr, line: u32, col: u32) ?[]const u8 {
    switch (e.kind) {
        .string => return "str",
        .int => return "int",
        .float => return "float",
        .boolean => return "bool",
        .null_lit => return "null",
        .ident => {
            if (ast.findType(c.file, e.text) != null) {
                c.d.err("E014", line, col, u.fmt("`{s}` is a type, not a value", .{e.text}));
                return null;
            }
            if (ast.findConst(c.file, e.text)) |k| return k.ty;
            if (!c.use(e.text)) {
                if (ast.isMathConst(e.text)) return "float";
                c.d.err("E010", line, col, u.fmt("unknown name `{s}`: not a parameter, local, global or constant", .{e.text}));
                return null;
            }
            if (c.lookup(e.text)) |l| return l.ty;
            if (c.file.findLet(e.text)) |l| return l.ty;
            return null;
        },
        .field => {
            const base = e.lhs.?.*;
            // `Color.red`, `Shape.empty`
            if (base.kind == .ident) if (ast.findType(c.file, base.text)) |td| {
                if (td.kind == .@"struct" or td.kind == .class) {
                    c.d.err("E014", line, col, u.fmt("`{s}` is a {s}; make one with `{s}{{ ... }}`", .{ td.name, @tagName(td.kind), td.name }));
                    return null;
                }
                const v = td.field(e.op) orelse {
                    c.d.err("E022", line, col, u.fmt("{s} `{s}` has no {s} `{s}`{s}", .{ @tagName(td.kind), td.name, if (td.kind == .@"enum") "value" else "variant", e.op, didYouMean(td.*, e.op) }));
                    return null;
                };
                if (v.ty) |payload| c.d.err("E014", line, col, u.fmt("`{s}.{s}` carries a `{s}`: write `{s}.{s}(value)`", .{ td.name, e.op, payload, td.name, e.op }));
                return td.name;
            };
            // a call that can fail is passed on with `try`, so its fields are those of the plain value
            const whole = baseType(exprType(c, base, line, col) orelse return null);
            // `p.hp` on a pointer `p` is the field of what it points at
            const bt = ast.pointee(whole) orelse whole;
            // `xs.len`, `name.len`: the length, the same as `len(xs)`
            if (u.eql(e.op, "len") and (u.eql(bt, "str") or (bt.len > 0 and bt[0] == '['))) return "int";
            if (optPayload(bt)) |p| if (ast.isClass(p)) {
                c.d.err("E052", line, col, u.fmt("`{s}` may be null: take the object out first (`if obj := {s} {{`, then `obj.{s}`), or give it a default with `orelse`", .{ base.text, base.text, e.op }));
                return null;
            };
            const td = userType(c, bt) orelse {
                c.d.err("E014", line, col, u.fmt("`{s}` is `{s}`, which has no fields", .{ base.text, bt }));
                return null;
            };
            if (td.kind != .@"struct" and td.kind != .class) {
                const how = if (td.kind == .@"union") "use `match` to get at a union's value" else "an enum value has no fields";
                c.d.err("E014", line, col, u.fmt("`{s}` is a {s} `{s}`: {s}", .{ base.text, @tagName(td.kind), td.name, how }));
                return null;
            }
            const f = td.field(e.op) orelse {
                const method = if (td.kind == .class and ast.findMethod(c.file, td.name, e.op) != null) u.fmt("; `{s}` is a method: call it, `{s}.{s}(...)`", .{ e.op, base.text, e.op }) else didYouMean(td.*, e.op);
                c.d.err("E021", line, col, u.fmt("{s} `{s}` has no field `{s}`{s}", .{ @tagName(td.kind), td.name, e.op, method }));
                return null;
            };
            if (f.is_priv and !insideClass(c, td.name)) {
                c.d.err("E045", line, col, u.fmt("field `{s}.{s}` is `priv`: only the methods of class `{s}` may use it", .{ td.name, f.name, td.name }));
            }
            return f.ty;
        },
        .struct_lit => {
            const td = ast.findType(c.file, e.op) orelse {
                c.d.err("E020", line, col, u.fmt("unknown type `{s}`", .{e.op}));
                return null;
            };
            if (td.kind != .@"struct" and td.kind != .class) {
                c.d.err("E014", line, col, u.fmt("`{s}{{ ... }}` needs a struct or a class, but `{s}` is a {s}", .{ e.op, e.op, @tagName(td.kind) }));
                return null;
            }
            // a record: its fields are what its values are
            if (td.anon) {
                for (e.fields, @constCast(td.fields)) |fi, *f| {
                    const got = exprType(c, fi.value, line, col) orelse continue;
                    if (u.eql(got, "[]") or u.eql(got, "null")) {
                        c.d.err("E014", line, col, u.fmt("can't tell the type of `{s}` in a record; give it a type first, as in a variable", .{fi.value.text}));
                        continue;
                    }
                    f.ty = got;
                }
                return td.name;
            }
            // `Hello{ "hi" }`: the values are the fields in the order they are declared
            if (e.fields.len > 0 and e.fields[0].name.len == 0) {
                if (e.fields.len > td.fields.len) {
                    c.d.err("E021", line, col, u.fmt("`{s}{{ ... }}` gives {d} values, but {s} `{s}` has {d} field(s)", .{ td.name, e.fields.len, @tagName(td.kind), td.name, td.fields.len }));
                    for (e.fields) |fi| _ = exprType(c, fi.value, line, col);
                    return td.name;
                }
                for (@constCast(e.fields), 0..) |*fi, i| fi.name = td.fields[i].name;
            }
            for (e.fields, 0..) |fi, i| {
                for (e.fields[0..i]) |prev| if (u.eql(prev.name, fi.name)) c.d.err("E007", line, col, u.fmt("field `{s}` is given twice", .{fi.name}));
                const f = td.field(fi.name) orelse {
                    c.d.err("E021", line, col, u.fmt("{s} `{s}` has no field `{s}`{s}", .{ @tagName(td.kind), td.name, fi.name, didYouMean(td.*, fi.name) }));
                    _ = exprType(c, fi.value, line, col);
                    continue;
                };
                if (f.is_priv and !insideClass(c, td.name)) {
                    c.d.err("E045", line, col, u.fmt("field `{s}.{s}` is `priv`: only the methods of class `{s}` may set it", .{ td.name, f.name, td.name }));
                }
                if (exprType(c, fi.value, line, col)) |got| if (!fits(f.ty.?, got, fi.value)) {
                    c.d.err("E014", line, col, u.fmt("field `{s}.{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ td.name, f.name, f.ty.?, fi.value.text, got, mismatchHint(f.ty.?, got) }));
                };
            }
            for (td.fields) |f| {
                if (f.default != null or listElem(f.ty.?) != null or f.ty.?[0] == '?') continue; // lists start empty, a `?T` as null
                var given = false;
                for (e.fields) |fi| if (u.eql(fi.name, f.name)) {
                    given = true;
                };
                // a field left out starts at its zero value; only an object has none
                if (!given and ast.isClass(baseType(f.ty.?))) c.d.err("E021", line, col, u.fmt("`{s}{{ ... }}` needs `{s}`: an object has no zero value (or make the field `?{s} {s}`)", .{ td.name, f.name, f.ty.?, f.name }));
                if (!given and ast.pointee(f.ty.?) != null) c.d.err("E021", line, col, u.fmt("`{s}{{ ... }}` needs `{s}`: a pointer has no zero value", .{ td.name, f.name }));
            }
            return td.name;
        },
        .index => {
            const bt = exprType(c, e.lhs.?.*, line, col);
            if (exprType(c, e.rhs.?.*, line, col)) |it| if (!ast.isInt(it)) {
                c.d.err("E014", line, col, u.fmt("an index must be an integer, but `{s}` is `{s}`", .{ e.rhs.?.text, it }));
            };
            const t = bt orelse return null;
            // `rec[1]`: the field in that place of a record
            if (ast.findType(c.file, baseType(t))) |td| if (td.anon) {
                const f = ast.recordField(c.file, baseType(t), e.rhs.?.*) orelse {
                    c.d.err("E014", line, col, u.fmt("a record is indexed by a place written out, from 0 to {d}: `{s}[0]`", .{ td.fields.len - 1, e.lhs.?.text }));
                    return null;
                };
                return f.ty;
            };
            return listElem(t) orelse {
                c.d.err("E014", line, col, u.fmt("only lists can be indexed, but `{s}` is `{s}`", .{ e.lhs.?.text, t }));
                return null;
            };
        },
        .list => {
            if (e.items.len == 0) return "[]";
            var elem: ?[]const u8 = null;
            for (e.items) |it| {
                const t = exprType(c, it, line, col) orelse continue;
                if (elem) |el| {
                    // `int` items take the specific integer type of the others
                    if (ast.unify(el, t)) |m| {
                        elem = if (listElem(el) != null) el else m;
                    } else if (!compatible(el, t)) c.d.err("E014", line, col, u.fmt("a list holds one type: `{s}` is `{s}`, but earlier items are `{s}`", .{ it.text, t, el }));
                } else elem = t;
            }
            return u.fmt("[{s}]", .{elem orelse return null});
        },
        .call => {
            const cp = e.call.?;
            if (methodCall(c, cp) == .bad) return null;
            fillDefaults(c, cp);
            const call = cp.*;
            if (builtinCall(c, call)) |t| return t;
            if (std.mem.indexOfScalar(u8, call.name, '.') != null) return unionCall(c, call);
            checkCall(c, call);
            const f = c.file.findFn(call.name) orelse return null;
            // `? name(...)` whose return type isn't known yet
            if (inferredReturn(f.*)) return null;
            return f.ret_type orelse "void";
        },
        .unary => {
            const operand = e.lhs.?.*;
            if (u.eql(e.op, "&")) return addressType(c, operand, line, col);
            const t = exprType(c, operand, line, col) orelse return if (u.eql(e.op, "not")) "bool" else null;
            if (u.eql(e.op, "*")) {
                return ast.pointee(t) orelse {
                    c.d.err("E014", line, col, u.fmt("`*` reads what a pointer points at, but `{s}` is `{s}`, not a pointer", .{ operand.text, t }));
                    return null;
                };
            }
            if (u.eql(e.op, "not")) {
                if (!isBool(t)) c.d.err("E014", line, col, u.fmt("`not` needs a `bool`, but `{s}` is `{s}`", .{ operand.text, t }));
                return "bool";
            }
            if (!isNumeric(t)) c.d.err("E014", line, col, u.fmt("`-` needs a number, but `{s}` is `{s}`", .{ operand.text, t }));
            return t;
        },
        .binary => {
            const l = e.lhs.?.*;
            const r = e.rhs.?.*;
            const lt = exprType(c, l, line, col);
            const rt = exprType(c, r, line, col);
            const op = e.op;
            if (u.eql(op, "orelse")) {
                // `x orelse d`: x if it has a value, else d. The result is a plain T.
                const lty = lt orelse return rt;
                const payload = optPayload(lty) orelse {
                    c.d.err("E038", line, col, u.fmt("`orelse` is for values that may be null (`?T`), but `{s}` is `{s}`", .{ l.text, lty }));
                    return rt;
                };
                // a default that may be null itself keeps the result optional: `a orelse b orelse c`
                if (rt) |rtt| if (optPayload(rtt)) |rp| if (fits(payload, rp, r)) return rtt;
                if (rt) |rtt| if (!fits(payload, rtt, r)) {
                    c.d.err("E014", line, col, u.fmt("the default after `orelse` must be `{s}`, but `{s}` is `{s}`{s}", .{ payload, r.text, rtt, mismatchHint(payload, rtt) }));
                };
                return payload;
            }
            if (u.eql(op, "+") and ((lt != null and u.eql(baseType(lt.?), "str")) or (rt != null and u.eql(baseType(rt.?), "str")))) {
                // `a + b` on text: the two joined
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!u.eql(baseType(tt), "str")) c.d.err("E014", line, col, u.fmt("`+` joins two `str` values, but `{s}` is `{s}`: write `str({s})`", .{ side.text, tt, side.text }));
                }
                return "str";
            }
            if (u.eql(op, "^")) {
                // `x^2`: a power. Two integers give an integer; a float on either side gives a float
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!isNumeric(tt)) {
                        c.d.err("E014", line, col, u.fmt("`^` raises a number to a power, but `{s}` is `{s}`", .{ side.text, tt }));
                        return null;
                    };
                }
                const a = lt orelse return null;
                const b = rt orelse return null;
                if (u.eql(baseType(a), "float") or u.eql(baseType(b), "float")) return "float";
                if (isIntLiteral(r) and (r.kind == .unary or (r.text.len > 0 and r.text[0] == '-'))) {
                    c.d.err("E014", line, col, u.fmt("`{s}` is a fraction, and two integers give an integer: write `float({s})^{s}`", .{ e.text, l.text, r.text }));
                }
                return baseType(a);
            }
            if (isOneOf(op, &.{ "+", "-", "*", "/", "%" })) {
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!isNumeric(tt)) {
                        c.d.err("E014", line, col, u.fmt("`{s}` needs numbers, but `{s}` is `{s}`", .{ op, side.text, tt }));
                        return null;
                    };
                }
                return numberMeet(c, op, l, lt orelse return null, r, rt orelse return null, line, col);
            }
            if (isOneOf(op, &.{ "&", "xor", "<<", ">>" })) {
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!ast.isInt(tt)) {
                        c.d.err("E014", line, col, u.fmt("`{s}` works on integers, but `{s}` is `{s}`", .{ op, side.text, tt }));
                        return null;
                    };
                }
                const a = lt orelse return null;
                // a shift keeps the type of the value that is shifted
                if (op.len == 2) return baseType(a);
                return numberMeet(c, op, l, a, r, rt orelse return null, line, col);
            }
            if (isOneOf(op, &.{ "==", "!=" })) {
                // an optional is only compared with `null`
                if (lt != null and rt != null and ((optPayload(lt.?) != null and r.kind != .null_lit) or (optPayload(rt.?) != null and l.kind != .null_lit))) {
                    const opt = if (optPayload(lt.?) != null) l else r;
                    c.d.err("E014", line, col, u.fmt("`{s}` may be null: compare it with `null`, or give it a default first, as in `({s} orelse ...) {s} ...`", .{ opt.text, opt.text, op }));
                    return "bool";
                }
                if (lt != null and rt != null) {
                    const ok = fits(lt.?, rt.?, r) or fits(rt.?, lt.?, l) or intAndFloat(lt.?, rt.?);
                    if (!ok) {
                        c.d.err("E014", line, col, u.fmt("can't compare `{s}` (`{s}`) with `{s}` (`{s}`){s}", .{ l.text, lt.?, r.text, rt.?, if (isNumeric(lt.?) and isNumeric(rt.?)) "; convert one side" else "" }));
                    } else if (userType(c, lt.?)) |td| if (td.kind != .@"enum" and td.kind != .class) {
                        c.d.err("E014", line, col, u.fmt("can't compare two `{s}` values with `{s}`; compare their fields (or use `match` for a union)", .{ td.name, op }));
                    };
                    if (listElem(lt.?) != null) c.d.err("E014", line, col, "can't compare lists with `==`");
                }
                return "bool";
            }
            if (isOneOf(op, &.{ "<", "<=", ">", ">=" })) {
                for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                    if (t) |tt| if (!isNumeric(tt)) c.d.err("E014", line, col, u.fmt("`{s}` compares numbers, but `{s}` is `{s}`", .{ op, side.text, tt }));
                }
                if (lt != null and rt != null and isNumeric(lt.?) and isNumeric(rt.?) and !fits(lt.?, rt.?, r) and !fits(rt.?, lt.?, l) and !intAndFloat(lt.?, rt.?)) {
                    c.d.err("E014", line, col, u.fmt("`{s}` compares `{s}` with `{s}`; convert one side, as in `{s}({s})`", .{ op, baseType(lt.?), baseType(rt.?), baseType(lt.?), r.text }));
                }
                return "bool";
            }
            // and / or / =>
            for ([_]?[]const u8{ lt, rt }, [_]ast.Expr{ l, r }) |t, side| {
                if (t) |tt| if (!isBool(tt)) c.d.err("E014", line, col, u.fmt("`{s}` needs `bool` on both sides, but `{s}` is `{s}`", .{ op, side.text, tt }));
            }
            return "bool";
        },
    }
}

/// `&x`, `&hero.hp`, `&xs[i]`: a pointer to a variable, a field or an item.
/// Through it the value can be changed, so the variable must be one that may
/// change (not a constant, a `::` local or a loop variable).
fn addressType(c: *Checker, operand: ast.Expr, line: u32, col: u32) ?[]const u8 {
    var r = operand;
    while (r.kind == .field or r.kind == .index or ast.isDeref(r)) r = r.lhs.?.*;
    if (r.kind != .ident) {
        _ = exprType(c, operand, line, col);
        c.d.err("E014", line, col, u.fmt("`&` takes the address of a variable, a field or a list item, but `{s}` is a value", .{operand.text}));
        return null;
    }
    const t = exprType(c, operand, line, col) orelse return null;
    if (ast.findConst(c.file, r.text) != null) {
        c.d.err("E024", line, col, u.fmt("can't take the address of `{s}`: `{s}` is a constant", .{ operand.text, r.text }));
    } else if (c.lookup(r.text)) |loc| {
        if (!loc.mutable and !throughObject(c, operand)) c.d.err("E024", line, col, u.fmt("can't take the address of `{s}`: `{s}` is {s}, and a pointer could change it", .{ operand.text, r.text, whyFixed(loc.*) }));
    }
    return u.fmt("*{s}", .{baseType(t)});
}

fn checkCall(c: *Checker, call: ast.Call) void {
    if (builtinCall(c, call) != null) return;
    if (std.mem.indexOfScalar(u8, call.name, '.') != null) {
        _ = unionCall(c, call);
        return;
    }
    const callee = c.file.findFn(call.name) orelse {
        c.d.err("E002", call.line, call.col, u.fmt("unknown function `{s}`", .{call.name}));
        for (call.args) |a| _ = exprType(c, a, call.line, call.col);
        return;
    };
    // (here, not in methodCall: a method call may have become a plain call in an earlier round)
    if (callee.method) |m| if (callee.is_priv and !insideClass(c, callee.params[0].ty)) {
        c.d.err("E045", call.line, call.col, u.fmt("method `{s}.{s}` is `priv`: only the methods of class `{s}` may call it", .{ callee.params[0].ty, m, callee.params[0].ty }));
    };
    if (callee.params.len != call.args.len) {
        const skip: usize = if (callee.method != null) 1 else 0;
        var least: usize = callee.params.len;
        while (least > skip and callee.params[least - 1].default != null) least -= 1;
        const takes = if (least == callee.params.len) u.fmt("{d}", .{callee.params.len - skip}) else u.fmt("{d} to {d}", .{ least - skip, callee.params.len - skip });
        c.d.err("E003", call.line, call.col, u.fmt("`{s}` takes {s} argument(s) but got {d}", .{ shownName(callee.*), takes, call.args.len -| skip }));
    }
    // E028: a call that can fail needs a caller that can fail
    if (c.in_fn) if (callee.ret_type) |rt| if (rt.len > 0 and rt[0] == '!') {
        const mine = c.f.ret_type orelse "";
        if (mine.len == 0 or mine[0] != '!') {
            c.d.err("E028", call.line, call.col, u.fmt("`{s}` can fail (`{s}`), so `{s}` must be able to fail too: give it the return type `!{s}`", .{ shownName(callee.*), rt, shownName(c.f.*), baseType(c.f.ret_type orelse "void") }));
        }
    };
    for (call.args, 0..) |a, i| {
        const got = exprType(c, a, call.line, call.col) orelse continue;
        if (i >= callee.params.len) continue;
        const prm = callee.params[i];
        if (prm.inferred) if (c.infer) |inf| {
            // what this call says about a parameter written without a type
            if (!u.eql(got, "[]") and !u.eql(got, "void") and !u.eql(got, "never")) inf.add(callee.name, i, baseType(got), call.line);
        };
        if (u.eql(prm.ty, "?")) continue;
        // a default filled in for a left-out argument is checked where it is declared
        if (prm.default) |dv| if (dv.text.ptr == a.text.ptr) continue;
        if (!fits(prm.ty, got, a)) {
            c.d.err("E014", call.line, call.col, u.fmt("argument {d} of `{s}` (`{s}`) must be `{s}`, but `{s}` is `{s}`{s}", .{ if (callee.method != null) i else i + 1, shownName(callee.*), prm.name, prm.ty, a.text, got, mismatchHint(prm.ty, got) }));
        }
    }
}

/// `name := value`, `Type name = value`, `name :: value`, `_ = value`.
fn checkBind(c: *Checker, b: ast.Bind) void {
    if (b.zero) {
        // `Type name;` starts at the zero value; an object has none
        const t = b.ty.?;
        if (!checkType(c, t, b.line, b.col)) return;
        if (ast.pointee(t) != null) {
            c.d.err("E052", b.line, b.col, u.fmt("a pointer has no zero value: give `{s}` one (`{s} {s} = &x;`)", .{ b.name, t, b.name }));
        }
        if (ast.isClass(baseType(t))) {
            c.d.err("E052", b.line, b.col, u.fmt("an object has no zero value: give `{s}` one (`{s} {s} = {s}{{ ... }};`), or declare it `?{s} {s};` (it starts as `null`)", .{ b.name, t, b.name, t, t, b.name }));
        }
    }
    // what the value does with `self` counts only if the local is used (a
    // thrown-away value never counts)
    const cap: Checker.Captured = if (b.zero) .{ .ty = b.ty, .used_self = false } else c.captureSelf(b.value, b.line, b.col);
    const got = cap.ty;
    if (got) |g| {
        if (u.eql(g, "void") or u.eql(g, "never")) {
            const what = if (b.value.call) |call| call.name else b.value.text;
            c.d.err("E015", b.line, b.col, u.fmt("`{s}` returns nothing, so there is no value to keep", .{what}));
            return;
        }
    }
    if (b.isDiscard()) {
        if (b.value.kind != .call and b.value.kind != .ident) {
            c.d.warn("W109", b.line, b.col, u.fmt("discarding `{s}` does nothing", .{b.value.text}));
        }
        return;
    }
    if (b.ty) |want| {
        if (checkType(c, want, b.line, b.col)) {
            if (got) |g| if (!fits(want, g, b.value)) {
                c.d.err("E014", b.line, b.col, u.fmt("`{s}` is declared `{s}`, but `{s}` is `{s}`{s}", .{ b.name, want, b.value.text, g, mismatchHint(want, g) }));
            };
        }
    }
    if (c.lookup(b.name)) |prev| {
        if (prev.is_param) {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` is already a parameter ({s}); pick another name", .{ b.name, ast.at(prev.line) }));
        } else if (prev.mutable) {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` already exists ({s}); to change it write `{s} = ...`, or pick another name", .{ b.name, ast.at(prev.line), b.name }));
        } else {
            c.d.err("E007", b.line, b.col, u.fmt("`{s}` already exists ({s}); pick another name", .{ b.name, ast.at(prev.line) }));
        }
        return;
    }
    if (ast.findConst(c.file, b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is already a constant; pick another name", .{b.name}));
        return;
    }
    if (ast.findType(c.file, b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is a type; pick another name", .{b.name}));
        return;
    }
    if (c.letIndex(b.name)) |i| {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is already a global ({s}); to change it write `{s} = ...`, or pick another name", .{ b.name, ast.at(c.file.lets[i].line), b.name }));
        c.lets_used[i] = true;
        return;
    }
    if (c.file.findFn(b.name) != null) {
        c.d.err("E007", b.line, b.col, u.fmt("`{s}` is already a function; pick another name", .{b.name}));
        return;
    }
    var ty = b.ty orelse got;
    if (ty != null and u.eql(ty.?, "null")) {
        c.d.err("E039", b.line, b.col, u.fmt("`null` has no type of its own: say what `{s}` may hold, as in `?int {s} = null`", .{ b.name, b.name }));
        ty = null;
    }
    if (ty != null and u.eql(ty.?, "[]")) {
        c.d.err("E014", b.line, b.col, u.fmt("`[]` has no item type yet: write `[T] {s} = []`", .{b.name}));
        ty = null;
    }
    u.append(Local, &c.scope, .{ .name = b.name, .ty = ty, .line = b.line, .col = b.col, .is_param = false, .mutable = !b.is_const, .is_const = b.is_const, .feeds_self = cap.used_self });
}

/// `target = v`, `target += v`: the root must be a local that isn't a
/// constant, or a global.
fn checkAssign(c: *Checker, a: ast.Assign) void {
    const root = ast.rootName(a.target) orelse {
        c.d.err("E024", a.line, a.col, u.fmt("can't assign to `{s}`", .{a.target.text}));
        return;
    };
    if (c.lookup(root)) |loc| {
        if (!loc.mutable and !throughObject(c, a.target)) c.d.err("E024", a.line, a.col, u.fmt("can't change `{s}`: `{s}` is {s}", .{ a.target.text, root, whyFixed(loc.*) }));
        // `total = value` on a local: what the value does with `self` counts once `total` is used
        if (a.target.kind == .ident and !loc.is_param and u.eql(a.op, "=")) {
            const cap = c.captureSelf(a.value, a.line, a.col);
            if (cap.used_self) loc.feeds_self = true;
            const want = loc.ty orelse return;
            const got = cap.ty orelse return;
            if (!fits(want, got, a.value)) c.d.err("E014", a.line, a.col, u.fmt("`{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ a.target.text, want, a.value.text, got, mismatchHint(want, got) }));
            return;
        }
    } else if (c.letIndex(root)) |i| {
        c.lets_used[i] = true;
    } else if (ast.findConst(c.file, root) != null) {
        c.d.err("E024", a.line, a.col, u.fmt("can't change `{s}`: `{s}` is a constant", .{ a.target.text, root }));
    } else if (a.target.kind == .ident and ast.findType(c.file, root) == null) {
        _ = exprType(c, a.value, a.line, a.col);
        const how = if (u.eql(a.op, "=")) u.fmt("; to declare it write `{s} := {s}`", .{ root, a.value.text }) else "";
        c.d.err("E010", a.line, a.col, u.fmt("unknown name `{s}`{s}", .{ root, how }));
        return;
    }
    const want = exprType(c, a.target, a.line, a.col) orelse {
        _ = exprType(c, a.value, a.line, a.col);
        return;
    };
    const got = exprType(c, a.value, a.line, a.col) orelse return;
    if (!u.eql(a.op, "=") and !isNumeric(want)) {
        c.d.err("E014", a.line, a.col, u.fmt("`{s}` needs a number, but `{s}` is `{s}`", .{ a.op, a.target.text, want }));
        return;
    }
    if (!fits(want, got, a.value)) {
        c.d.err("E014", a.line, a.col, u.fmt("`{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ a.target.text, want, a.value.text, got, mismatchHint(want, got) }));
    }
}

/// `match`: an enum or union value, known variants, every variant handled.
fn checkMatch(c: *Checker, m: ast.Match) void {
    const t = exprType(c, m.value, m.line, m.col + 6) orelse {
        for (m.cases) |cs| checkBlock(c, cs.body);
        return;
    };
    const td = userType(c, t) orelse {
        c.d.err("E029", m.line, m.col, u.fmt("`match` works on enums and unions, but `{s}` is `{s}`; use `if` for other values", .{ m.value.text, t }));
        for (m.cases) |cs| checkBlock(c, cs.body);
        return;
    };
    if (td.kind == .@"struct" or td.kind == .class) {
        c.d.err("E029", m.line, m.col, u.fmt("`match` works on enums and unions, but `{s}` is the {s} `{s}`", .{ m.value.text, @tagName(td.kind), td.name }));
    }
    var has_else = false;
    for (m.cases, 0..) |cs, i| {
        if (u.eql(cs.name, "else")) {
            if (i != m.cases.len - 1) c.d.err("E001", cs.line, cs.col, "`else` must be the last case");
            has_else = true;
            checkBlock(c, cs.body);
            continue;
        }
        for (m.cases[0..i]) |prev| if (u.eql(prev.name, cs.name)) c.d.err("E007", cs.line, cs.col, u.fmt("case `{s}` already appears on {s}", .{ cs.name, ast.at(prev.line) }));
        const v = td.field(cs.name);
        if (v == null) c.d.err("E022", cs.line, cs.col, u.fmt("{s} `{s}` has no {s} `{s}`", .{ @tagName(td.kind), td.name, if (td.kind == .@"enum") "value" else "variant", cs.name }));
        const mark = c.scope.items.len;
        if (cs.bind) |bname| {
            const payload = if (v) |vv| vv.ty else null;
            if (v != null and payload == null) {
                c.d.err("E014", cs.line, cs.col, u.fmt("`{s}` carries no value, so there is nothing to bind: write `{s} {{`", .{ cs.name, cs.name }));
            }
            u.append(Local, &c.scope, .{ .name = bname, .ty = payload, .line = cs.line, .col = cs.col, .is_param = false });
        }
        checkBlock(c, cs.body);
        c.popScope(mark);
    }
    var missing: u.Str = .empty;
    for (td.fields) |v| {
        var found = false;
        for (m.cases) |cs| if (u.eql(cs.name, v.name)) {
            found = true;
        };
        if (!found) u.putf(&missing, "{s}`{s}`", .{ if (missing.items.len > 0) ", " else "", v.name });
    }
    if (missing.items.len > 0 and !has_else) {
        c.d.err("E023", m.line, m.col, u.fmt("this `match` doesn't handle {s} of `{s}`; add the case(s) or an `else {{ }}`", .{ missing.items, td.name }));
    } else if (missing.items.len == 0 and has_else) {
        c.d.warn("W114", m.line, m.col, "every case is handled, so the `else` never runs");
    }
}

fn checkReturn(c: *Checker, r: ast.Ret) void {
    const f = c.f;
    // `? name(...)`: each value returned says what the return type is (check.resolve)
    if (inferredReturn(f.*)) {
        const v = r.value orelse return;
        c.has_value_return = true;
        const got = exprType(c, v, r.line, r.col) orelse return;
        const inf = c.infer orelse return;
        if (u.eql(got, "null")) {
            inf.add(f.name, ret_null_idx, got, r.line);
        } else if (!u.eql(got, "[]") and !u.eql(got, "void") and !u.eql(got, "never")) inf.add(f.name, ret_idx, got, r.line);
        return;
    }
    if (r.value) |v| {
        c.has_value_return = true;
        if (!f.returnsValue()) {
            _ = exprType(c, v, r.line, r.col);
            c.d.err("E004", r.line, r.col, u.fmt("`<- {s};` returns a value, but `{s}` returns nothing: put the type first (`Type {s}(...)`), or write `<-` alone to return nothing", .{ v.text, f.name, f.name }));
            return;
        }
        const want = f.ret_type.?;
        if (exprType(c, v, r.line, r.col)) |got| {
            if (!fits(want, got, v)) {
                c.d.err("E006", r.line, r.col, u.fmt("`{s}` returns `{s}`, but `{s}` is `{s}`{s}", .{ f.name, want, v.text, got, mismatchHint(want, got) }));
            }
        }
    } else if (f.returnsValue()) {
        c.d.err("E005", r.line, r.col, u.fmt("`{s}` must return a `{s}` here: write the value alone on the line", .{ f.name, f.ret_type.? }));
    }
}

// ---- declarations -------------------------------------------------------------

/// A value that can be computed while compiling: literals, consts, enum
/// values, struct literals of constants, and operators on these.
fn isConstant(c: *Checker, e: ast.Expr) bool {
    return switch (e.kind) {
        .string, .int, .float, .boolean, .null_lit => true,
        .ident => ast.findConst(c.file, e.text) != null or (ast.isMathConst(e.text) and c.lookup(e.text) == null and c.file.findLet(e.text) == null),
        .field => e.lhs.?.kind == .ident and ast.findType(c.file, e.lhs.?.text) != null,
        .struct_lit => blk: {
            // an object is made at run time
            if (ast.findType(c.file, e.op)) |td| if (td.kind == .class) break :blk false;
            for (e.fields) |f| if (!isConstant(c, f.value)) break :blk false;
            break :blk true;
        },
        // a list with items is built at run time
        .list => e.items.len == 0,
        .index => false,
        .unary => !ast.isAddress(e) and !ast.isDeref(e) and isConstant(c, e.lhs.?.*),
        .binary => isConstant(c, e.lhs.?.*) and isConstant(c, e.rhs.?.*),
        .call => false,
    };
}

/// `extern T name(...)`: a C function. Its types must be ones that cross to C.
fn checkExtern(c: *Checker, f: ast.Fn) void {
    if (c.cfg.c_headers.len == 0 and c.cfg.deps.len == 0) {
        c.d.err("E040", f.line, f.col, u.fmt("`extern {s}` is a C function, but .yumconfig names no C code: add `c_headers = file.h` (and `c_include`, `c_sources`), or `deps`", .{f.name}));
    }
    if (!u.eql(c.cfg.target, "zig") and !u.eql(c.cfg.target, "c")) c.d.err("E040", f.line, f.col, "`extern` needs target = zig or target = c");
    for (f.params, 0..) |p, i| {
        for (f.params[0..i]) |o| if (u.eql(o.name, p.name)) c.d.err("E007", p.line, p.col, u.fmt("parameter `{s}` appears twice", .{p.name}));
        if (!checkType(c, p.ty, p.line, p.col)) continue;
        const k = ast.cKind(c.file, p.ty);
        if (k == null or k.? == .void or k.? == .@"struct") {
            c.d.err("E040", p.line, p.col, u.fmt("`{s} {s}` can't be passed to C: an `extern` function takes numbers, bool, str, enums and `extern type` values", .{ p.ty, p.name }));
        }
    }
    if (f.ret_type) |t| {
        if (!checkType(c, t, f.line, f.col)) return;
        const k = ast.cKind(c.file, t);
        if (k == null or k.? == .@"struct") {
            c.d.err("E040", f.line, f.col, u.fmt("`extern {s}` can't return `{s}`: C gives back numbers, bool, str, enums and `extern type` values", .{ f.name, t }));
        }
    }
}

/// Types, constants and globals.
fn checkDecls(c: *Checker) void {
    const file = c.file;
    for (file.types, 0..) |td, i| {
        for (file.types[0..i]) |o| if (u.eql(o.name, td.name)) c.d.err("E007", td.line, td.col, u.fmt("type `{s}` is already declared on {s}", .{ td.name, ast.at(o.line) }));
        for (builtin_types) |bt| if (u.eql(bt, td.name)) c.d.err("E007", td.line, td.col, u.fmt("`{s}` is a built-in type", .{td.name}));
        if (file.findFn(td.name) != null) c.d.err("E007", td.line, td.col, u.fmt("`{s}` is both a type and a function", .{td.name}));
        if (td.kind == .@"opaque") {
            if (td.desc == null and !td.is_extern) c.d.warn("W102", td.line, td.col, u.fmt("say what `type {s}` is (`type {s} | ...`) so the AI knows what to define", .{ td.name, td.name }));
            continue;
        }
        if (td.fields.len == 0) c.d.err("E001", td.line, td.col, u.fmt("{s} `{s}` is empty", .{ @tagName(td.kind), td.name }));
        for (td.fields, 0..) |f, j| {
            for (td.fields[0..j]) |o| if (u.eql(o.name, f.name)) c.d.err("E007", f.line, f.col, u.fmt("`{s}` appears twice in `{s}`", .{ f.name, td.name }));
            if (f.ty) |t| {
                if (checkType(c, t, f.line, f.col) and f.default != null) {
                    const d = f.default.?;
                    if (!isConstant(c, d)) c.d.err("E026", f.line, f.col, u.fmt("the default of `{s}.{s}` must be a constant", .{ td.name, f.name }));
                    if (exprType(c, d, f.line, f.col)) |got| if (!fits(t, got, d)) {
                        c.d.err("E014", f.line, f.col, u.fmt("the default of `{s}.{s}` must be `{s}`, but `{s}` is `{s}`", .{ td.name, f.name, t, d.text, got }));
                    };
                }
                if (u.eql(baseType(t), "void") or u.eql(baseType(t), "never")) c.d.err("E014", f.line, f.col, u.fmt("`{s}` can't be the type of a field", .{t}));
            }
            if (f.desc) |d| checkWords(c, d, f.line, f.col);
        }
        if (td.kind == .@"struct") checkCycle(c, td, td.name, 0);
        if (td.kind == .class) for (file.fns) |f| {
            // a method and a field of one class can't share a name: `obj.name` would mean both
            const m = f.method orelse continue;
            if (!u.eql(f.params[0].ty, td.name)) continue;
            if (td.field(m) != null) c.d.err("E007", f.line, f.col, u.fmt("`{s}` is both a field and a method of `{s}`; give one of them another name", .{ m, td.name }));
        };
    }
    for (file.consts, 0..) |k, i| {
        for (file.consts[0..i]) |o| if (u.eql(o.name, k.name)) c.d.err("E007", k.line, k.col, u.fmt("the constant `{s}` is already declared on {s}", .{ k.name, ast.at(o.line) }));
        if (file.findLet(k.name) != null or file.findFn(k.name) != null) c.d.err("E007", k.line, k.col, u.fmt("`{s}` is declared twice", .{k.name}));
        if (u.eql(k.ty, "?") or !checkType(c, k.ty, k.line, k.col)) continue;
        if (!isConstant(c, k.value)) c.d.err("E026", k.line, k.col, u.fmt("the constant `{s}` must be computable while compiling (no calls); use a global (`Type name`) for a value set at run time", .{k.name}));
        if (exprType(c, k.value, k.line, k.col)) |got| if (!fits(k.ty, got, k.value)) {
            c.d.err("E014", k.line, k.col, u.fmt("the constant `{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ k.name, k.ty, k.value.text, got, mismatchHint(k.ty, got) }));
        };
    }
    for (file.lets) |l| {
        if (!checkType(c, l.ty, l.line, l.col)) continue;
        if (ast.isClass(baseType(l.ty))) {
            // an object is made at run time, and there is none before the program starts
            c.d.err("E052", l.line, l.col, u.fmt("a global can't start with an object: declare it `?{s} {s}` (it starts as null) and give it one in a function", .{ baseType(l.ty), l.name }));
            continue;
        }
        const v = l.value orelse continue;
        if (!isConstant(c, v)) c.d.err("E026", l.line, l.col, u.fmt("the starting value of the global `{s}` must be a constant; set it at run time in a function instead", .{l.name}));
        if (exprType(c, v, l.line, l.col)) |got| if (!fits(l.ty, got, v)) {
            c.d.err("E014", l.line, l.col, u.fmt("the global `{s}` is `{s}`, but `{s}` is `{s}`{s}", .{ l.name, l.ty, v.text, got, mismatchHint(l.ty, got) }));
        };
    }
}

/// E025: a struct that contains itself by value would be infinitely big.
fn checkCycle(c: *Checker, root: ast.TypeDecl, name: []const u8, depth: usize) void {
    if (depth > 32) return;
    const td = ast.findType(c.file, name) orelse return;
    for (td.fields) |f| {
        const t = f.ty orelse continue;
        if (listElem(t) != null) continue; // a list holds its items elsewhere
        const inner = ast.findType(c.file, baseType(t)) orelse continue;
        if (inner.kind == .class) continue; // an object is held by reference
        if (u.eql(inner.name, root.name)) {
            c.d.err("E025", root.line, root.col, u.fmt("struct `{s}` contains itself (through `{s}.{s}`), so it would be infinitely big; use a list `[{s}]` instead", .{ root.name, td.name, f.name, root.name }));
            return;
        }
        if (inner.kind != .@"enum") checkCycle(c, root, inner.name, depth + 1);
    }
}

fn checkCondOf(c: *Checker, cond: ast.Cond, line: u32, col: u32, what: []const u8) void {
    switch (cond) {
        .expr => |e| {
            if (exprType(c, e, line, col)) |t| {
                if (!isBool(t)) c.d.err("E014", line, col, u.fmt("an `{s}` condition must be `bool`, but `{s}` is `{s}`", .{ what, e.text, t }));
            }
            checkCondTruth(c, e, line, col, what);
        },
        .prose => |text| {
            checkWords(c, text, line, col);
            checkTicks(c, text, line, col);
            c.useWords(text);
        },
    }
}

fn checkIf(c: *Checker, f: ast.If) void {
    const mark = c.scope.items.len;
    if (f.bind) |name| {
        // `if name := maybe {`: the value of a `?T`, when there is one
        var payload: ?[]const u8 = null;
        if (exprType(c, f.cond.expr, f.line, f.col + 3)) |t| {
            const b = if (t.len > 0 and t[0] == '!') t[1..] else t; // a call that can fail: its error goes on, as anywhere
            if (b.len > 0 and b[0] == '?') payload = b[1..] else c.d.err("E038", f.line, f.col, u.fmt("`if {s} := ...` takes the value out of a `?T`, but `{s}` is `{s}`, which is never null", .{ name, f.cond.expr.text, b }));
        }
        if (c.lookup(name) != null or c.file.findLet(name) != null or ast.findConst(c.file, name) != null or c.file.findFn(name) != null) {
            c.d.err("E007", f.line, f.col, u.fmt("`{s}` already exists; pick another name", .{name}));
        }
        u.append(Local, &c.scope, .{ .name = name, .ty = payload, .line = f.line, .col = f.col, .is_param = false, .is_some = true });
    } else checkCondOf(c, f.cond, f.line, f.col + 3, "if");
    if (f.unless) |un| checkCondOf(c, un, f.line, f.col, "unless");
    if (!f.chained and f.bind == null) checkChain(c, f);
    checkBlock(c, f.then);
    c.popScope(mark); // the value is only there in its own branch
    if (f.else_body) |eb| checkBlock(c, eb);
}

/// Types a law can range over: yumc enumerates edge values and samples for them.
pub fn quantifiable(t: []const u8) bool {
    return ast.isInt(t) or u.eql(t, "float") or u.eql(t, "bool") or u.eql(t, "str");
}

/// Names in a law must be parameters (which the law ranges over) or lets:
/// yumc runs the law outside the function, where locals don't exist.
fn checkLawNames(c: *Checker, e: ast.Expr, l: ast.Law) void {
    switch (e.kind) {
        .ident => if (c.lookup(e.text)) |loc| {
            if (!loc.is_param) {
                c.d.err("E010", l.line, l.col, u.fmt("a law can only use the function's parameters and globals, not the local `{s}`", .{e.text}));
            } else if (loc.ty) |t| if (!quantifiable(t) and !(if (userType(c, t)) |td| td.kind == .@"enum" and t[0] != '?' and t[0] != '[' else false)) {
                c.d.err("E016", l.line, l.col, u.fmt("a law can't range over `{s} {s}`; laws range over integer, float, bool, str and enum parameters", .{ t, e.text }));
            };
        },
        .call => for (e.call.?.args) |a| checkLawNames(c, a, l),
        .unary => checkLawNames(c, e.lhs.?.*, l),
        .binary => {
            checkLawNames(c, e.lhs.?.*, l);
            checkLawNames(c, e.rhs.?.*, l);
        },
        else => {},
    }
}

fn checkLaw(c: *Checker, l: ast.Law) void {
    if (l.expr) |e| {
        if (exprType(c, e, l.line, l.col + 4)) |t| {
            if (!isBool(t)) c.d.err("E014", l.line, l.col + 4, u.fmt("a law must be a true/false property, but `{s}` is `{s}`", .{ e.text, t }));
        }
        checkLawNames(c, e, l);
        if (l.given) |g| {
            if (exprType(c, g, l.line, l.col + 4)) |t| {
                if (!isBool(t)) c.d.err("E014", l.line, l.col + 4, u.fmt("`given` needs a true/false condition, but `{s}` is `{s}`", .{ g.text, t }));
            }
            checkLawNames(c, g, l);
        }
    } else {
        c.in_law = true;
        defer c.in_law = false;
        checkWords(c, l.text, l.line, l.col + 4);
        checkTicks(c, l.text, l.line, l.col);
    }
}


/// E010: every `name` in backticks must be a parameter, local, global or function.
fn checkTicks(c: *Checker, text: []const u8, line: u32, col: u32) void {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, text, open + 1, '`') orelse return;
        const name = text[open + 1 .. close];
        if (u.isIdent(name) and !c.use(name) and c.file.findFn(name) == null) {
            c.d.err("E010", line, col + @as(u32, @intCast(open)), u.fmt("`{s}` in backticks is not a parameter, local, global or function", .{name}));
        }
        i = close + 1;
    }
}

/// What a `$name` names at this point, marking it used. Null when nothing
/// visible has that name.
fn refTarget(c: *Checker, name: []const u8) ?refs.Target {
    if (c.lookup(name)) |l| {
        l.used = true;
        return .{ .kind = if (l.is_param) .param else .local, .name = name, .ty = l.ty };
    }
    const g = refs.global(c.file, name) orelse return null;
    if (g.kind == .global) _ = c.use(name);
    return g;
}

/// Every name a `$` could point at here, for "did you mean".
fn visibleNames(c: *Checker) []const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (c.scope.items) |l| u.append([]const u8, &names, l.name);
    for (c.file.lets) |l| u.append([]const u8, &names, l.name);
    for (c.file.consts) |k| u.append([]const u8, &names, k.name);
    for (c.file.fns) |f| u.append([]const u8, &names, f.name);
    for (c.file.types) |t| u.append([]const u8, &names, t.name);
    return names.items;
}

/// The message for a `$name` that names nothing visible: where it is
/// declared if it is somewhere else, or the name that was probably meant.
fn unknownRef(c: *Checker, name: []const u8, line: u32) []const u8 {
    const lead = u.fmt("`${s}` names nothing here", .{name});
    if (c.in_fn) {
        if (refs.declLine(c.f.body, name)) |dl| {
            const why = if (dl > line) "after this line" else "inside a block that has ended";
            return u.fmt("`${s}` isn't visible here: it is declared on {s}, {s}", .{ name, ast.at(dl), why });
        }
        for (c.file.fns) |g| {
            if (g.is_extern or u.eql(g.name, c.f.name)) continue;
            for (g.params) |p| if (u.eql(p.name, name)) return u.fmt("{s}: `{s}` is a parameter of `{s}`, not of `{s}`", .{ lead, name, g.name, c.f.name });
            if (refs.declLine(g.body, name) != null) return u.fmt("{s}: `{s}` is a local of `{s}`, not of `{s}`", .{ lead, name, g.name, c.f.name });
        }
    }
    if (refs.closest(name, visibleNames(c))) |m| return u.fmt("{s}; did you mean `${s}`?", .{ lead, m });
    return u.fmt("{s}: `$` points at a parameter, local, global, constant, function or type (write `$$` for a plain `$`)", .{lead});
}

/// E041: every `$name` in prose must name a parameter, local, global,
/// constant, function or type visible at that line. E042: every `.field`
/// after it must exist.
fn checkRefs(c: *Checker, text: []const u8, line: u32, col: u32) void {
    for (refs.scan(text)) |r| {
        const at = col + @as(u32, @intCast(r.start));
        const t = refTarget(c, r.root) orelse {
            c.d.err("E041", line, at, unknownRef(c, r.root, line));
            continue;
        };
        if (c.in_law and t.kind == .local) {
            c.d.err("E041", line, at, u.fmt("a law can only use the function's parameters and globals, not the local `{s}`", .{r.root}));
            continue;
        }
        const w = refs.walk(c.file, t, r.path);
        if (w.bad) |i| {
            var off: usize = r.root.len + 2; // `$root.`
            for (r.path[0..i]) |p| off += p.len + 1;
            c.d.err("E042", line, at + @as(u32, @intCast(off)), u.fmt("`${s}`: {s}", .{ r.written(text), w.msg }));
        }
    }
    for (refs.scanCode(text)) |code| checkCode(c, text, code, line, col);
    checkBareNames(c, text, line, col);
}

/// `$( code )` in prose (SPEC.md 5.1e): Yum code the program runs there as
/// written. It is checked like any code, except that it may use names the
/// prose itself brings in (`| spawn a spider, then $(spider.attack(&me))`):
/// those are left to the AI, and only a near miss of a real name is flagged
/// (W124).
fn checkCode(c: *Checker, text: []const u8, code: refs.Code, line: u32, col: u32) void {
    const at = col + @as(u32, @intCast(code.start));
    if (!code.closed) {
        c.d.err("E001", line, at, "missing `)` to close `$(`");
        return;
    }
    const src = code.code(text);
    if (src.len == 0) {
        c.d.err("E001", line, at, "`$( )` is empty: put Yum code in it, as in `$(attack(&hero))`");
        return;
    }
    const e = parser.parseCode(src, line, col + @as(u32, @intCast(code.codeStart(text))), c.d) orelse return;
    var roots: std.ArrayList([]const u8) = .empty;
    codeRoots(e, &roots);
    var unknown = false;
    for (roots.items) |name| {
        if (c.lookup(name) != null or c.letIndex(name) != null or ast.findConst(c.file, name) != null or ast.findType(c.file, name) != null) continue;
        unknown = true;
        // `spider` next to the type `Spider` is a spider, not a typo
        if (refs.closest(name, visibleNames(c))) |m| if (!std.ascii.eqlIgnoreCase(m, name)) {
            c.d.warn("W124", line, at, u.fmt("`$({s})` uses `{s}`, which isn't declared here; did you mean `{s}`? (A name the prose brings in is fine.)", .{ src, name, m }));
        };
    }
    if (!unknown) {
        _ = exprType(c, e, line, at);
        return;
    }
    // what is known still counts as used
    for (roots.items) |name| _ = c.use(name);
}

/// The variables at the roots of the paths in `e`: `spider` and `me` in
/// `spider.weapon.hit(&me.hp)`. Function and type names are not included.
fn codeRoots(e: ast.Expr, out: *std.ArrayList([]const u8)) void {
    switch (e.kind) {
        .ident => if (!containsName(out.items, e.text)) u.append([]const u8, out, e.text),
        .field, .unary => codeRoots(e.lhs.?.*, out),
        .index, .binary => {
            codeRoots(e.lhs.?.*, out);
            codeRoots(e.rhs.?.*, out);
        },
        .call => {
            const cl = e.call.?.*;
            if (cl.recv) |r| codeRoots(r.*, out);
            for (cl.args) |a| codeRoots(a, out);
        },
        .struct_lit => for (e.fields) |f| codeRoots(f.value, out),
        .list => for (e.items) |it| codeRoots(it, out),
        else => {},
    }
}

/// W117: prose that names a variable or function without `$`. Only names with
/// a `_` are taken (`player_pos`), so an ordinary word never counts.
fn checkBareNames(c: *Checker, text: []const u8, line: u32, col: u32) void {
    const t = u.dupe(refs.blank(text));
    // a name in backticks is already a reference (E010)
    var tick: ?usize = null;
    for (t, 0..) |ch, i| if (ch == '`') {
        if (tick) |open| {
            @memset(t[open .. i + 1], ' ');
            tick = null;
        } else tick = i;
    };
    var warned: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < t.len) {
        if (!u.isIdentStart(t[i]) or (i > 0 and (u.isIdentChar(t[i - 1]) or t[i - 1] == '$'))) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < t.len and u.isIdentChar(t[end])) end += 1;
        const word = t[i..end];
        defer i = end;
        if (word[0] == '_' or std.mem.indexOfScalar(u8, word, '_') == null) continue;
        if (containsName(warned.items, word)) continue;
        const kind: refs.Kind = if (c.lookup(word)) |l| (if (l.is_param) .param else .local) else if (refs.global(c.file, word)) |g| g.kind else continue;
        u.append([]const u8, &warned, word);
        c.d.warn("W117", line, col + @as(u32, @intCast(i)), u.fmt("`{s}` is the {s} `{s}`: write `${s}` so yumc checks it and tells the AI exactly what it is", .{ word, kind.word(), word, word }));
    }
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (u.eql(x, name)) return true;
    return false;
}

/// W101 filler words and W102 vague words.
fn checkWords(c: *Checker, prose: []const u8, line: u32, col: u32) void {
    checkRefs(c, prose, line, col);
    // a `$name` is a name, not a word: spelling and filler don't look at it
    const text = refs.blank(prose);
    checkSpelling(c, text, line, col);
    for (canon.findWords(text, c.filler)) |h| {
        c.d.warn("W101", line, col + @as(u32, @intCast(h.start)), u.fmt("filler word `{s}` (removed before the AI sees it)", .{text[h.start .. h.start + h.len]}));
    }
    for (canon.findWords(text, &canon.vague_words)) |h| {
        c.d.warn("W102", line, col + @as(u32, @intCast(h.start)), u.fmt("vague word `{s}`: say what you mean so the AI doesn't have to guess", .{text[h.start .. h.start + h.len]}));
    }
}

/// Heuristic for W107: an intent that describes a loop that never ends.
fn looksEndless(stmts: []const ast.Stmt) bool {
    const words = [_][]const u8{ "endless", "forever", "infinite", "never ends", "main loop" };
    for (stmts) |s| switch (s) {
        .intent => |it| {
            if (canon.findWords(it.text, &words).len > 0) return true;
            if (looksEndless(it.children)) return true;
        },
        .@"while" => |w| if (w.cond == .expr and w.cond.expr.kind == .boolean and u.eql(w.cond.expr.text, "true") and !hasBreak(w.body)) return true,
        .@"if" => |f| {
            if (looksEndless(f.then)) return true;
            if (f.else_body) |eb| if (looksEndless(eb)) return true;
        },
        else => {},
    };
    return false;
}

fn containsWord(text: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, word)) |at| {
        const before_ok = at == 0 or !u.isIdentChar(text[at - 1]);
        const after_ok = at + word.len >= text.len or !u.isIdentChar(text[at + word.len]);
        if (before_ok and after_ok) return true;
        i = at + 1;
    }
    return false;
}

/// W110: likely typos in prose.
fn checkSpelling(c: *Checker, text: []const u8, line: u32, col: u32) void {
    for (spell.check(&c.speller, text)) |h| {
        c.d.warn("W110", line, col + @as(u32, @intCast(h.start)), u.fmt("possible typo `{s}`: did you mean `{s}`? (if it's right, add it to `words` in .yumconfig)", .{ text[h.start .. h.start + h.len], h.suggestion }));
    }
}

// ---- contradictions (logic.zig) -------------------------------------------------

fn logicCtx(c: *Checker) logic.Ctx {
    return .{ .ptr = c, .is_int = isIntCb };
}

fn isIntCb(ptr: *anyopaque, e: ast.Expr) bool {
    const c: *Checker = @ptrCast(@alignCast(ptr));
    return isIntExpr(c, e);
}

fn isIntExpr(c: *Checker, e: ast.Expr) bool {
    return switch (e.kind) {
        .int => true,
        .ident => blk: {
            if (c.lookup(e.text)) |loc| break :blk loc.ty != null and ast.isInt(loc.ty.?);
            if (c.file.findLet(e.text)) |l| break :blk ast.isInt(l.ty);
            if (ast.findConst(c.file, e.text)) |k| break :blk ast.isInt(k.ty);
            break :blk false;
        },
        .call => blk: {
            const f = c.file.findFn(e.call.?.name) orelse break :blk false;
            const rt = f.ret_type orelse break :blk false;
            break :blk ast.isInt(rt);
        },
        .unary => isIntExpr(c, e.lhs.?.*),
        .binary => !u.eql(e.op, "/") and isIntExpr(c, e.lhs.?.*) and isIntExpr(c, e.rhs.?.*),
        else => false,
    };
}

/// E019 / W111: a condition that is decided before the program runs.
fn checkCondTruth(c: *Checker, e: ast.Expr, line: u32, col: u32, what: []const u8) void {
    switch (logic.truth(logicCtx(c), e)) {
        .always_false => c.d.err("E019", line, col, u.fmt("this {s} condition can never be true: `{s}`", .{ what, e.text })),
        .always_true => c.d.warn("W111", line, col, u.fmt("this {s} condition is always true: `{s}`", .{ what, e.text })),
        .unknown => {},
    }
}

/// W112: an `else if` branch that earlier branches already cover.
fn checkChain(c: *Checker, first: ast.If) void {
    var conds: std.ArrayList(ast.Expr) = .empty;
    var lines: std.ArrayList(u32) = .empty;
    var cur = first;
    while (true) {
        if (cur.cond != .expr or cur.bind != null) return;
        u.append(ast.Expr, &conds, cur.cond.expr);
        u.append(u32, &lines, cur.line);
        const eb = cur.else_body orelse break;
        if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) cur = eb[0].@"if" else break;
    }
    if (conds.items.len < 2) return;
    if (logic.deadBranch(logicCtx(c), conds.items)) |i| {
        c.d.warn("W112", lines.items[i], 1, u.fmt("this branch can never run: `{s}` is already covered by the conditions before it", .{conds.items[i].text}));
    }
}

/// E017: the same attribute key twice in one scope, with different values.
fn checkAttrDupes(c: *Checker, attrs: []const ast.Attr) void {
    for (attrs, 0..) |a, i| for (attrs[0..i]) |b| {
        if (u.eql(a.key, b.key) and !u.eql(a.value, b.value)) {
            c.d.err("E017", a.line, a.col, u.fmt("`~ {s}` is set twice in the same scope, and {s} says `{s}`: which one?", .{ a.key, ast.at(b.line), b.value }));
        }
    };
}

fn blockAttrs(stmts: []const ast.Stmt) []const ast.Attr {
    var out: std.ArrayList(ast.Attr) = .empty;
    for (stmts) |s| if (s == .attr) u.append(ast.Attr, &out, s.attr);
    return out.items;
}

/// Prose claims of a block: `|` lines and `~` values, nested intents
/// included, `if` branches not (they describe different cases).
fn collectClaims(c: *Checker, stmts: []const ast.Stmt, out: *std.ArrayList(logic.Claim)) void {
    checkAttrDupes(c, blockAttrs(stmts));
    for (stmts) |s| switch (s) {
        .intent => |it| {
            u.append(logic.Claim, out, .{ .text = it.text, .line = it.line, .col = if (it.text_col > 0) it.text_col else it.col + 2 });
            collectClaims(c, it.children, out);
        },
        .attr => |a| u.append(logic.Claim, out, .{ .text = a.value, .line = a.line, .col = a.col, .attr_key = a.key }),
        .@"if" => |f| {
            checkAttrDupes(c, blockAttrs(f.then));
            if (f.else_body) |eb| checkAttrDupes(c, blockAttrs(eb));
        },
        else => {},
    };
}

fn collectLaws(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Law)) void {
    for (stmts) |s| switch (s) {
        .law => |l| u.append(ast.Law, out, l),
        .intent => |it| collectLaws(it.children, out),
        else => {},
    };
}

/// E018 / E019 for one function: contradicting prose, laws that can't all hold.
fn checkFnLogic(c: *Checker, f: ast.Fn) void {
    var claims: std.ArrayList(logic.Claim) = .empty;
    // file attributes apply unless the function sets the same key itself
    const own = blockAttrs(f.body);
    for (c.file.attrs) |a| {
        var overridden = false;
        for (own) |o| if (u.eql(o.key, a.key)) {
            overridden = true;
        };
        if (!overridden) u.append(logic.Claim, &claims, .{ .text = a.value, .line = a.line, .col = a.col, .attr_key = a.key });
    }
    collectClaims(c, f.body, &claims);
    for (logic.proseConflicts(claims.items)) |k| {
        c.d.err("E018", k.b.line, k.b.col, u.fmt("this contradicts {s} (`{s}`): {s}", .{ ast.at(k.a.line), k.a.text, k.why }));
    }

    var ls: std.ArrayList(ast.Law) = .empty;
    collectLaws(f.body, &ls);
    for (ls.items) |l| {
        if (l.expr) |e| checkCondTruth(c, e, l.line, l.col + 4, "law");
        if (l.given) |g| if (logic.truth(logicCtx(c), g) == .always_false) {
            c.d.err("E019", l.line, l.col, u.fmt("`given {s}` can never be true, so this law checks nothing", .{g.text}));
        };
    }
    if (logic.conflictingLaws(logicCtx(c), ls.items)) |pair| {
        c.d.err("E019", pair[1].line, pair[1].col, u.fmt("this law and the one on {s} (`{s}`) can't both hold", .{ ast.at(pair[0].line), pair[0].text }));
    }
}

/// ", did you mean `color`?" when a field or variant name is one letter off.
fn didYouMean(td: ast.TypeDecl, name: []const u8) []const u8 {
    for (td.fields) |f| if (spell.oneEdit(name, f.name) or (name.len > 3 and std.ascii.eqlIgnoreCase(name, f.name))) return u.fmt("; did you mean `{s}`?", .{f.name});
    // also "colour" -> "color": one deletion away
    for (td.fields) |f| if (f.name.len + 1 == name.len and spell.oneEdit(f.name, name)) return u.fmt("; did you mean `{s}`?", .{f.name});
    return "";
}

/// A `break` that leaves this loop (not one inside a nested loop).
fn hasBreak(stmts: []const ast.Stmt) bool {
    for (stmts) |s| switch (s) {
        .@"break" => return true,
        .@"if" => |f| {
            if (hasBreak(f.then)) return true;
            if (f.else_body) |eb| if (hasBreak(eb)) return true;
        },
        .match => |m| for (m.cases) |cs| if (hasBreak(cs.body)) return true,
        .intent => |it| if (hasBreak(it.children)) return true,
        else => {},
    };
    return false;
}

fn checkWhile(c: *Checker, w: ast.While) void {
    const mark = c.scope.items.len;
    if (w.bind) |name| {
        var payload: ?[]const u8 = null;
        if (exprType(c, w.cond.expr, w.line, w.col + 6)) |t| {
            const b = if (t.len > 0 and t[0] == '!') t[1..] else t;
            if (b.len > 0 and b[0] == '?') payload = b[1..] else c.d.err("E038", w.line, w.col, u.fmt("`while {s} := ...` loops while a `?T` has a value, but `{s}` is `{s}`, which is never null", .{ name, w.cond.expr.text, b }));
        }
        if (c.lookup(name) != null or c.file.findLet(name) != null or ast.findConst(c.file, name) != null or c.file.findFn(name) != null) {
            c.d.err("E007", w.line, w.col, u.fmt("`{s}` already exists; pick another name", .{name}));
        }
        u.append(Local, &c.scope, .{ .name = name, .ty = payload, .line = w.line, .col = w.col, .is_param = false, .is_some = true });
    } else switch (w.cond) {
        .expr => |e| {
            if (exprType(c, e, w.line, w.col + 6)) |t| {
                if (!isBool(t)) c.d.err("E014", w.line, w.col + 6, u.fmt("a `while` condition must be `bool`, but `{s}` is `{s}`", .{ e.text, t }));
            }
            // `while true` is the normal endless loop; only never-true is an error
            if (logic.truth(logicCtx(c), e) == .always_false) c.d.err("E019", w.line, w.col + 6, u.fmt("this `while` condition can never be true, so the loop never runs: `{s}`", .{e.text}));
        },
        .prose => |text| {
            checkWords(c, text, w.line, w.col);
            checkTicks(c, text, w.line, w.col);
            c.useWords(text);
        },
    }
    c.loop_depth += 1;
    checkBlock(c, w.body);
    c.loop_depth -= 1;
    c.popScope(mark);
}

fn checkFor(c: *Checker, f: ast.For) void {
    var elem: ?[]const u8 = null;
    if (f.range_end) |end| {
        var meet: ?[]const u8 = "int";
        for ([_]ast.Expr{ f.iter, end }) |e| {
            if (exprType(c, e, f.line, f.col)) |t| {
                if (!ast.isInt(t)) {
                    const what = if (u.eql(f.name, "_") and u.eql(f.iter.text, "0")) "`for n {` needs a whole number of times" else "a range `lo..hi` needs integer bounds";
                    c.d.err("E014", f.line, f.col, u.fmt("{s}, but `{s}` is `{s}`", .{ what, e.text, t }));
                } else if (meet) |m| {
                    meet = ast.unify(m, t);
                    if (meet == null) c.d.err("E014", f.line, f.col, u.fmt("the range `{s}..{s}` mixes `{s}` and `{s}`; convert one bound", .{ f.iter.text, end.text, m, baseType(t) }));
                }
            }
        }
        elem = meet orelse "int";
        if (f.iter.kind == .int and end.kind == .int and !u.eql(f.name, "_")) {
            const lo = std.fmt.parseInt(i64, f.iter.text, 10) catch 0;
            const hi = std.fmt.parseInt(i64, end.text, 10) catch 0;
            if (hi <= lo) c.d.warn("W115", f.line, f.col, u.fmt("`{d}..{d}` is empty (the end is excluded), so the loop never runs", .{ lo, hi }));
        }
    } else if (exprType(c, f.iter, f.line, f.col)) |t| {
        if (listElem(t)) |e| {
            elem = e;
        } else if (ast.isInt(t)) {
            // `for i in n {` counts from 0 up to n
            elem = baseType(t);
        } else {
            c.d.err("E014", f.line, f.col, u.fmt("`for` goes over a list `[T]`, a number `n` or a range `lo..hi`, but `{s}` is `{s}`", .{ f.iter.text, t }));
        }
    }
    const mark = c.scope.items.len;
    if (!u.eql(f.name, "_")) {
        if (c.lookup(f.name) != null or c.file.findLet(f.name) != null or ast.findConst(c.file, f.name) != null or c.file.findFn(f.name) != null) {
            c.d.err("E007", f.line, f.col, u.fmt("the loop variable `{s}` already exists; pick another name", .{f.name}));
        }
        u.append(Local, &c.scope, .{ .name = f.name, .ty = elem, .line = f.line, .col = f.col, .is_param = false, .is_loop = true });
    }
    if (f.index) |ix| {
        if (elem != null and listElem(exprType(c, f.iter, f.line, f.col) orelse "") == null) {
            c.d.err("E014", f.line, f.col, u.fmt("`for {s}, {s} in` goes over a list, but `{s}` isn't one", .{ ix, f.name, f.iter.text }));
        }
        if (c.lookup(ix) != null or u.eql(ix, f.name)) c.d.err("E007", f.line, f.col, u.fmt("the index `{s}` already exists; pick another name", .{ix}));
        u.append(Local, &c.scope, .{ .name = ix, .ty = "int", .line = f.line, .col = f.col, .is_param = false, .is_loop = true });
    }
    c.loop_depth += 1;
    checkBlock(c, f.body);
    c.loop_depth -= 1;
    c.popScope(mark);
}
