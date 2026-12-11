//! The C backend (SPEC.md 8.3): compiles everything that is code to C11, the
//! way emit.zig does for Zig. Only `|` lines are left as holes for the AI.
//!
//! How Yum maps to C:
//!   int -> int64_t, i8..u64 -> intN_t, float -> double, str -> const char *
//!   [T] -> yum_list_T { items, len, cap }     ?T -> yum_opt_T { has, value }
//!   enum -> enum + a table of names           union -> struct { tag; union as; }
//!   !T  -> T, with the error in `yum_err` (checked after every call that can fail)
//! Memory is never freed (as in the Zig backend: values live as long as the program).
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const canon = @import("canon.zig");
const refs = @import("refs.zig");
const lower = @import("lower.zig");
const emit = @import("emit.zig");
const Config = @import("config.zig").Config;

const Hole = emit.Hole;
const Compiled = emit.Compiled;

/// `kind = lib` with a `prefix`: the functions are static and only the
/// prefixed wrappers are visible to the linker.
pub var static_fns: bool = false;

/// The program includes C headers of its own, whose type names may be the
/// same as Yum types.
pub var guard_names: bool = false;

/// `[T]` and `?T` types the compiled functions use; their typedefs go in the
/// `types` section. Filled by compileFn, which runs for every function on
/// every build before the file is put together.
var used_types: std.ArrayList([]const u8) = .empty;

/// The program uses a text builtin: the `types` section gets their runtime.
var used_text: bool = false;

/// The program calls `free` or `destroy`: the `types` section gets the
/// functions that free objects (MemOut).
var used_mem: bool = false;

// ---- names and types --------------------------------------------------------------

/// Names a Yum function or variable can't have in C: the keywords, and what
/// the headers of the runtime declare. Such a name gets a `_` after it.
const c_keywords = [_][]const u8{
    // keywords
    "auto",      "break",    "case",      "char",     "const",    "continue", "default",  "do",        "double",    "else",
    "enum",      "extern",   "float",     "for",      "goto",     "if",       "inline",   "int",       "long",      "register",
    "restrict",  "return",   "short",     "signed",   "sizeof",   "static",   "struct",   "switch",    "typedef",   "union",
    "unsigned",  "void",     "volatile",  "while",    "bool",     "true",     "false",    "NULL",      "main",      "errno",
    "stdin",     "stdout",   "stderr",    "asm",      "typeof",   "complex",  "unix",     "linux",
    // <math.h>
    "sin",       "cos",      "tan",       "asin",     "acos",     "atan",     "atan2",    "sinh",      "cosh",      "tanh",
    "exp",       "exp2",     "log",       "log2",     "log10",    "pow",      "sqrt",     "cbrt",      "hypot",     "ceil",
    "floor",     "round",    "trunc",     "fabs",     "fmod",     "fmin",     "fmax",     "fma",       "erf",       "gamma",
    "lgamma",    "tgamma",   "nan",       "rint",     "lround",   "remainder", "copysign", "frexp",    "ldexp",     "modf",
    "expm1",     "log1p",    "j0",        "j1",       "jn",       "y0",       "y1",       "yn",        "scalb",     "significand",
    // <stdlib.h>
    "abort",     "atexit",   "atof",      "atoi",     "atol",     "bsearch",  "calloc",   "div",       "exit",      "free",
    "getenv",    "labs",     "ldiv",      "malloc",   "qsort",    "rand",     "realloc",  "srand",     "strtod",    "strtol",
    "system",    "abs",      "random",    "srandom",  "setenv",   "mktemp",    "mkdir",
    // <stdio.h>
    "printf",    "fprintf",  "sprintf",   "snprintf", "scanf",    "puts",     "putchar",  "getchar",   "gets",      "fopen",
    "fclose",    "fread",    "fwrite",    "fgets",    "fputs",    "fflush",   "remove",   "rename",    "tmpfile",   "perror",
    "getc",      "putc",     "fseek",     "ftell",    "rewind",   "feof",     "ferror",   "getline",   "popen",     "pclose",
    // <string.h>
    "memcpy",    "memmove",  "memset",    "memcmp",   "memchr",   "strlen",   "strcpy",   "strncpy",   "strcat",    "strncat",
    "strcmp",    "strncmp",  "strchr",    "strrchr",  "strstr",   "strtok",   "strdup",   "strerror",  "index",     "rindex",
    // <ctype.h>
    "isalpha",   "isdigit",  "isalnum",   "isspace",  "isupper",  "islower",  "ispunct",  "isprint",   "toupper",   "tolower",
    // <time.h>
    "time",      "clock",    "difftime",  "mktime",   "localtime", "gmtime",  "strftime", "ctime",     "asctime",   "timer",
    // the file builtins' headers
    "read",      "write",    "open",      "close",    "link",     "unlink",   "access",   "sleep",     "pipe",      "dup",
    "fork",      "stat",     "mkdir",     "rmdir",    "chdir",    "signal",   "raise",    "min",       "max",       "select",
    "send",      "recv",     "bind",      "listen",   "accept",   "connect",  "socket",   "kill",      "wait",      "pause",
    "alarm",     "sync",     "truncate",  "nice",     "environ",  "optarg",   "optind",   "daylight",  "timezone",  "tzname",
};

/// A Yum name as a C identifier.
pub fn ident(name: []const u8) []const u8 {
    for (c_keywords) |k| if (u.eql(k, name)) return u.fmt("{s}_", .{name});
    return name;
}

fn fnName(name: []const u8) []const u8 {
    return if (u.eql(name, "main")) "main" else ident(name);
}

fn baseType(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

fn isList(t: []const u8) bool {
    const b = baseType(t);
    return b.len >= 2 and b[0] == '[';
}

fn isOpt(t: []const u8) bool {
    const b = baseType(t);
    return b.len > 1 and b[0] == '?';
}

fn elemOf(t: []const u8) ?[]const u8 {
    const b = baseType(t);
    return if (b.len >= 2 and b[0] == '[' and b[b.len - 1] == ']') u.trim(b[1 .. b.len - 1]) else null;
}

fn payloadOf(t: []const u8) []const u8 {
    const b = baseType(t);
    return if (b.len > 1 and b[0] == '?') b[1..] else b;
}

fn isFloat(t: []const u8) bool {
    return u.eql(baseType(t), "float");
}

fn isOp(op: []const u8, comptime ops: []const []const u8) bool {
    inline for (ops) |o| if (u.eql(op, o)) return true;
    return false;
}

/// `[int]` -> `list_int`, `?Hero` -> `opt_Hero`: the part of a typedef's name.
fn mangle(t: []const u8) []const u8 {
    const b = baseType(t);
    if (elemOf(b)) |e| return u.fmt("list_{s}", .{mangle(e)});
    if (ast.pointee(b)) |p| return u.fmt("ptr_{s}", .{mangle(p)});
    if (isOpt(b)) return u.fmt("opt_{s}", .{mangle(b[1..])});
    return b;
}

pub fn cType(file: ast.File, t: []const u8) []const u8 {
    const b = baseType(t);
    // `*T` is `T *`
    if (ast.pointee(b)) |p| {
        const inner = cType(file, p);
        return if (u.endsWith(inner, "*")) u.fmt("{s}*", .{inner}) else u.fmt("{s} *", .{inner});
    }
    if (isList(b) or isOpt(b)) return u.fmt("yum_{s}", .{mangle(b)});
    if (u.eql(b, "int")) return "int64_t";
    if (u.eql(b, "float")) return "double";
    if (u.eql(b, "str")) return "const char *";
    if (u.eql(b, "never") or u.eql(b, "void")) return "void";
    if (u.eql(b, "bool")) return "bool";
    if (ast.isSizedInt(b)) return u.fmt("{s}int{s}_t", .{ if (b[0] == 'u') "u" else "", b[1..] });
    if (ast.findType(file, b)) |td| if ((td.kind == .@"opaque" and td.is_extern) or td.kind == .class) return u.fmt("{s} *", .{b});
    return b;
}

/// Every line of `text` with `pad` before it (empty lines stay empty).
fn indentText(text: []const u8, pad: []const u8) []const u8 {
    var s: u.Str = .empty;
    for (u.splitLines(u.trimRight(text))) |l| {
        if (l.len > 0) u.put(&s, pad);
        u.put(&s, l);
        u.put(&s, "\n");
    }
    return s.items;
}

/// `Type name`, with no space after a `*`.
fn decl(ty: []const u8, name: []const u8) []const u8 {
    return if (u.endsWith(ty, "*")) u.fmt("{s}{s}", .{ ty, name }) else u.fmt("{s} {s}", .{ ty, name });
}

/// Remember that the program uses the list or optional type `t` (and the
/// ones inside it).
fn use(t: []const u8) void {
    const b = baseType(t);
    if (ast.pointee(b)) |p| return use(p);
    if (!isList(b) and !isOpt(b)) return;
    use(if (elemOf(b)) |e| e else b[1..]);
    for (used_types.items) |o| if (u.eql(o, b)) return;
    u.append([]const u8, &used_types, b);
}

/// The typedef of one list or optional type, guarded so it may appear twice.
fn typedefOf(file: ast.File, t: []const u8, bare: bool) []const u8 {
    const m = mangle(t);
    var s: u.Str = .empty;
    if (!bare) u.putf(&s, "#ifndef YUM_T_{s}\n#define YUM_T_{s}\n", .{ m, m });
    if (elemOf(t)) |e| {
        u.putf(&s, "typedef struct {{ {s}; int64_t len, cap; }} yum_{s};\n", .{ decl(cType(file, e), "*items"), m });
    } else {
        const p = cType(file, t[1..]);
        u.putf(&s, "typedef struct {{ bool has; {s}; }} yum_{s};\n", .{ decl(p, "value"), m });
        if (!bare) u.putf(&s, "static inline {s}(yum_{s} o, {s}) {{ return o.has ? o.value : d; }}\n", .{ decl(p, u.fmt("yum_or_{s}", .{m[4..]})), m, decl(p, "d") });
        if (!bare) u.putf(&s, "static inline yum_{s} yum_oro_{s}(yum_{s} a, yum_{s} b) {{ return a.has ? a : b; }}\n", .{ m, m[4..], m, m });
    }
    if (!bare) u.put(&s, "#endif\n");
    return s.items;
}

/// The value a `T` has before anything is assigned: 0, "", an empty list, a
/// struct with its defaults.
fn zeroExpr(file: ast.File, t: []const u8, depth: usize) []const u8 {
    const b = baseType(t);
    if (u.eql(b, "void") or u.eql(b, "never")) return "";
    if (isList(b) or isOpt(b)) return u.fmt("({s}){{0}}", .{cType(file, b)});
    if (ast.isInt(b) or u.eql(b, "float")) return "0";
    if (u.eql(b, "bool")) return "false";
    if (u.eql(b, "str")) return "\"\"";
    const td = ast.findType(file, b) orelse return "0";
    return switch (td.kind) {
        .@"opaque" => if (td.is_extern) "NULL" else u.fmt("({s}){{0}}", .{b}),
        .class => "NULL",
        .@"enum" => u.fmt("{s}_{s}", .{ td.name, td.fields[0].name }),
        .@"union" => u.fmt("({s}){{0}}", .{td.name}),
        .@"struct" => blk: {
            if (depth > 16) break :blk u.fmt("({s}){{0}}", .{td.name});
            var cx: Cx = .{ .z = .{ .file = file } };
            break :blk cx.structLit(td.*, &.{}, depth + 1);
        },
    };
}

// ---- expressions ------------------------------------------------------------------

pub const Cx = struct {
    /// Scope and static types: the same as for Zig.
    z: emit.Cx,
    /// A call that can fail was compiled since this was last cleared.
    fails: bool = false,
    labels: u32 = 0,
    /// Statements to run before the one being compiled: calls that can fail
    /// and give a value, each followed by its check (Zig's `try`).
    pre: std.ArrayList([]const u8) = .empty,
    /// What a function does when a call in it failed: `return 0;`, say.
    /// Empty outside function bodies (laws): then nothing is hoisted.
    on_fail: []const u8 = "",
    /// In `main`: an error that gets this far ends the program, and says at which Yum line.
    in_main: bool = false,
    /// The call being compiled is a statement of its own.
    statement: bool = false,
    /// Source line of the statement being compiled (0: none).
    line: u32 = 0,
    /// The compiled `defer`s a `return` here runs, the next to run first.
    exit_defers: []const u8 = "",

    /// Where the statement being compiled is in the Yum source, as a C string
    /// that starts a message: `"hello.yum line 12: "`.
    fn where(cx: *Cx) []const u8 {
        if (cx.line == 0) return "\"\"";
        if (ast.sourceOf(cx.line)) |s| return u.fmt("\"{s} line {d}: \"", .{ s.path, cx.line - s.base });
        return u.fmt("\"{s} line {d}: \"", .{ cx.z.file.path, cx.line });
    }

    /// `text` in a temporary that is set before the statement being compiled.
    fn temp(cx: *Cx, text: []const u8, ty: []const u8) []const u8 {
        const b = baseType(ty);
        if (u.eql(b, "void") or u.eql(b, "[]") or b.len == 0) return text;
        const name = u.fmt("yum_t{d}", .{cx.labels});
        cx.labels += 1;
        u.append([]const u8, &cx.pre, u.fmt("{s} = {s};", .{ decl(cx.ct(b), name), text }));
        return name;
    }

    /// Argument `i` of a call: when another argument does something (calls a
    /// function, changes a list), each argument is worked out on a line of
    /// its own, first to last. C leaves the order open; Yum doesn't.
    fn inOrder(cx: *Cx, args: []const ast.Expr, i: usize, text: []const u8, ty: []const u8) []const u8 {
        if (args.len < 2 or cx.on_fail.len == 0 or isLiteral(args[i])) return text;
        var doing = false;
        for (args, 0..) |a, k| {
            if (k != i and impure(cx.z.file, a)) doing = true;
        }
        // the last argument runs after the others anyway, unless one of them reads what it changes
        if (!doing) return text;
        return cx.temp(text, ty);
    }

    /// `text` is a call that can fail and gives a `ret`.
    /// `a and b`, `a or b`. When `b` needs statements of its own (a call that
    /// can fail is checked before its value is used), they may only run when
    /// `a` asks for `b`, as in Yum.
    fn lazy(cx: *Cx, le: ast.Expr, re: ast.Expr, is_and: bool) []const u8 {
        const l = cx.expr(le);
        const mark = cx.pre.items.len;
        const r = cx.expr(re);
        if (cx.pre.items.len == mark) return u.fmt("({s} {s} {s})", .{ l, if (is_and) "&&" else "||", r });
        const inner = u.gpa.dupe([]const u8, cx.pre.items[mark..]) catch u.oom();
        cx.pre.shrinkRetainingCapacity(mark);
        const tmp = u.fmt("yum_t{d}", .{cx.labels});
        cx.labels += 1;
        u.append([]const u8, &cx.pre, u.fmt("bool {s} = {s};", .{ tmp, l }));
        u.append([]const u8, &cx.pre, u.fmt("if ({s}{s}) {{", .{ if (is_and) "" else "!", tmp }));
        for (inner) |line| u.append([]const u8, &cx.pre, u.fmt("    {s}", .{line}));
        u.append([]const u8, &cx.pre, u.fmt("    {s} = {s};", .{ tmp, r }));
        u.append([]const u8, &cx.pre, "}");
        return tmp;
    }

    /// What a statement does when the call before it failed: the `defer`s
    /// that are waiting run first, as on any `return`.
    fn onFail(cx: *Cx) []const u8 {
        const ret = if (cx.in_main) u.fmt("return yum_exit({s});", .{cx.where()}) else cx.on_fail;
        if (cx.exit_defers.len == 0) return ret;
        return u.fmt("{{\n{s}    {s}\n}}", .{ indentText(cx.exit_defers, "    "), ret });
    }

    fn failing(cx: *Cx, text: []const u8, ret: []const u8, top: bool) []const u8 {
        const b = baseType(ret);
        if (top or cx.on_fail.len == 0 or u.eql(b, "void") or u.eql(b, "never")) {
            cx.fails = true;
            return text;
        }
        const tmp = u.fmt("yum_t{d}", .{cx.labels});
        cx.labels += 1;
        u.append([]const u8, &cx.pre, u.fmt("{s} = {s};", .{ decl(cx.ct(b), tmp), text }));
        u.append([]const u8, &cx.pre, u.fmt("if (yum_err) {s}", .{cx.onFail()}));
        return tmp;
    }

    fn file(cx: *Cx) ast.File {
        return cx.z.file;
    }

    fn ct(cx: *Cx, t: []const u8) []const u8 {
        use(t);
        return cType(cx.z.file, t);
    }

    fn typeOf(cx: *Cx, e: ast.Expr) []const u8 {
        return cx.z.typeOf(e);
    }

    /// `e` where its value is kept (a variable, a field, a list item): a list
    /// that belongs to another variable is copied, so the two never share
    /// their items. Lists are values, like everything else in Yum.
    pub fn stored(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        const z = cx.exprAs(e, want_type);
        if (!isList(want_type) or (e.kind != .ident and e.kind != .field and e.kind != .index)) return z;
        return u.fmt("YUM_CLONE({s})", .{z});
    }

    /// `e` as the value a function returns: a local list is handed over as it
    /// is, any other list is copied.
    pub fn returned(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        if (e.kind == .ident and cx.z.lookup(e.text) != null and !cx.is_param(e.text)) return cx.exprAs(e, want_type);
        return cx.stored(e, want_type);
    }

    /// `name` is a parameter that no local hides.
    fn is_param(cx: *Cx, name: []const u8) bool {
        if (cx.z.isParam(name) == null) return false;
        var n: usize = 0;
        for (cx.z.scope.items) |v| if (u.eql(v.name, name)) {
            n += 1;
        };
        return n <= 1; // compileFn puts the parameters in the scope too
    }

    /// `e` where a `want` is expected: a value becomes a `?T`, an integer
    /// takes the wanted size, a list literal the wanted item type.
    pub fn exprAs(cx: *Cx, e: ast.Expr, want_type: []const u8) []const u8 {
        const want = baseType(want_type);
        if (isOpt(want)) {
            if (e.kind == .null_lit) return u.fmt("({s}){{0}}", .{cx.ct(want)});
            const got = cx.typeOf(e);
            if (isOpt(got)) return cx.expr(e);
            return u.fmt("({s}){{ true, {s} }}", .{ cx.ct(want), cx.exprAs(e, want[1..]) });
        }
        if (e.kind == .list) return cx.listLit(e, elemOf(want));
        if (ast.isInt(want) and !u.eql(want, "int")) {
            const got = baseType(cx.typeOf(e));
            if (ast.isInt(got) and !u.eql(got, want)) return u.fmt("({s})({s})", .{ cx.ct(want), cx.expr(e) });
        }
        return cx.expr(e);
    }

    fn listLit(cx: *Cx, e: ast.Expr, want_elem: ?[]const u8) []const u8 {
        const el = want_elem orelse elemOf(cx.typeOf(e)) orelse "int";
        const lt = cx.ct(u.fmt("[{s}]", .{el}));
        if (e.items.len == 0) return u.fmt("({s}){{0}}", .{lt});
        const et = cx.ct(el);
        var s: u.Str = .empty;
        u.putf(&s, "({s}){{ yum_copy(({s}){{", .{ lt, decl(et, "[]") });
        for (e.items, 0..) |it, i| u.putf(&s, "{s} {s}", .{ if (i > 0) "," else "", cx.stored(it, el) });
        u.putf(&s, " }}, sizeof({s}) * {d}), {d}, {d} }}", .{ decl(et, ""), e.items.len, e.items.len, e.items.len });
        return s.items;
    }

    /// `(T){ .a = x, ... }`: the fields given, and for the others their
    /// default or zero value (C would leave a str NULL).
    fn structLit(cx: *Cx, td: ast.TypeDecl, given: []const ast.FieldInit, depth: usize) []const u8 {
        var s: u.Str = .empty;
        u.putf(&s, "({s}){{", .{td.name});
        var any = false;
        for (td.fields) |f| {
            const ft = f.ty orelse continue;
            var v: ?[]const u8 = null;
            for (given) |g| if (u.eql(g.name, f.name)) {
                v = cx.stored(g.value, ft);
            };
            if (v == null) {
                if (f.default) |d| {
                    v = cx.exprAs(d, ft);
                } else {
                    const z = zeroExpr(cx.z.file, ft, depth);
                    // plain zeroes are what C fills in by itself
                    if (!u.eql(z, "0") and !u.eql(z, "false") and !u.endsWith(z, "{0}") and !u.eql(z, "NULL")) v = z;
                    use(ft);
                }
            }
            if (v) |val| {
                u.putf(&s, "{s} .{s} = {s}", .{ if (any) "," else "", ident(f.name), val });
                any = true;
            }
        }
        u.put(&s, if (any) " }" else "0}");
        return s.items;
    }

    /// An integer literal: Yum allows `1_000`, C doesn't.
    fn number(text: []const u8) []const u8 {
        if (std.mem.indexOfScalar(u8, text, '_') == null) return text;
        var s: u.Str = .empty;
        for (text) |ch| if (ch != '_') s.append(u.gpa, ch) catch u.oom();
        return s.items;
    }

    fn simple(e: ast.Expr) bool {
        return e.kind == .ident or (e.kind == .field and simple(e.lhs.?.*));
    }

    pub fn expr(cx: *Cx, e: ast.Expr) []const u8 {
        switch (e.kind) {
            .string, .boolean => return e.text,
            .int, .float => return number(e.text),
            .null_lit => return "{0}",
            .ident => {
                if (cx.z.lookup(e.text) == null) if (cx.z.isParam(e.text) != null) return u.fmt("{s}{s}", .{ cx.z.param_prefix, ident(e.text) });
                if (cx.z.isMathConst(e.text)) return if (u.eql(e.text, "pi")) "3.14159265358979323846264338327950288" else "6.28318530717958647692528676655900577";
                return ident(e.text);
            },
            .field => {
                const base = e.lhs.?.*;
                if (base.kind == .ident) if (ast.findType(cx.z.file, base.text)) |td| {
                    if (td.kind == .@"union") return u.fmt("({s}){{ .tag = {s}_{s} }}", .{ td.name, td.name, e.op });
                    return u.fmt("{s}_{s}", .{ td.name, e.op });
                };
                const whole = baseType(cx.typeOf(base));
                // `p.hp` on a pointer: `p->hp` (`(*p)->hp` when it points at an object)
                if (ast.pointee(whole)) |pt| {
                    const through = if (ast.isClass(pt)) u.fmt("(*{s})", .{cx.expr(base)}) else cx.expr(base);
                    if (u.eql(e.op, "len") and isList(pt)) return u.fmt("{s}->len", .{through});
                    if (u.eql(e.op, "len") and u.eql(pt, "str")) return u.fmt("(int64_t)strlen(*{s})", .{cx.expr(base)});
                    return u.fmt("{s}->{s}", .{ through, ident(e.op) });
                }
                const bt = whole;
                if (u.eql(e.op, "len") and isList(bt)) return u.fmt("({s}).len", .{cx.expr(base)});
                if (u.eql(e.op, "len") and u.eql(bt, "str")) return u.fmt("(int64_t)strlen({s})", .{cx.expr(base)});
                // an object is a pointer
                if (ast.isClass(bt)) return u.fmt("{s}->{s}", .{ cx.expr(base), ident(e.op) });
                return u.fmt("{s}.{s}", .{ cx.expr(base), ident(e.op) });
            },
            .struct_lit => {
                const td = ast.findType(cx.z.file, e.op) orelse return u.fmt("({s}){{0}}", .{e.op});
                const lit = cx.structLit(td.*, e.fields, 0);
                // an object of a class lives on the heap until `free` or `destroy`
                if (td.kind == .class) return u.fmt("(({s} *)yum_copy(&{s}, sizeof({s})))", .{ td.name, lit, td.name });
                return lit;
            },
            .list => return cx.listLit(e, null),
            .index => {
                const base = e.lhs.?.*;
                const b = cx.expr(base);
                if (ast.recordField(cx.z.file, baseType(cx.typeOf(base)), e.rhs.?.*)) |f| return u.fmt("({s}).{s}", .{ b, f.name });
                // the bounds are checked when the list can be named twice without running anything twice
                if (simple(base)) return u.fmt("{s}.items[yum_at({s}, {s}.len, {s})]", .{ b, cx.expr(e.rhs.?.*), b, cx.where() });
                return u.fmt("({s}).items[{s}]", .{ b, cx.expr(e.rhs.?.*) });
            },
            .call => return cx.call(e.call.?.*),
            .unary => {
                const z = cx.expr(e.lhs.?.*);
                if (u.eql(e.op, "&")) return u.fmt("&{s}", .{z});
                if (u.eql(e.op, "*")) return u.fmt("(*{s})", .{z});
                return if (u.eql(e.op, "not")) u.fmt("!({s})", .{z}) else u.fmt("-({s})", .{z});
            },
            .binary => {
                const op = e.op;
                const le = e.lhs.?.*;
                const re = e.rhs.?.*;
                if (u.eql(op, "=>")) return u.fmt("(!({s}) || ({s}))", .{ cx.expr(le), cx.expr(re) });
                if (u.eql(op, "orelse")) {
                    const lt = baseType(cx.typeOf(le));
                    const m = mangle(payloadOf(lt));
                    use(lt);
                    // the right side only runs when the left one is null, as in Yum
                    const opt_r = isOpt(cx.typeOf(re));
                    const l_text = cx.expr(le);
                    const mid = cx.pre.items.len;
                    const r_text = if (opt_r) cx.expr(re) else cx.exprAs(re, payloadOf(lt));
                    if (cx.on_fail.len > 0 and (cx.pre.items.len > mid or impure(cx.z.file, re))) {
                        const inner = u.gpa.dupe([]const u8, cx.pre.items[mid..]) catch u.oom();
                        cx.pre.shrinkRetainingCapacity(mid);
                        const o = u.fmt("yum_t{d}", .{cx.labels});
                        const v = u.fmt("yum_t{d}", .{cx.labels + 1});
                        cx.labels += 2;
                        u.append([]const u8, &cx.pre, u.fmt("{s} = {s};", .{ decl(cx.ct(lt), o), l_text }));
                        u.append([]const u8, &cx.pre, u.fmt("{s};", .{decl(cx.ct(if (opt_r) lt else payloadOf(lt)), v)}));
                        u.append([]const u8, &cx.pre, u.fmt("if ({s}.has) {{ {s} = {s}{s}; }} else {{", .{ o, v, o, if (opt_r) "" else ".value" }));
                        for (inner) |line| u.append([]const u8, &cx.pre, u.fmt("    {s}", .{line}));
                        u.append([]const u8, &cx.pre, u.fmt("    {s} = {s};", .{ v, r_text }));
                        u.append([]const u8, &cx.pre, "}");
                        return v;
                    }
                    if (opt_r) return u.fmt("yum_oro_{s}({s}, {s})", .{ m, l_text, r_text });
                    return u.fmt("yum_or_{s}({s}, {s})", .{ m, l_text, r_text });
                }
                if (u.eql(op, "and")) return cx.lazy(le, re, true);
                if (u.eql(op, "or")) return cx.lazy(le, re, false);
                // `x == null`, `x != null`
                if (isOp(op, &.{ "==", "!=" }) and (le.kind == .null_lit or re.kind == .null_lit)) {
                    const other = if (le.kind == .null_lit) re else le;
                    return u.fmt("({s}({s}).has)", .{ if (u.eql(op, "==")) "!" else "", cx.expr(other) });
                }
                const lt = baseType(cx.typeOf(le));
                if (u.eql(lt, "str") and u.eql(op, "+")) {
                    used_text = true;
                    return u.fmt("yum_s_concat({s}, {s})", .{ cx.expr(le), cx.expr(re) });
                }
                if (u.eql(lt, "str") and isOp(op, &.{ "==", "!=" })) {
                    return u.fmt("(strcmp({s}, {s}) {s} 0)", .{ cx.expr(le), cx.expr(re), op });
                }
                // C doesn't say which side runs first; Yum runs the left one first
                if (u.eql(op, "^")) {
                    if (isFloat(cx.typeOf(le)) or isFloat(cx.typeOf(re))) return u.fmt("pow((double)({s}), (double)({s}))", .{ cx.expr(le), cx.expr(re) });
                    return u.fmt("(({s})yum_powi({s}, {s}, {s}))", .{ cx.ct(lt), cx.expr(le), cx.expr(re), cx.where() });
                }
                var l = cx.expr(le);
                if (impure(cx.z.file, re) and !isLiteral(le) and cx.on_fail.len > 0) l = cx.temp(l, lt);
                var r = cx.expr(re);
                if (ast.isInt(lt)) {
                    const rt = baseType(cx.typeOf(re));
                    // integers of different types: compared and combined as the type they meet in
                    if (ast.isInt(rt) and !u.eql(lt, rt)) {
                        const m = cx.z.meetOp(op, le, re);
                        if (isOp(op, &.{ "==", "!=", "<", "<=", ">", ">=" })) {
                            l = u.fmt("(int64_t)({s})", .{l});
                            r = u.fmt("(int64_t)({s})", .{r});
                        } else if (!isFloat(m)) {
                            // (the texts are converted, not compiled again: a side may have been hoisted)
                            if (!u.eql(lt, m)) l = u.fmt("({s})({s})", .{ cx.ct(m), l });
                            if (!u.eql(rt, m)) r = u.fmt("({s})({s})", .{ cx.ct(m), r });
                        }
                    }
                }
                // dividing by zero stops the program with the Yum line, as an index outside a list does
                if (isOp(op, &.{ "/", "%" }) and ast.isInt(lt) and ast.isInt(baseType(cx.typeOf(re))) and !(re.kind == .int and !u.eql(re.text, "0"))) {
                    const m = cx.z.meetOp(op, le, re);
                    if (!u.eql(m, "u64")) return u.fmt("(({s})yum_{s}({s}, {s}, {s}))", .{ cx.ct(m), if (u.eql(op, "/")) "div" else "rem", l, r, cx.where() });
                }
                return u.fmt("({s} {s} {s})", .{ l, if (u.eql(op, "xor")) "^" else op, r });
            },
        }
    }

    /// `print(a, b)`: one printf.
    fn printCall(cx: *Cx, c: ast.Call) []const u8 {
        var fmt_s: u.Str = .empty;
        var args: u.Str = .empty;
        for (c.args, 0..) |a, i| {
            if (i > 0) u.put(&fmt_s, " ");
            const t = baseType(cx.typeOf(a));
            const z = cx.inOrder(c.args, i, cx.expr(a), t);
            if (u.eql(t, "str")) {
                u.put(&fmt_s, "%s");
                u.putf(&args, ", {s}", .{z});
            } else if (ast.isInt(t)) {
                u.put(&fmt_s, if (t[0] == 'u') "%llu" else "%lld");
                u.putf(&args, ", ({s}long long)({s})", .{ if (t[0] == 'u') "unsigned " else "", z });
            } else if (isFloat(t)) {
                u.put(&fmt_s, "%s");
                u.putf(&args, ", yum_float({s})", .{z});
            } else if (u.eql(t, "bool")) {
                u.put(&fmt_s, "%s");
                u.putf(&args, ", ({s}) ? \"true\" : \"false\"", .{z});
            } else {
                u.put(&fmt_s, "%s");
                u.putf(&args, ", {s}_names[{s}]", .{ t, z });
            }
        }
        return u.fmt("printf(\"{s}\\n\"{s})", .{ fmt_s.items, args.items });
    }

    /// `rand(...)` and `n!` (`factorial(n)`), through the prelude's helpers.
    fn mathCall(cx: *Cx, c: ast.Call) []const u8 {
        if (u.eql(c.name, "factorial")) return u.fmt("(({s})yum_factorial({s}, {s}))", .{ cx.ct(baseType(cx.typeOf(c.args[0]))), cx.expr(c.args[0]), cx.where() });
        if (c.args.len == 0) return "yum_rand_unit()";
        if (isFloat(cx.typeOf(c.args[0])) or (c.args.len == 2 and isFloat(cx.typeOf(c.args[1])))) {
            if (c.args.len == 1) return u.fmt("(yum_rand_unit() * (double)({s}))", .{cx.expr(c.args[0])});
            return u.fmt("yum_rand_between_f((double)({s}), (double)({s}))", .{ cx.expr(c.args[0]), cx.expr(c.args[1]) });
        }
        const t = cx.ct(baseType(cx.typeOf(c.args[0])));
        if (c.args.len == 1) return u.fmt("(({s})yum_rand_below({s}, {s}))", .{ t, cx.expr(c.args[0]), cx.where() });
        return u.fmt("(({s})yum_rand_between({s}, {s}, {s}))", .{ t, cx.expr(c.args[0]), cx.expr(c.args[1]), cx.where() });
    }

    fn builtin(cx: *Cx, c: ast.Call) ?[]const u8 {
        const name = c.name;
        if (u.eql(name, "rand") or u.eql(name, "factorial")) return cx.mathCall(c);
        if (c.args.len == 2) {
            if (u.eql(name, "append")) {
                const el = elemOf(cx.typeOf(c.args[0]));
                return u.fmt("YUM_PUSH({s}, {s})", .{ cx.expr(c.args[0]), if (el) |t| cx.stored(c.args[1], t) else cx.expr(c.args[1]) });
            }
            if (u.eql(name, "min") or u.eql(name, "max")) {
                const m = cx.z.meet(c.args[0], c.args[1]);
                if (isFloat(m)) return u.fmt("yum_{s}_f({s}, {s})", .{ name, cx.expr(c.args[0]), cx.expr(c.args[1]) });
                return u.fmt("({s})yum_{s}_i({s}, {s})", .{ cx.ct(m), name, cx.expr(c.args[0]), cx.expr(c.args[1]) });
            }
            return null;
        }
        if (c.args.len != 1) return null;
        const arg = c.args[0];
        const a = cx.expr(arg);
        const at = baseType(cx.typeOf(arg));
        if (u.eql(name, "float")) return u.fmt("(double)({s})", .{a});
        if (u.eql(name, "int") or ast.isSizedInt(name)) return u.fmt("({s})({s})", .{ cx.ct(name), a });
        if (u.eql(name, "len")) return if (isList(at)) u.fmt("({s}).len", .{a}) else u.fmt("(int64_t)strlen({s})", .{a});
        if (u.eql(name, "abs")) return if (isFloat(at)) u.fmt("fabs({s})", .{a}) else u.fmt("({s})yum_abs_i({s})", .{ cx.ct(at), a });
        if (ast.isMathFn(name)) {
            if (u.eql(name, "floor") or u.eql(name, "ceil") or u.eql(name, "round")) return u.fmt("((int64_t){s}((double)({s})))", .{ name, a });
            return u.fmt("{s}((double)({s}))", .{ if (u.eql(name, "ln")) "log" else name, a });
        }
        if (u.eql(name, "assert")) return u.fmt("if (!({s})) yum_panic({s} \"assert failed: {s}\")", .{ a, cx.where(), emit.escape(arg.text) });
        if (u.eql(name, "free") or u.eql(name, "destroy")) {
            // the functions are generated in the `types` section (MemOut)
            used_mem = true;
            const fun = if (u.eql(name, "free")) "yum_release_" else "yum_destroy_";
            if (isOpt(at)) return u.fmt("({{ {s} yum_fo = {s}; if (yum_fo.has) {s}{s}(yum_fo.value); }})", .{ cx.ct(at), a, fun, at[1..] });
            return u.fmt("{s}{s}({s})", .{ fun, at, a });
        }
        return null;
    }

    pub fn call(cx: *Cx, c: ast.Call) []const u8 {
        const top = cx.statement;
        cx.statement = false;
        if (std.mem.indexOfScalar(u8, c.name, '.')) |dot| {
            // `Type.variant(value)`
            const tname = c.name[0..dot];
            const vname = c.name[dot + 1 ..];
            const payload = if (ast.findType(cx.z.file, tname)) |td| (if (td.field(vname)) |v| v.ty else null) else null;
            return u.fmt("({s}){{ .tag = {s}_{s}, .as.{s} = {s} }}", .{ tname, tname, vname, ident(vname), if (payload) |t| cx.stored(c.args[0], t) else cx.expr(c.args[0]) });
        }
        const callee = cx.z.file.findFn(c.name);
        if (callee == null) {
            if (u.eql(c.name, "print")) return cx.printCall(c);
            if (cx.builtin(c)) |z| return z;
            if (ast.isListMutator(c.name) and !u.eql(c.name, "append") and c.args.len > 0) {
                const l = cx.expr(c.args[0]);
                const el = elemOf(cx.typeOf(c.args[0])) orelse "int";
                if (u.eql(c.name, "remove") and c.args.len == 2) return u.fmt("YUM_REMOVE({s}, {s}, {s})", .{ l, cx.where(), cx.expr(c.args[1]) });
                if (u.eql(c.name, "insert") and c.args.len == 3) return u.fmt("YUM_INSERT({s}, {s}, {s}, {s})", .{ l, cx.where(), cx.expr(c.args[1]), cx.stored(c.args[2], el) });
                if (u.eql(c.name, "pop")) return u.fmt("YUM_POP({s}, {s})", .{ l, cx.where() });
                if (u.eql(c.name, "clear")) return u.fmt("{s}.len = 0", .{l});
                if (u.eql(c.name, "reverse")) return u.fmt("YUM_REVERSE({s})", .{l});
                if (u.eql(c.name, "sort")) return u.fmt("YUM_SORT({s}, yum_cmp_{s})", .{ l, if (u.eql(el, "str") or u.eql(el, "float") or u.eql(el, "int")) el else el });
            }
            if ((u.eql(c.name, "contains") or u.eql(c.name, "find")) and c.args.len == 2 and isList(cx.typeOf(c.args[0]))) {
                const el = elemOf(cx.typeOf(c.args[0])) orelse "int";
                const index = u.fmt("{s}({s}, {s})", .{ if (u.eql(el, "str")) "YUM_INDEX_STR" else "YUM_INDEX", cx.expr(c.args[0]), cx.exprAs(c.args[1], el) });
                if (u.eql(c.name, "contains")) return u.fmt("({s} >= 0)", .{index});
                use("?int");
                return u.fmt("({{ int64_t yum_fx = {s}; (yum_opt_int){{ yum_fx >= 0, yum_fx < 0 ? 0 : yum_fx }}; }})", .{index});
            }
            if (ast.findTextBuiltin(c.name)) |tb| {
                used_text = true;
                use("[str]");
                use("?int");
                use("?float");
                var s: u.Str = .empty;
                u.putf(&s, "yum_s_{s}(", .{tb.name});
                for (c.args, 0..) |a, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", if (i < tb.params.len) cx.exprAs(a, tb.params[i]) else cx.expr(a) });
                u.put(&s, ")");
                return s.items;
            }
            if (u.eql(c.name, "str") and c.args.len == 1) {
                // what `print` shows for the value
                const t = baseType(cx.typeOf(c.args[0]));
                const z = cx.expr(c.args[0]);
                if (u.eql(t, "str")) return z;
                if (isFloat(t)) return u.fmt("yum_float({s})", .{z});
                if (u.eql(t, "bool")) return u.fmt("(({s}) ? \"true\" : \"false\")", .{z});
                if (ast.isInt(t)) return u.fmt("{s}({s})", .{ if (t[0] == 'u') "yum_uint_text" else "yum_int_text", z });
                return u.fmt("{s}_names[{s}]", .{ t, z });
            }
            if (ast.findFileBuiltin(c.name)) |fb| {
                var s: u.Str = .empty;
                u.putf(&s, "yum_fs_{s}(", .{if (u.startsWith(fb.name, "open_")) "open" else fb.name});
                for (c.args, 0..) |a, i| u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", cx.expr(a) });
                u.put(&s, ")");
                if (fb.ret[0] == '!') return cx.failing(s.items, fb.ret, top);
                return s.items;
            }
        }
        var s: u.Str = .empty;
        u.putf(&s, "{s}(", .{if (callee != null and callee.?.is_extern) c.name else fnName(c.name)});
        for (c.args, 0..) |a, i| {
            const want = if (callee) |f| (if (i < f.params.len) f.params[i].ty else null) else null;
            const text = if (want) |t| cx.exprAs(a, t) else cx.expr(a);
            u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", cx.inOrder(c.args, i, text, baseType(want orelse cx.typeOf(a))) });
        }
        u.put(&s, ")");
        if (callee) |f| {
            const rt = f.ret_type orelse "";
            if (rt.len > 0 and rt[0] == '!') return cx.failing(s.items, rt, top);
            if (f.is_extern) {
                // C's idea of a bool or a string, as Yum's
                if (u.eql(rt, "bool")) return u.fmt("({s} != 0)", .{s.items});
                if (u.eql(rt, "str")) return u.fmt("yum_text({s})", .{s.items});
                if (ast.isInt(rt) or u.eql(rt, "float")) return u.fmt("({s}){s}", .{ cx.ct(rt), s.items });
                if (ast.findType(cx.z.file, rt)) |td| if (td.kind == .@"enum") return u.fmt("({s}){s}", .{ rt, s.items });
            }
        }
        return s.items;
    }
};

// ---- statements -------------------------------------------------------------------

const Emitter = struct {
    cx: Cx,
    filler: []const []const u8,
    /// Prose that needed no hole (lower.zig).
    lowered: usize = 0,
    /// A `return` without a value of its own.
    bare: []const u8 = "return;",
    out: u.Str = .empty,
    holes: std.ArrayList(Hole) = .empty,
    laws_out: u.Str = .empty,
    /// Yum line of the statement being compiled: its first line of code gets a
    /// `// L<n>` tag (see emit.zig), which `yumc debug` turns into `#line`.
    mark: u32 = 0,
    /// The blocks being compiled, innermost last, with their `defer`s.
    frames: std.ArrayList(Frame) = .empty,

    /// A block. C has no `defer`: each one's compiled body is written again
    /// wherever the block is left (its end, a `<-`, an `X` or `U`, an error
    /// passed on), the last one first.
    const Frame = struct {
        defers: std.ArrayList([]const u8) = .empty,
        /// A loop body: where `X` and `U` stop running `defer`s.
        loop: bool,
    };

    fn line(em: *Emitter, depth: usize, text: []const u8) void {
        if (std.mem.indexOfScalar(u8, text, '\n')) |nl| {
            em.line(depth, text[0..nl]);
            em.line(depth, text[nl + 1 ..]);
            return;
        }
        for (0..depth) |_| u.put(&em.out, "    ");
        u.put(&em.out, text);
        if (em.mark != 0 and text.len > 0 and !u.startsWith(text, "//") and text[0] != '#' and text[text.len - 1] != '\\') {
            u.putf(&em.out, " // L{d}", .{em.mark});
            em.mark = 0;
        }
        u.put(&em.out, "\n");
    }

    fn f(em: *Emitter) ast.Fn {
        return em.cx.z.f.?;
    }

    /// The calls that can fail, hoisted out of the expression just compiled:
    /// they run (and are checked) before the statement that uses their values.
    fn flush(em: *Emitter, depth: usize) void {
        for (em.cx.pre.items) |l| em.line(depth, l);
        em.cx.pre.clearRetainingCapacity();
    }

    /// After a statement that called a `!void` function: pass the error on.
    fn check(em: *Emitter, depth: usize) void {
        if (!em.cx.fails) return;
        em.cx.fails = false;
        em.line(depth, u.fmt("if (yum_err) {s}", .{em.cx.onFail()}));
    }

    fn newHole(em: *Emitter, kind: emit.HoleKind, text: []const u8, src_line: u32) *Hole {
        const id = u.fmt("{s}.{d}", .{ em.f().name, em.holes.items.len + 1 });
        u.append(Hole, &em.holes, .{ .id = id, .kind = kind, .text = canon.stripFiller(text, em.filler), .line = src_line, .refs = emit.holeRefs(&em.cx.z, text, .c) });
        return &em.holes.items[em.holes.items.len - 1];
    }

    fn block(em: *Emitter, stmts: []const ast.Stmt, depth: usize) void {
        em.blockIn(stmts, depth, false);
    }

    /// A block; `loop`: a loop's body.
    fn blockIn(em: *Emitter, stmts: []const ast.Stmt, depth: usize, loop: bool) void {
        const mark = em.cx.z.scope.items.len;
        defer em.cx.z.scope.shrinkRetainingCapacity(mark);
        u.append(Frame, &em.frames, .{ .loop = loop });
        defer {
            _ = em.frames.pop();
            em.cx.exit_defers = em.defersFrom(0);
        }
        for (stmts) |s| {
            em.stmt(s, depth);
            // `<-`, `X` and `U` ran the defers themselves
            if (s == .ret or s == .@"break" or s == .@"continue") return;
        }
        em.runDefers(em.frames.items.len - 1, depth);
    }

    /// The compiled `defer`s of the blocks from `from` to the innermost, in
    /// the order they run: the last one first.
    fn defersFrom(em: *Emitter, from: usize) []const u8 {
        var s: u.Str = .empty;
        var i = em.frames.items.len;
        while (i > from) {
            i -= 1;
            const ds = em.frames.items[i].defers.items;
            var k = ds.len;
            while (k > 0) {
                k -= 1;
                u.put(&s, ds[k]);
            }
        }
        return s.items;
    }

    fn runDefers(em: *Emitter, from: usize, depth: usize) void {
        const text = em.defersFrom(from);
        if (text.len == 0) return;
        const saved = em.mark;
        em.mark = 0;
        em.line(depth, u.trimRight(text));
        em.mark = saved;
    }

    /// The innermost loop body: what `X` and `U` leave.
    fn loopFrame(em: *Emitter) usize {
        var i = em.frames.items.len;
        while (i > 0) {
            i -= 1;
            if (em.frames.items[i].loop) return i;
        }
        return 0;
    }

    fn returnValue(em: *Emitter, v: ast.Expr, depth: usize) void {
        const rt = em.f().ret_type orelse "void";
        const val = em.cx.returned(v, rt);
        em.flush(depth);
        if (em.cx.exit_defers.len == 0) {
            em.line(depth, u.fmt("return {s};", .{val}));
            return;
        }
        // the value first, then the defers
        em.line(depth, u.fmt("{s} = {s};", .{ decl(em.cx.ct(baseType(rt)), "yum_ret"), val }));
        em.runDefers(0, depth);
        em.line(depth, "return yum_ret;");
    }

    /// The text of a condition; null for prose (a hole).
    fn condText(em: *Emitter, cond: ast.Cond) ?[]const u8 {
        return switch (cond) {
            .expr => |e| em.cx.expr(e),
            .prose => |t| if (lower.cond(&em.cx.z, t, em.filler)) |e| blk: {
                em.lowered += 1;
                break :blk em.cx.expr(e);
            } else null,
        };
    }

    /// `(a == b)` as `a == b`: the `if (...)` around it has parentheses of its own.
    fn unwrap(text: []const u8) []const u8 {
        if (text.len < 2 or text[0] != '(' or text[text.len - 1] != ')') return text;
        var depth: usize = 0;
        var quote = false;
        for (text, 0..) |ch, i| {
            if (ch == '"' and (i == 0 or text[i - 1] != '\\')) quote = !quote;
            if (quote) continue;
            if (ch == '(') depth += 1;
            if (ch == ')') {
                depth -= 1;
                if (depth == 0 and i != text.len - 1) return text;
            }
        }
        return text[1 .. text.len - 1];
    }

    /// `OPEN cond CLOSE`, the condition being `text` or a hole.
    fn condLines(em: *Emitter, cond: ast.Cond, text: ?[]const u8, src_line: u32, depth: usize, open: []const u8, close: []const u8) void {
        if (text) |t| {
            em.line(depth, u.fmt("{s}{s}{s}", .{ open, if (u.eql(open, "if (") or u.eql(open, "} else if (") or u.eql(open, "while (")) unwrap(t) else t, close }));
            return;
        }
        const h = em.newHole(.cond, cond.prose, src_line);
        em.line(depth, open);
        em.line(depth + 1, u.fmt("// yum:fill {s}", .{h.id}));
        em.line(depth, close);
    }

    fn stmt(em: *Emitter, s: ast.Stmt, depth: usize) void {
        em.cx.line = switch (s) {
            .bind => |b| b.line,
            .assign => |a| a.line,
            .call => |c| c.line,
            .ret => |r| r.line,
            .@"if" => |f_| f_.line,
            .@"while" => |w| w.line,
            .@"for" => |fo| fo.line,
            .match => |m| m.line,
            .@"defer" => |d| d.line,
            else => em.cx.line,
        };
        em.mark = switch (s) {
            .intent, .hint, .explicit => 0,
            else => em.cx.line,
        };
        switch (s) {
            .intent => |it| {
                if (it.has_block) {
                    const saved = em.out;
                    em.out = .empty;
                    em.blockIn(it.children, depth + 1, true);
                    const children = em.out.items;
                    em.out = saved;
                    const h = em.newHole(.block, it.text, it.line);
                    h.children = children;
                    em.line(depth, u.fmt("// yum:fill {s}", .{h.id}));
                } else if (lower.stmt(&em.cx.z, it.text, em.filler, it.line)) |code| {
                    // a sentence yumc can compile itself: no hole, no AI
                    em.lowered += 1;
                    em.line(depth, u.fmt("// | {s}", .{refs.plain(it.text)}));
                    em.stmt(code, depth);
                } else {
                    const h = em.newHole(.stmt, it.text, it.line);
                    em.line(depth, u.fmt("// yum:fill {s}", .{h.id}));
                }
            },
            .hint => |h| em.line(depth, u.fmt("// § {s}", .{refs.plain(h.text)})),
            .explicit => |e| {
                em.line(depth, u.fmt("// yum:L{d} explicit", .{e.line}));
                for (emit.dedent(e.raw)) |l| em.line(if (l.len > 0) depth else 0, l);
            },
            .ret => |r| {
                if (r.value) |v| em.returnValue(v, depth) else {
                    em.runDefers(0, depth);
                    em.line(depth, em.bare);
                }
            },
            .call => |c| {
                em.cx.statement = true;
                const text = em.cx.call(c);
                em.cx.statement = false;
                em.flush(depth);
                em.line(depth, u.fmt("{s};", .{text}));
                em.check(depth);
            },
            .attr => |a| em.line(depth, u.fmt("// ~ {s}: {s}", .{ a.key, a.value })),
            .law => |l| if (l.expr == null) {
                const h = em.newHole(.law, u.trim(l.text[1..]), l.line);
                u.putf(&em.laws_out, "\n#ifdef YUM_TEST\n// prose law {s}:{d} ({s}): {s}\nstatic int yum_prose_law_{s}_{d}(void) {{\n    // yum:fill {s}\n    return 1;\n}}\n#endif\n", .{ em.cx.z.file.path, l.line, em.f().name, h.text, em.f().name, l.line, h.id });
            } else {
                em.line(depth, u.fmt("// law: {s}", .{l.text}));
            },
            .bind => |b| em.bind(b, depth),
            .assign => |a| {
                const tt = baseType(em.cx.typeOf(a.target));
                const text = u.fmt("{s} {s} {s};", .{ em.cx.expr(a.target), a.op, em.cx.stored(a.value, tt) });
                em.flush(depth);
                em.line(depth, text);
            },
            .@"if" => |f_| {
                if (f_.unless) |un| {
                    const text = em.condText(un);
                    em.flush(depth);
                    em.condLines(un, text, f_.line, depth, "if (!(", ")) {");
                    em.ifStmt(f_, depth + 1, false);
                    em.line(depth, "}");
                } else em.ifStmt(f_, depth, false);
            },
            .@"while" => |w| {
                const text = em.condText(w.cond);
                const scope_mark = em.cx.z.scope.items.len;
                defer em.cx.z.scope.shrinkRetainingCapacity(scope_mark);
                if (w.bind) |name| {
                    // `while name := maybe {`: asked again on every turn
                    const ty = em.cx.typeOf(w.cond.expr);
                    const some = em.cx.temp(text.?, ty);
                    em.line(depth, "for (;;) {");
                    em.flush(depth + 1);
                    em.line(depth + 1, u.fmt("if (!{s}.has) break;", .{some}));
                    em.line(depth + 1, u.fmt("{s} = {s}.value; (void){s};", .{ decl(em.cx.ct(payloadOf(ty)), ident(name)), some, ident(name) }));
                    u.append(emit.Var, &em.cx.z.scope, .{ .name = name, .ty = payloadOf(ty), .mutable = false });
                    em.blockIn(w.body, depth + 1, true);
                    em.line(depth, "}");
                    return;
                }
                if (em.cx.pre.items.len > 0) {
                    // the condition calls something that can fail: it runs again on every turn
                    em.line(depth, "for (;;) {");
                    em.flush(depth + 1);
                    em.line(depth + 1, u.fmt("if (!({s})) break;", .{text.?}));
                } else em.condLines(w.cond, text, w.line, depth, "while (", ") {");
                em.blockIn(w.body, depth + 1, true);
                em.line(depth, "}");
            },
            .@"for" => |fo| em.forStmt(fo, depth),
            .@"break" => {
                em.runDefers(em.loopFrame(), depth);
                em.line(depth, "break;");
            },
            .@"continue" => {
                em.runDefers(em.loopFrame(), depth);
                em.line(depth, "continue;");
            },
            .@"defer" => |d| {
                // compiled once here, written where the block is left
                const saved = em.out;
                em.out = .empty;
                em.block(d.body, 0);
                const body = em.out.items;
                em.out = saved;
                em.line(depth, u.fmt("// defer (line {d}): runs where this block is left", .{d.line}));
                u.append([]const u8, &em.frames.items[em.frames.items.len - 1].defers, body);
                em.cx.exit_defers = em.defersFrom(0);
            },
            .match => |m| em.matchStmt(m, depth),
        }
    }

    /// `match`: an if-chain over one evaluation of the value (a C `switch`
    /// would capture `break`, which in Yum leaves the loop around it).
    fn matchStmt(em: *Emitter, m: ast.Match, depth: usize) void {
        const vt = baseType(em.cx.typeOf(m.value));
        const td = ast.findType(em.cx.z.file, vt);
        const is_union = if (td) |t| t.kind == .@"union" else false;
        const tmp = u.fmt("yum_m{d}", .{m.line});
        const value = em.cx.expr(m.value);
        em.line(depth, "{");
        em.flush(depth + 1);
        em.line(depth + 1, u.fmt("{s} = {s};", .{ decl(em.cx.ct(vt), tmp), value }));
        var first = true;
        for (m.cases) |cs| {
            const mark = em.cx.z.scope.items.len;
            if (u.eql(cs.name, "else")) {
                em.line(depth + 1, if (first) "{" else "} else {");
            } else {
                const test_ = if (is_union) u.fmt("{s}.tag == {s}_{s}", .{ tmp, vt, cs.name }) else u.fmt("{s} == {s}_{s}", .{ tmp, vt, cs.name });
                em.line(depth + 1, u.fmt("{s}if ({s}) {{", .{ if (first) "" else "} else ", test_ }));
                if (cs.bind) |b| {
                    const payload = if (td) |t| (if (t.field(cs.name)) |v| v.ty else null) else null;
                    u.append(emit.Var, &em.cx.z.scope, .{ .name = b, .ty = payload, .mutable = false });
                    if (payload) |pt| {
                        em.line(depth + 2, u.fmt("{s} = {s}.as.{s};", .{ decl(em.cx.ct(pt), ident(b)), tmp, ident(cs.name) }));
                        em.line(depth + 2, u.fmt("(void){s};", .{ident(b)}));
                    }
                }
            }
            first = false;
            em.block(cs.body, depth + 2);
            em.cx.z.scope.shrinkRetainingCapacity(mark);
        }
        if (!first) em.line(depth + 1, "}");
        em.line(depth, "}");
    }

    fn bind(em: *Emitter, b: ast.Bind, depth: usize) void {
        if (b.isDiscard()) {
            em.cx.statement = b.value.kind == .call;
            const text = em.cx.expr(b.value);
            em.cx.statement = false;
            em.flush(depth);
            em.line(depth, u.fmt("(void)({s});", .{text}));
            em.check(depth);
            return;
        }
        const ty = baseType(b.ty orelse em.cx.typeOf(b.value));
        const v = if (b.zero) zeroExpr(em.cx.z.file, ty, 0) else em.cx.stored(b.value, ty);
        em.flush(depth);
        u.append(emit.Var, &em.cx.z.scope, .{ .name = b.name, .ty = ty, .mutable = !b.is_const });
        em.line(depth, u.fmt("{s} = {s};", .{ decl(em.cx.ct(ty), ident(b.name)), v }));
    }

    fn forStmt(em: *Emitter, fo: ast.For, depth: usize) void {
        const mark = em.cx.z.scope.items.len;
        defer em.cx.z.scope.shrinkRetainingCapacity(mark);
        const iter_type = baseType(em.cx.typeOf(fo.iter));
        em.line(depth, "{");
        if (fo.range_end != null or ast.isInt(iter_type)) {
            const zero: ast.Expr = .{ .kind = .int, .text = "0" };
            const lo = if (fo.range_end != null) fo.iter else zero;
            const hi = fo.range_end orelse fo.iter;
            const t = ast.unify(baseType(em.cx.typeOf(lo)), baseType(em.cx.typeOf(hi))) orelse "int";
            const v = if (u.eql(fo.name, "_")) u.fmt("yum_i{d}", .{fo.line}) else ident(fo.name);
            const ctype = em.cx.ct(t);
            const lo_text = em.cx.exprAs(lo, t);
            const hi_text = em.cx.exprAs(hi, t);
            em.flush(depth + 1);
            em.line(depth + 1, u.fmt("{s} yum_lo{d} = {s};", .{ ctype, fo.line, lo_text }));
            em.line(depth + 1, u.fmt("{s} yum_end{d} = {s};", .{ ctype, fo.line, hi_text }));
            em.line(depth + 1, u.fmt("for ({s} {s} = yum_lo{d}; {s} < yum_end{d}; {s} += 1) {{", .{ ctype, v, fo.line, v, fo.line, v }));
            if (!u.eql(fo.name, "_")) u.append(emit.Var, &em.cx.z.scope, .{ .name = fo.name, .ty = t, .mutable = false });
        } else {
            const elem = elemOf(iter_type) orelse "int";
            const iter = em.cx.expr(fo.iter);
            em.flush(depth + 1);
            em.line(depth + 1, u.fmt("{s} yum_it{d} = {s};", .{ em.cx.ct(iter_type), fo.line, iter }));
            em.line(depth + 1, u.fmt("for (int64_t yum_k{d} = 0; yum_k{d} < yum_it{d}.len; yum_k{d} += 1) {{", .{ fo.line, fo.line, fo.line, fo.line }));
            if (!u.eql(fo.name, "_")) {
                u.append(emit.Var, &em.cx.z.scope, .{ .name = fo.name, .ty = elem, .mutable = false });
                em.line(depth + 2, u.fmt("{s} = yum_it{d}.items[yum_k{d}];", .{ decl(em.cx.ct(elem), ident(fo.name)), fo.line, fo.line }));
                em.line(depth + 2, u.fmt("(void){s};", .{ident(fo.name)}));
            }
            if (fo.index) |ix| {
                u.append(emit.Var, &em.cx.z.scope, .{ .name = ix, .ty = "int", .mutable = false });
                em.line(depth + 2, u.fmt("int64_t {s} = yum_k{d};", .{ ident(ix), fo.line }));
                em.line(depth + 2, u.fmt("(void){s};", .{ident(ix)}));
            }
        }
        em.blockIn(fo.body, depth + 2, true);
        em.line(depth + 1, "}");
        em.line(depth, "}");
    }

    fn ifStmt(em: *Emitter, f_: ast.If, depth: usize, chained: bool) void {
        var text = em.condText(f_.cond);
        // `if name := maybe {`: the optional is kept in a temporary, the test is its `has`
        var some: []const u8 = "";
        if (f_.bind != null) {
            some = em.cx.temp(text.?, em.cx.typeOf(f_.cond.expr));
            text = u.fmt("{s}.has", .{some});
        }
        if (chained and em.cx.pre.items.len > 0) {
            // an `else if` whose condition calls something that can fail: the
            // call may only run when the conditions before it were false
            em.line(depth, "} else {");
            em.flush(depth + 1);
            em.ifWith(f_, text, some, depth + 1, false);
            em.line(depth, "}");
            return;
        }
        em.flush(depth);
        em.ifWith(f_, text, some, depth, chained);
    }

    fn ifWith(em: *Emitter, f_: ast.If, text: ?[]const u8, some: []const u8, depth: usize, chained: bool) void {
        em.condLines(f_.cond, text, f_.line, depth, if (chained) "} else if (" else "if (", ") {");
        const scope_mark = em.cx.z.scope.items.len;
        if (f_.bind) |name| {
            const ty = payloadOf(em.cx.typeOf(f_.cond.expr));
            em.line(depth + 1, u.fmt("{s} = {s}.value; (void){s};", .{ decl(em.cx.ct(ty), ident(name)), some, ident(name) }));
            u.append(emit.Var, &em.cx.z.scope, .{ .name = name, .ty = ty, .mutable = false });
        }
        em.block(f_.then, depth + 1);
        em.cx.z.scope.shrinkRetainingCapacity(scope_mark);
        if (f_.else_body) |eb| {
            if (eb.len == 1 and eb[0] == .@"if" and eb[0].@"if".chained) {
                em.ifStmt(eb[0].@"if", depth, true);
                return;
            }
            em.line(depth, "} else {");
            em.block(eb, depth + 1);
        }
        em.line(depth, "}");
    }
};

pub fn takesArgs(f: ast.Fn) bool {
    return u.eql(f.name, "main") and f.params.len == 1;
}

pub fn signature(file: ast.File, f: ast.Fn) []const u8 {
    if (u.eql(f.name, "main")) return if (takesArgs(f)) "int main(int argc, char **argv)" else "int main(void)";
    var s: u.Str = .empty;
    const rt = f.ret_type orelse "void";
    use(rt);
    if (static_fns) u.put(&s, "static ");
    if (u.eql(rt, "never")) u.put(&s, "_Noreturn ");
    u.putf(&s, "{s}(", .{decl(cType(file, rt), fnName(f.name))});
    for (f.params, 0..) |p, i| {
        use(p.ty);
        u.putf(&s, "{s}{s}", .{ if (i > 0) ", " else "", decl(cType(file, p.ty), ident(p.name)) });
    }
    u.put(&s, if (f.params.len == 0) "void)" else ")");
    return s.items;
}

/// Compile one function to C. Its holes are numbered `NAME.1`, `NAME.2`, ...
pub fn compileFn(file: ast.File, f: ast.Fn, filler: []const []const u8) Compiled {
    var em: Emitter = .{ .cx = .{ .z = .{ .file = file, .f = f } }, .filler = filler };
    if (u.eql(f.name, "main")) {
        em.bare = "return 0;";
        em.cx.on_fail = "return yum_exit(\"\");";
        em.cx.in_main = true;
    } else {
        const z = zeroExpr(file, f.ret_type orelse "void", 0);
        if (z.len > 0) em.bare = u.fmt("return {s};", .{z});
        em.cx.on_fail = em.bare;
    }
    em.line(0, u.fmt("// yum:L{d}", .{f.line}));
    if (f.is_extern) {
        em.line(0, u.fmt("// extern {s}: a C function, declared by the headers in .yumconfig", .{f.name}));
        return .{ .skeleton = em.out.items, .holes = &.{} };
    }
    for (f.params) |p| u.append(emit.Var, &em.cx.z.scope, .{ .name = p.name, .ty = p.ty, .mutable = !p.is_const });
    em.line(0, u.fmt("{s} {{", .{signature(file, f)}));
    // a list is a value: a function that changes a list parameter changes its own copy
    if (!takesArgs(f)) for (f.params) |p| {
        if (p.is_const or !isList(p.ty) or ast.mutabilityOf(file, f.body, p.name, p.ty) == .never) continue;
        em.line(1, u.fmt("{s} = YUM_CLONE({s});", .{ ident(p.name), ident(p.name) }));
    };
    if (takesArgs(f)) {
        use("[str]");
        const name = ident(f.params[0].name);
        em.line(1, u.fmt("yum_list_str {s} = {{0}}; for (int yum_a = 1; yum_a < argc; yum_a++) YUM_PUSH({s}, argv[yum_a]);", .{ name, name }));
        em.line(1, u.fmt("(void){s};", .{name}));
    }
    em.block(f.body, 1);
    // a C `main` gives the system a number
    if (u.eql(f.name, "main")) {
        em.line(1, "return 0;");
    } else if (em.bare.len > "return;".len and !endsInReturn(f.body)) {
        // every path returned (a `match` over all cases, say), but C can't see that
        em.line(1, u.fmt("yum_panic(\"fn {s} ended without a value\");", .{f.name}));
    }
    em.line(0, "}");
    u.put(&em.out, em.laws_out.items);
    return .{ .skeleton = em.out.items, .holes = em.holes.items, .lowered = em.lowered };
}

// ---- the compiler-owned sections ---------------------------------------------------

fn constantInit(e: ast.Expr) bool {
    return switch (e.kind) {
        .int, .float, .string, .boolean => true,
        .unary => constantInit(e.lhs.?.*),
        else => false,
    };
}

const TypeOut = struct {
    file: ast.File,
    s: u.Str = .empty,
    done: std.ArrayList([]const u8) = .empty,
    /// For a prompt: only the typedefs, no guards or helpers.
    bare: bool = false,

    fn seen(o: *TypeOut, name: []const u8) bool {
        for (o.done.items) |d| if (u.eql(d, name)) return true;
        u.append([]const u8, &o.done, name);
        return false;
    }

    /// Everything `t` needs, then `t` itself. `whole`: the type is used by
    /// value, so a struct must be complete (a list only points at its items).
    fn need(o: *TypeOut, t: []const u8, whole: bool) void {
        const b = baseType(t);
        if (elemOf(b)) |e| {
            o.need(e, false);
            if (!o.seen(b)) u.put(&o.s, typedefOf(o.file, b, o.bare));
            return;
        }
        if (isOpt(b)) {
            o.need(b[1..], !ast.isClass(b[1..]));
            if (!o.seen(b)) u.put(&o.s, typedefOf(o.file, b, o.bare));
            return;
        }
        const td = ast.findType(o.file, b) orelse return;
        if (!whole or (td.kind != .@"struct" and td.kind != .@"union" and td.kind != .class)) return;
        if (o.seen(td.name)) return;
        for (td.fields) |fd| if (fd.ty) |ft| o.need(ft, !ast.isClass(ft)); // an object is a pointer
        if (td.kind == .@"struct" or td.kind == .class) {
            u.putf(&o.s, "\nstruct {s} {{\n", .{td.name});
            for (td.fields) |fd| {
                if (fd.desc) |d| u.putf(&o.s, "    /* {s} */\n", .{d});
                u.putf(&o.s, "    {s};\n", .{decl(cType(o.file, fd.ty.?), ident(fd.name))});
            }
            u.put(&o.s, "};\n");
        } else {
            u.putf(&o.s, "\nenum {{", .{});
            for (td.fields, 0..) |fd, i| u.putf(&o.s, "{s} {s}_{s}", .{ if (i > 0) "," else "", td.name, fd.name });
            u.putf(&o.s, " }};\nstruct {s} {{\n    int tag;\n    union {{\n", .{td.name});
            var any = false;
            for (td.fields) |fd| if (fd.ty) |ft| {
                if (fd.desc) |d| u.putf(&o.s, "        /* {s} */\n", .{d});
                u.putf(&o.s, "        {s};\n", .{decl(cType(o.file, ft), ident(fd.name))});
                any = true;
            };
            if (!any) u.put(&o.s, "        char yum_none;\n");
            u.put(&o.s, "    } as;\n};\n");
        }
    }
};

/// Constants, types, globals and prototypes as C. With `keep`, only the types
/// it marks (for the AI prompt), and no prototypes.
pub fn typesBody(file: ast.File, keep: ?[]const bool) []const u8 {
    var cx: Cx = .{ .z = .{ .file = file } };
    var o: TypeOut = .{ .file = file, .bare = keep != null };
    for (file.consts) |k| u.putf(&o.s, "#define {s} {s}\n", .{ ident(k.name), if (u.eql(k.ty, "str") or u.eql(k.ty, "bool")) cx.expr(k.value) else u.fmt("(({s})({s}))", .{ cType(file, k.ty), cx.exprAs(k.value, k.ty) }) });
    // your C headers may have a type of the same name (an enum mirrored in Yum, say):
    // the Yum one gets its own name in the C that follows
    if (guard_names and keep == null) for (file.types) |td| {
        if (td.kind != .@"opaque") u.putf(&o.s, "#define {s} yum_t_{s}\n", .{ td.name, td.name });
    };
    // names first: a struct may hold a list of itself
    for (file.types, 0..) |td, ti| {
        if (keep) |k| if (!k[ti]) continue;
        switch (td.kind) {
            .@"enum" => {
                u.putf(&o.s, "\ntypedef enum {{", .{});
                for (td.fields, 0..) |fd, i| u.putf(&o.s, "{s} {s}_{s}", .{ if (i > 0) "," else "", td.name, fd.name });
                u.putf(&o.s, " }} {s};\n", .{td.name});
                if (keep == null) {
                    u.putf(&o.s, "static const char *const {s}_names[] = {{", .{td.name});
                    for (td.fields, 0..) |fd, i| u.putf(&o.s, "{s} \"{s}\"", .{ if (i > 0) "," else "", fd.name });
                    u.put(&o.s, " };\n");
                }
            },
            .@"struct", .@"union", .class => u.putf(&o.s, "typedef struct {s} {s};\n", .{ td.name, td.name }),
            .@"opaque" => {},
        }
    }
    for (file.types, 0..) |td, ti| {
        if (keep) |k| if (!k[ti]) continue;
        o.need(td.name, true);
    }
    for (file.lets) |l| o.need(l.ty, true);
    if (keep == null) {
        for (file.fns) |f| {
            if (f.is_extern) continue;
            if (f.ret_type) |rt| o.need(rt, true);
            for (f.params) |p| o.need(p.ty, true);
        }
        // what the function bodies use besides
        for (used_types.items) |t| o.need(t, true);
    }

    if (file.lets.len > 0) u.put(&o.s, "\n");
    var late: u.Str = .empty;
    for (file.lets) |l| {
        if (l.desc) |d| u.putf(&o.s, "/* {s} */\n", .{d});
        const zero = zeroExpr(file, l.ty, 0);
        const plain = u.eql(zero, "0") or u.eql(zero, "false") or u.eql(zero, "\"\"") or u.endsWith(zero, "{0}") or u.eql(zero, "NULL");
        if (l.value) |v| {
            if (constantInit(v)) {
                u.putf(&o.s, "{s} = {s};\n", .{ decl(cType(file, l.ty), ident(l.name)), cx.exprAs(v, l.ty) });
                continue;
            }
            u.putf(&late, "    {s} = {s};\n", .{ ident(l.name), cx.exprAs(v, l.ty) });
        } else if (!plain) {
            u.putf(&late, "    {s} = {s};\n", .{ ident(l.name), zero });
        }
        const init: []const u8 = if (u.eql(zero, "\"\"")) " = \"\"" else "";
        u.putf(&o.s, "{s}{s};\n", .{ decl(cType(file, l.ty), ident(l.name)), init });
    }
    if (keep != null) return o.s.items;
    if (late.items.len > 0) {
        // values C can't write as a constant are set before main runs
        u.putf(&o.s, "\n__attribute__((constructor)) static void yum_init_globals(void) {{\n{s}}}\n", .{late.items});
    }
    if (used_text) {
        o.need("[str]", true);
        o.need("?int", true);
        o.need("?float", true);
        u.put(&o.s, text_runtime);
    }
    var protos: u.Str = .empty;
    for (file.fns) |f| if (!f.is_extern and !u.eql(f.name, "main")) u.putf(&protos, "{s};\n", .{signature(file, f)});
    if (protos.items.len > 0) u.putf(&o.s, "\n{s}", .{protos.items});
    if (used_mem) {
        var m: MemOut = .{ .file = file };
        u.put(&o.s, m.all());
    }
    return o.s.items;
}

/// The C behind `free` and `destroy`. Per class: `yum_release_C` frees one
/// object and the lists it holds (lists are values; other objects are not
/// part of it), `yum_visit_C` finds the objects it points to, and
/// `yum_destroy_C` frees everything reachable from one object, each once.
/// Per type that holds a list or an object: `yum_drop_T` / `yum_reach_T`.
const MemOut = struct {
    file: ast.File,
    protos: u.Str = .empty,
    bodies: u.Str = .empty,
    /// `drop T` / `reach T`: generated or queued.
    done: std.ArrayList([]const u8) = .empty,
    todo: std.ArrayList([]const u8) = .empty,
    /// The types being looked into (a struct may hold a list of itself).
    stack: std.ArrayList([]const u8) = .empty,

    /// Does a `t` hold a list (`reach`: an object) by value, anywhere inside?
    fn holds(o: *MemOut, t: []const u8, comptime reach: bool) bool {
        const b = baseType(t);
        if (ast.isClass(b)) return reach;
        if (elemOf(b)) |e| return if (reach) o.holds(e, reach) else true;
        if (isOpt(b)) return o.holds(b[1..], reach);
        const td = ast.findType(o.file, b) orelse return false;
        if (td.kind != .@"struct" and td.kind != .@"union") return false;
        for (o.stack.items) |s| if (u.eql(s, b)) return false;
        u.append([]const u8, &o.stack, b);
        defer _ = o.stack.pop();
        for (td.fields) |f| if (f.ty) |ft| if (o.holds(ft, reach)) return true;
        return false;
    }

    /// The call that drops (frees the lists in) or reaches (finds the objects
    /// in) the value at `place`, of type `t`; "" when there is nothing to do.
    fn on(o: *MemOut, t: []const u8, place: []const u8, comptime reach: bool) []const u8 {
        const b = baseType(t);
        if (!o.holds(b, reach)) return "";
        const key = u.fmt("{s} {s}", .{ if (reach) "reach" else "drop", b });
        var known = false;
        for (o.done.items) |d| if (u.eql(d, key)) {
            known = true;
        };
        if (!known) {
            u.append([]const u8, &o.done, key);
            u.append([]const u8, &o.todo, key);
        }
        return if (reach) u.fmt("yum_reach_{s}(&{s}, yum_w);", .{ mangle(b), place }) else u.fmt("yum_drop_{s}(&{s});", .{ mangle(b), place });
    }

    fn line(s: *u.Str, text: []const u8) void {
        if (text.len > 0) u.putf(s, "    {s}\n", .{text});
    }

    /// The fields of a struct or class at `yum_x->`.
    fn fields(o: *MemOut, s: *u.Str, td: ast.TypeDecl, comptime reach: bool) void {
        for (td.fields) |f| if (f.ty) |ft| line(s, o.on(ft, u.fmt("yum_x->{s}", .{ident(f.name)}), reach));
    }

    /// The function behind one `drop T` / `reach T`.
    fn gen(o: *MemOut, key: []const u8) void {
        const reach = u.startsWith(key, "reach ");
        const b = key[std.mem.indexOfScalar(u8, key, ' ').? + 1 ..];
        const sig = if (reach)
            u.fmt("static inline void yum_reach_{s}({s}, yum_walk *yum_w)", .{ mangle(b), decl(cType(o.file, b), "*yum_x") })
        else
            u.fmt("static inline void yum_drop_{s}({s})", .{ mangle(b), decl(cType(o.file, b), "*yum_x") });
        u.putf(&o.protos, "{s};\n", .{sig});
        var s: u.Str = .empty;
        if (ast.isClass(b)) {
            u.putf(&s, "    yum_walk_add(yum_w, *yum_x, yum_visit_{s}, yum_release_{s});\n", .{ b, b });
        } else if (elemOf(b)) |e| {
            const each = if (reach) o.on(e, "yum_x->items[yum_i]", true) else o.on(e, "yum_x->items[yum_i]", false);
            if (each.len > 0) u.putf(&s, "    for (int64_t yum_i = 0; yum_i < yum_x->len; yum_i++) {s}\n", .{each});
            if (!reach) u.put(&s, "    free(yum_x->items);\n");
        } else if (isOpt(b)) {
            u.putf(&s, "    if (yum_x->has) {s}\n", .{if (reach) o.on(b[1..], "yum_x->value", true) else o.on(b[1..], "yum_x->value", false)});
        } else if (ast.findType(o.file, b)) |td| {
            if (td.kind == .@"union") {
                for (td.fields) |f| if (f.ty) |ft| {
                    const one = if (reach) o.on(ft, u.fmt("yum_x->as.{s}", .{ident(f.name)}), true) else o.on(ft, u.fmt("yum_x->as.{s}", .{ident(f.name)}), false);
                    if (one.len > 0) u.putf(&s, "    if (yum_x->tag == {s}_{s}) {s}\n", .{ td.name, f.name, one });
                };
            } else if (reach) o.fields(&s, td.*, true) else o.fields(&s, td.*, false);
        }
        u.putf(&o.bodies, "{s} {{\n{s}}}\n", .{ sig, s.items });
    }

    fn all(o: *MemOut) []const u8 {
        var classes: u.Str = .empty;
        for (o.file.types) |td| if (td.kind == .class) {
            const n = td.name;
            u.putf(&o.protos, "static inline void yum_release_{s}(void *yum_p);\nstatic inline void yum_visit_{s}(void *yum_p, yum_walk *yum_w);\n", .{ n, n });
            u.putf(&classes, "static inline void yum_release_{s}(void *yum_p) {{\n    {s} *yum_x = yum_p;\n", .{ n, n });
            o.fields(&classes, td, false);
            u.put(&classes, "    free(yum_x);\n}\n");
            u.putf(&classes, "static inline void yum_visit_{s}(void *yum_p, yum_walk *yum_w) {{\n    {s} *yum_x = yum_p;\n", .{ n, n });
            o.fields(&classes, td, true);
            u.put(&classes, "    (void)yum_x; (void)yum_w;\n}\n");
            u.putf(&classes, "static inline void yum_destroy_{s}({s} *yum_p) {{\n    yum_walk yum_w = {{0}};\n    yum_walk_add(&yum_w, yum_p, yum_visit_{s}, yum_release_{s});\n    yum_walk_run(&yum_w);\n}}\n", .{ n, n, n, n });
        };
        while (o.todo.items.len > 0) o.gen(o.todo.orderedRemove(0));
        return u.fmt("{s}{s}{s}{s}", .{ mem_runtime, o.protos.items, o.bodies.items, classes.items });
    }
};

/// Finding every object reachable from one (`destroy`): a worklist, and a
/// set of the objects found so that each is freed once, cycles and all.
const mem_runtime =
    \\
    \\/* free and destroy: compiled by yumc, not by the AI */
    \\typedef struct yum_walk yum_walk;
    \\typedef struct { void *p; void (*visit)(void *, yum_walk *); void (*release)(void *); } yum_job;
    \\struct yum_walk { yum_job *jobs; int64_t len, cap; void **set; uint64_t set_cap; };
    \\static inline uint64_t yum_walk_hash(void *yum_p) { uint64_t yum_h = (uint64_t)(uintptr_t)yum_p * 0x9E3779B97F4A7C15ull; return yum_h ^ (yum_h >> 29); }
    \\static inline void yum_walk_add(yum_walk *yum_w, void *yum_p, void (*yum_visit)(void *, yum_walk *), void (*yum_release)(void *)) {
    \\    if (!yum_p) return;
    \\    if (2 * (uint64_t)(yum_w->len + 1) > yum_w->set_cap) {
    \\        uint64_t yum_cap = yum_w->set_cap ? yum_w->set_cap * 2 : 64;
    \\        void **yum_set = calloc(yum_cap, sizeof *yum_set);
    \\        if (!yum_set) yum_panic("out of memory");
    \\        for (int64_t yum_i = 0; yum_i < yum_w->len; yum_i++) {
    \\            uint64_t yum_h = yum_walk_hash(yum_w->jobs[yum_i].p) & (yum_cap - 1);
    \\            while (yum_set[yum_h]) yum_h = (yum_h + 1) & (yum_cap - 1);
    \\            yum_set[yum_h] = yum_w->jobs[yum_i].p;
    \\        }
    \\        free(yum_w->set);
    \\        yum_w->set = yum_set;
    \\        yum_w->set_cap = yum_cap;
    \\    }
    \\    uint64_t yum_h = yum_walk_hash(yum_p) & (yum_w->set_cap - 1);
    \\    while (yum_w->set[yum_h]) {
    \\        if (yum_w->set[yum_h] == yum_p) return;
    \\        yum_h = (yum_h + 1) & (yum_w->set_cap - 1);
    \\    }
    \\    yum_w->set[yum_h] = yum_p;
    \\    if (yum_w->len == yum_w->cap) {
    \\        yum_w->cap = yum_w->cap ? yum_w->cap * 2 : 16;
    \\        yum_w->jobs = yum_grow(yum_w->jobs, (size_t)yum_w->cap * sizeof *yum_w->jobs);
    \\    }
    \\    yum_w->jobs[yum_w->len++] = (yum_job){ yum_p, yum_visit, yum_release };
    \\}
    \\static inline void yum_walk_run(yum_walk *yum_w) {
    \\    for (int64_t yum_i = 0; yum_i < yum_w->len; yum_i++) yum_w->jobs[yum_i].visit(yum_w->jobs[yum_i].p, yum_w);
    \\    for (int64_t yum_i = 0; yum_i < yum_w->len; yum_i++) yum_w->jobs[yum_i].release(yum_w->jobs[yum_i].p);
    \\    free(yum_w->jobs);
    \\    free(yum_w->set);
    \\}
    \\
;

/// The runtime every C program gets. Small, and `static inline`, so what a
/// program doesn't use costs nothing.
const runtime =
    \\#include <ctype.h>
    \\#include <limits.h>
    \\#include <math.h>
    \\#include <stdbool.h>
    \\#include <stdint.h>
    \\#include <stdio.h>
    \\#include <stdlib.h>
    \\#include <string.h>
    \\#include <time.h>
    \\#ifdef _WIN32
    \\#include <direct.h>
    \\#define yum_mkdir(yum_p) _mkdir(yum_p)
    \\#else
    \\#include <sys/stat.h>
    \\#define yum_mkdir(yum_p) mkdir(yum_p, 0777)
    \\#endif
    \\
    \\static int yum_err;
    \\static const char *yum_err_msg = "";
    \\/* a crash is kept in .yumc-errors/ for `yumc fix` (not when the laws run) */
    \\static inline void yum_report(const char *yum_a, const char *yum_b) {
    \\#ifndef YUM_TEST
    \\    yum_mkdir(".yumc-errors");
    \\    char yum_path[80];
    \\    snprintf(yum_path, sizeof yum_path, ".yumc-errors/crash-%lld-%ld.txt", (long long)time(NULL), (long)clock());
    \\    FILE *yum_f = fopen(yum_path, "a");
    \\    if (!yum_f) return;
    \\    fprintf(yum_f, "yumc crash report\ntime: %lld\ntarget: c\nmessage: %s%s\nend\n", (long long)time(NULL), yum_a, yum_b);
    \\    fclose(yum_f);
    \\#endif
    \\}
    \\static inline _Noreturn void yum_panic(const char *yum_msg) { fflush(stdout); fprintf(stderr, "%s\n", yum_msg); yum_report(yum_msg, ""); abort(); }
    \\static inline int yum_exit(const char *yum_where) { fflush(stdout); fprintf(stderr, "%serror: %s\n", yum_where, yum_err_msg); yum_report(yum_where, yum_err_msg); return 1; }
    \\static inline void *yum_grow(void *yum_p, size_t yum_bytes) { void *yum_q = realloc(yum_p, yum_bytes ? yum_bytes : 1); if (!yum_q) yum_panic("out of memory"); return yum_q; }
    \\static inline void *yum_copy(const void *yum_src, size_t yum_bytes) { void *yum_q = yum_grow(NULL, yum_bytes); memcpy(yum_q, yum_src, yum_bytes); return yum_q; }
    \\static inline const char *yum_text(const char *yum_p) { return yum_p ? yum_p : ""; }
    \\/* append(list, value): the list grows by doubling and is never freed */
    \\#define YUM_PUSH(yum_list, ...) do { __typeof__(*(yum_list).items) yum_pv = (__VA_ARGS__); if ((yum_list).len == (yum_list).cap) { (yum_list).cap = (yum_list).cap ? (yum_list).cap * 2 : 8; (yum_list).items = yum_grow((yum_list).items, (size_t)(yum_list).cap * sizeof *(yum_list).items); } (yum_list).items[(yum_list).len++] = yum_pv; } while (0)
    \\static inline void yum_math_fail(const char *yum_where, const char *yum_msg) { fflush(stdout); fprintf(stderr, "%s%s\n", yum_where, yum_msg); yum_report(yum_where, yum_msg); abort(); }
    \\static uint64_t yum_rng_s = 0;
    \\static inline uint64_t yum_rng_next(void) { if (yum_rng_s == 0) { struct timespec yum_ts; timespec_get(&yum_ts, TIME_UTC); yum_rng_s = ((uint64_t)yum_ts.tv_sec * 1000000007ULL) ^ (uint64_t)yum_ts.tv_nsec ^ ((uint64_t)(uintptr_t)&yum_ts << 16) ^ (uint64_t)clock(); } uint64_t yum_z = (yum_rng_s += 0x9E3779B97F4A7C15ULL); yum_z = (yum_z ^ (yum_z >> 30)) * 0xBF58476D1CE4E5B9ULL; yum_z = (yum_z ^ (yum_z >> 27)) * 0x94D049BB133111EBULL; return yum_z ^ (yum_z >> 31); }
    \\static inline double yum_rand_unit(void) { return (double)(yum_rng_next() >> 11) * (1.0 / 9007199254740992.0); }
    \\static inline uint64_t yum_rand_u(uint64_t yum_n) { uint64_t yum_lim = UINT64_MAX - UINT64_MAX % yum_n; uint64_t yum_r; do yum_r = yum_rng_next(); while (yum_r >= yum_lim); return yum_r % yum_n; }
    \\static inline int64_t yum_rand_below(int64_t yum_n, const char *yum_where) { if (yum_n <= 0) yum_math_fail(yum_where, "rand(n) needs n > 0"); return (int64_t)yum_rand_u((uint64_t)yum_n); }
    \\static inline int64_t yum_rand_between(int64_t yum_a, int64_t yum_b, const char *yum_where) { if (yum_b < yum_a) yum_math_fail(yum_where, "rand(a, b) needs a <= b"); uint64_t yum_span = (uint64_t)yum_b - (uint64_t)yum_a; return (int64_t)((uint64_t)yum_a + (yum_span == UINT64_MAX ? yum_rng_next() : yum_rand_u(yum_span + 1))); }
    \\static inline double yum_rand_between_f(double yum_a, double yum_b) { return yum_a + (yum_b - yum_a) * yum_rand_unit(); }
    \\static inline int64_t yum_factorial(int64_t yum_n, const char *yum_where) { if (yum_n < 0) yum_math_fail(yum_where, "n! needs n >= 0"); int64_t yum_r = 1; for (int64_t yum_i = 2; yum_i <= yum_n; yum_i++) if (__builtin_mul_overflow(yum_r, yum_i, &yum_r)) yum_math_fail(yum_where, "n! is too large for an integer"); return yum_r; }
    \\static inline int64_t yum_powi(int64_t yum_b, int64_t yum_e, const char *yum_where) { if (yum_e < 0 && yum_b != 1 && yum_b != -1) { fflush(stdout); fprintf(stderr, "%s%s\n", yum_where, "an integer to a negative power is a fraction (use a float)"); yum_report(yum_where, "an integer to a negative power is a fraction"); abort(); } if (yum_b == 1) return 1; if (yum_b == -1) return (yum_e & 1) ? -1 : 1; int64_t yum_r = 1; while (yum_e > 0) { if ((yum_e & 1) && __builtin_mul_overflow(yum_r, yum_b, &yum_r)) { fflush(stdout); fprintf(stderr, "%s%s\n", yum_where, "a power is too large for an integer"); yum_report(yum_where, "a power is too large for an integer"); abort(); } yum_e >>= 1; if (yum_e > 0 && __builtin_mul_overflow(yum_b, yum_b, &yum_b)) { fflush(stdout); fprintf(stderr, "%s%s\n", yum_where, "a power is too large for an integer"); yum_report(yum_where, "a power is too large for an integer"); abort(); } } return yum_r; }
    \\static inline int64_t yum_at(int64_t yum_i, int64_t yum_len, const char *yum_where) { if (yum_i < 0 || yum_i >= yum_len) { char yum_m[96]; snprintf(yum_m, sizeof yum_m, "index %lld is outside a list of %lld", (long long)yum_i, (long long)yum_len); fflush(stdout); fprintf(stderr, "%s%s\n", yum_where, yum_m); yum_report(yum_where, yum_m); abort(); } return yum_i; }
    \\/* the list builtins: remove, insert, pop, reverse, sort, contains, find */
    \\#define YUM_REMOVE(yum_list, yum_where, yum_index) do { int64_t yum_ri = yum_at((yum_index), (yum_list).len, yum_where); memmove(&(yum_list).items[yum_ri], &(yum_list).items[yum_ri + 1], (size_t)((yum_list).len - yum_ri - 1) * sizeof *(yum_list).items); (yum_list).len--; } while (0)
    \\#define YUM_INSERT(yum_list, yum_where, yum_index, ...) do { __typeof__(*(yum_list).items) yum_iv = (__VA_ARGS__); int64_t yum_ii = (yum_index); if (yum_ii != (yum_list).len) yum_at(yum_ii, (yum_list).len, yum_where); if ((yum_list).len == (yum_list).cap) { (yum_list).cap = (yum_list).cap ? (yum_list).cap * 2 : 8; (yum_list).items = yum_grow((yum_list).items, (size_t)(yum_list).cap * sizeof *(yum_list).items); } memmove(&(yum_list).items[yum_ii + 1], &(yum_list).items[yum_ii], (size_t)((yum_list).len - yum_ii) * sizeof *(yum_list).items); (yum_list).items[yum_ii] = yum_iv; (yum_list).len++; } while (0)
    \\#define YUM_CLONE(yum_list) ({ __typeof__(yum_list) yum_cl = (yum_list); if (yum_cl.len > 0) yum_cl.items = yum_copy(yum_cl.items, (size_t)yum_cl.len * sizeof *yum_cl.items); else yum_cl.items = NULL; yum_cl.cap = yum_cl.len; yum_cl; })
    \\#define YUM_POP(yum_list, yum_where) (*((yum_list).len > 0 ? &(yum_list).items[--(yum_list).len] : (yum_panic(yum_where "pop from an empty list"), (yum_list).items)))
    \\#define YUM_REVERSE(yum_list) do { for (int64_t yum_ra = 0, yum_rb = (yum_list).len - 1; yum_ra < yum_rb; yum_ra++, yum_rb--) { __typeof__(*(yum_list).items) yum_rt = (yum_list).items[yum_ra]; (yum_list).items[yum_ra] = (yum_list).items[yum_rb]; (yum_list).items[yum_rb] = yum_rt; } } while (0)
    \\#define YUM_SORT(yum_list, yum_cmp) do { if ((yum_list).len > 1) qsort((yum_list).items, (size_t)(yum_list).len, sizeof *(yum_list).items, yum_cmp); } while (0)
    \\#define YUM_CMP(yum_name, yum_T) static inline int yum_name(const void *yum_a, const void *yum_b) { yum_T yum_x = *(const yum_T *)yum_a, yum_y = *(const yum_T *)yum_b; return (yum_x > yum_y) - (yum_x < yum_y); }
    \\YUM_CMP(yum_cmp_int, int64_t) YUM_CMP(yum_cmp_float, double)
    \\YUM_CMP(yum_cmp_i8, int8_t) YUM_CMP(yum_cmp_i16, int16_t) YUM_CMP(yum_cmp_i32, int32_t) YUM_CMP(yum_cmp_i64, int64_t)
    \\YUM_CMP(yum_cmp_u8, uint8_t) YUM_CMP(yum_cmp_u16, uint16_t) YUM_CMP(yum_cmp_u32, uint32_t) YUM_CMP(yum_cmp_u64, uint64_t)
    \\static inline int yum_cmp_str(const void *yum_a, const void *yum_b) { return strcmp(*(const char *const *)yum_a, *(const char *const *)yum_b); }
    \\#define YUM_INDEX(yum_list, ...) ({ __typeof__(yum_list) yum_fl = (yum_list); __typeof__(*yum_fl.items) yum_fv = (__VA_ARGS__); int64_t yum_fi = -1; for (int64_t yum_fk = 0; yum_fk < yum_fl.len; yum_fk++) if (yum_fl.items[yum_fk] == yum_fv) { yum_fi = yum_fk; break; } yum_fi; })
    \\#define YUM_INDEX_STR(yum_list, yum_value) ({ __typeof__(yum_list) yum_fl = (yum_list); const char *yum_fv = (yum_value); int64_t yum_fi = -1; for (int64_t yum_fk = 0; yum_fk < yum_fl.len; yum_fk++) if (strcmp(yum_fl.items[yum_fk], yum_fv) == 0) { yum_fi = yum_fk; break; } yum_fi; })
    \\/* a float as print shows it: the shortest text that reads back as the same number */
    \\static inline const char *yum_float(double yum_x) { char *yum_b = yum_grow(NULL, 48); double yum_m = fabs(yum_x); int yum_fixed = yum_m == 0 || (yum_m >= 1e-5 && yum_m < 1e15); for (int yum_p = yum_fixed ? 0 : 1; yum_p <= 17; yum_p++) { snprintf(yum_b, 48, yum_fixed ? "%.*f" : "%.*g", yum_p, yum_x); if (strtod(yum_b, NULL) == yum_x) break; } return yum_b; }
    \\static inline const char *yum_int_text(int64_t yum_x) { char *yum_b = yum_grow(NULL, 24); snprintf(yum_b, 24, "%lld", (long long)yum_x); return yum_b; }
    \\static inline const char *yum_uint_text(uint64_t yum_x) { char *yum_b = yum_grow(NULL, 24); snprintf(yum_b, 24, "%llu", (unsigned long long)yum_x); return yum_b; }
    \\static inline int64_t yum_div(int64_t yum_a, int64_t yum_b, const char *yum_where) { if (yum_b == 0) { fflush(stdout); fprintf(stderr, "%sdivision by zero\n", yum_where); yum_report(yum_where, "division by zero"); abort(); } return yum_b == -1 ? (int64_t)(0 - (uint64_t)yum_a) : yum_a / yum_b; }
    \\static inline int64_t yum_rem(int64_t yum_a, int64_t yum_b, const char *yum_where) { if (yum_b == 0) { fflush(stdout); fprintf(stderr, "%sdivision by zero\n", yum_where); yum_report(yum_where, "division by zero"); abort(); } return yum_b == -1 ? 0 : yum_a % yum_b; }
    \\static inline int64_t yum_min_i(int64_t yum_a, int64_t yum_b) { return yum_a < yum_b ? yum_a : yum_b; }
    \\static inline int64_t yum_max_i(int64_t yum_a, int64_t yum_b) { return yum_a > yum_b ? yum_a : yum_b; }
    \\static inline int64_t yum_abs_i(int64_t yum_a) { return yum_a < 0 ? -yum_a : yum_a; }
    \\static inline double yum_min_f(double yum_a, double yum_b) { return yum_a < yum_b ? yum_a : yum_b; }
    \\static inline double yum_max_f(double yum_a, double yum_b) { return yum_a > yum_b ? yum_a : yum_b; }
    \\#ifdef YUM_TEST
    \\#define main yum_program_main
    \\#endif
    \\
;

/// The text builtins (SPEC.md 5.4f) in C. They come after the typedefs of
/// `[str]`, `?int` and `?float`, which they use.
const text_runtime =
    \\
    \\#include <errno.h>
    \\static inline const char *yum_s_concat(const char *yum_a, const char *yum_b) { size_t yum_n = strlen(yum_a), yum_m = strlen(yum_b); char *yum_o = yum_grow(NULL, yum_n + yum_m + 1); memcpy(yum_o, yum_a, yum_n); memcpy(yum_o + yum_n, yum_b, yum_m + 1); return yum_o; }
    \\static inline const char *yum_s_cut(const char *yum_s, size_t yum_n) { char *yum_o = yum_grow(NULL, yum_n + 1); memcpy(yum_o, yum_s, yum_n); yum_o[yum_n] = 0; return yum_o; }
    \\static inline bool yum_s_contains(const char *yum_s, const char *yum_part) { return strstr(yum_s, yum_part) != NULL; }
    \\static inline bool yum_s_starts_with(const char *yum_s, const char *yum_part) { return strncmp(yum_s, yum_part, strlen(yum_part)) == 0; }
    \\static inline bool yum_s_ends_with(const char *yum_s, const char *yum_part) { size_t yum_n = strlen(yum_s), yum_m = strlen(yum_part); return yum_n >= yum_m && memcmp(yum_s + yum_n - yum_m, yum_part, yum_m) == 0; }
    \\static inline yum_opt_int yum_s_find(const char *yum_s, const char *yum_part) { const char *yum_p = strstr(yum_s, yum_part); return yum_p ? (yum_opt_int){ true, (int64_t)(yum_p - yum_s) } : (yum_opt_int){0}; }
    \\static inline const char *yum_s_slice(const char *yum_s, int64_t yum_from, int64_t yum_to) { int64_t yum_n = (int64_t)strlen(yum_s); int64_t yum_lo = yum_from < 0 ? 0 : yum_from > yum_n ? yum_n : yum_from; int64_t yum_hi = yum_to > yum_n ? yum_n : yum_to; if (yum_hi < yum_lo) yum_hi = yum_lo; return yum_s_cut(yum_s + yum_lo, (size_t)(yum_hi - yum_lo)); }
    \\static inline yum_list_str yum_s_split(const char *yum_s, const char *yum_sep) {
    \\    yum_list_str yum_out = {0};
    \\    size_t yum_m = strlen(yum_sep);
    \\    if (yum_m == 0) { YUM_PUSH(yum_out, yum_s); return yum_out; }
    \\    for (;;) {
    \\        const char *yum_p = strstr(yum_s, yum_sep);
    \\        if (!yum_p) { YUM_PUSH(yum_out, yum_s_cut(yum_s, strlen(yum_s))); return yum_out; }
    \\        YUM_PUSH(yum_out, yum_s_cut(yum_s, (size_t)(yum_p - yum_s)));
    \\        yum_s = yum_p + yum_m;
    \\    }
    \\}
    \\static inline const char *yum_s_join(yum_list_str yum_parts, const char *yum_sep) {
    \\    size_t yum_m = strlen(yum_sep), yum_n = 1;
    \\    for (int64_t yum_i = 0; yum_i < yum_parts.len; yum_i++) yum_n += strlen(yum_parts.items[yum_i]) + yum_m;
    \\    char *yum_o = yum_grow(NULL, yum_n), *yum_w = yum_o;
    \\    for (int64_t yum_i = 0; yum_i < yum_parts.len; yum_i++) {
    \\        if (yum_i > 0) { memcpy(yum_w, yum_sep, yum_m); yum_w += yum_m; }
    \\        size_t yum_k = strlen(yum_parts.items[yum_i]);
    \\        memcpy(yum_w, yum_parts.items[yum_i], yum_k);
    \\        yum_w += yum_k;
    \\    }
    \\    *yum_w = 0;
    \\    return yum_o;
    \\}
    \\static inline bool yum_s_space(char yum_c) { return yum_c == ' ' || yum_c == '\t' || yum_c == '\r' || yum_c == '\n'; }
    \\static inline const char *yum_s_trim(const char *yum_s) { while (yum_s_space(*yum_s)) yum_s++; size_t yum_n = strlen(yum_s); while (yum_n > 0 && yum_s_space(yum_s[yum_n - 1])) yum_n--; return yum_s_cut(yum_s, yum_n); }
    \\static inline const char *yum_s_upper(const char *yum_s) { char *yum_o = (char *)yum_s_cut(yum_s, strlen(yum_s)); for (char *yum_p = yum_o; *yum_p; yum_p++) if (*yum_p >= 'a' && *yum_p <= 'z') *yum_p -= 32; return yum_o; }
    \\static inline const char *yum_s_lower(const char *yum_s) { char *yum_o = (char *)yum_s_cut(yum_s, strlen(yum_s)); for (char *yum_p = yum_o; *yum_p; yum_p++) if (*yum_p >= 'A' && *yum_p <= 'Z') *yum_p += 32; return yum_o; }
    \\static inline const char *yum_s_replace(const char *yum_s, const char *yum_old, const char *yum_new) {
    \\    size_t yum_m = strlen(yum_old), yum_k = strlen(yum_new), yum_count = 0;
    \\    if (yum_m == 0) return yum_s;
    \\    for (const char *yum_p = strstr(yum_s, yum_old); yum_p; yum_p = strstr(yum_p + yum_m, yum_old)) yum_count++;
    \\    char *yum_o = yum_grow(NULL, strlen(yum_s) + yum_count * yum_k + 1), *yum_w = yum_o;
    \\    for (;;) {
    \\        const char *yum_p = strstr(yum_s, yum_old);
    \\        if (!yum_p) { strcpy(yum_w, yum_s); return yum_o; }
    \\        memcpy(yum_w, yum_s, (size_t)(yum_p - yum_s));
    \\        yum_w += yum_p - yum_s;
    \\        memcpy(yum_w, yum_new, yum_k);
    \\        yum_w += yum_k;
    \\        yum_s = yum_p + yum_m;
    \\    }
    \\}
    \\static inline const char *yum_s_repeat(const char *yum_s, int64_t yum_n) {
    \\    size_t yum_m = strlen(yum_s);
    \\    if (yum_n <= 0 || yum_m == 0) return "";
    \\    char *yum_o = yum_grow(NULL, yum_m * (size_t)yum_n + 1);
    \\    for (int64_t yum_i = 0; yum_i < yum_n; yum_i++) memcpy(yum_o + (size_t)yum_i * yum_m, yum_s, yum_m);
    \\    yum_o[yum_m * (size_t)yum_n] = 0;
    \\    return yum_o;
    \\}
    \\static inline yum_opt_int yum_s_to_int(const char *yum_s) {
    \\    char *yum_end;
    \\    if (!*yum_s || yum_s_space(*yum_s) || strchr(yum_s, '_')) return (yum_opt_int){0};
    \\    errno = 0;
    \\    long long yum_v = strtoll(yum_s, &yum_end, 10);
    \\    if (*yum_end || errno || yum_end == yum_s) return (yum_opt_int){0};
    \\    return (yum_opt_int){ true, (int64_t)yum_v };
    \\}
    \\static inline yum_opt_float yum_s_to_float(const char *yum_s) {
    \\    char *yum_end;
    \\    if (!*yum_s || yum_s_space(*yum_s) || strchr(yum_s, '_')) return (yum_opt_float){0};
    \\    double yum_v = strtod(yum_s, &yum_end);
    \\    if (*yum_end || yum_end == yum_s) return (yum_opt_float){0};
    \\    return (yum_opt_float){ true, yum_v };
    \\}
    \\
;

/// The file builtins (SPEC.md 5.4c) in C. Folders use POSIX calls.
const fs_runtime =
    \\#include <dirent.h>
    \\#include <sys/stat.h>
    \\#ifdef _WIN32
    \\#include <direct.h>
    \\#define yum_mkdir(yum_p) _mkdir(yum_p)
    \\#define yum_rmdir(yum_p) _rmdir(yum_p)
    \\#else
    \\#include <unistd.h>
    \\#define yum_mkdir(yum_p) mkdir(yum_p, 0777)
    \\#define yum_rmdir(yum_p) rmdir(yum_p)
    \\#endif
    \\#ifndef YUM_T_list_str
    \\#define YUM_T_list_str
    \\typedef struct { const char **items; int64_t len, cap; } yum_list_str;
    \\#endif
    \\static inline void yum_fs_fail(const char *yum_what, const char *yum_path) {
    \\    char *yum_m = yum_grow(NULL, strlen(yum_what) + strlen(yum_path) + 3);
    \\    sprintf(yum_m, "%s: %s", yum_what, yum_path);
    \\    yum_err = 1;
    \\    yum_err_msg = yum_m;
    \\}
    \\static inline const char *yum_fs_input(const char *yum_prompt) {
    \\    fputs(yum_prompt, stdout);
    \\    fflush(stdout);
    \\    size_t yum_len = 0, yum_cap = 128;
    \\    char *yum_buf = yum_grow(NULL, yum_cap);
    \\    int yum_ch;
    \\    while ((yum_ch = getchar()) != EOF && yum_ch != '\n') {
    \\        if (yum_len + 1 >= yum_cap) { yum_cap *= 2; yum_buf = yum_grow(yum_buf, yum_cap); }
    \\        yum_buf[yum_len++] = (char)yum_ch;
    \\    }
    \\    if (yum_len > 0 && yum_buf[yum_len - 1] == '\r') yum_len--;
    \\    yum_buf[yum_len] = 0;
    \\    return yum_buf;
    \\}
    \\static inline const char *yum_fs_read_file(const char *yum_path) {
    \\    FILE *yum_f = fopen(yum_path, "rb");
    \\    if (!yum_f) { yum_fs_fail("can't read", yum_path); return ""; }
    \\    size_t yum_len = 0, yum_cap = 4096;
    \\    char *yum_buf = yum_grow(NULL, yum_cap + 1);
    \\    for (;;) {
    \\        yum_len += fread(yum_buf + yum_len, 1, yum_cap - yum_len, yum_f);
    \\        if (yum_len < yum_cap) break;
    \\        yum_cap *= 2;
    \\        yum_buf = yum_grow(yum_buf, yum_cap + 1);
    \\    }
    \\    fclose(yum_f);
    \\    yum_buf[yum_len] = 0;
    \\    return yum_buf;
    \\}
    \\static inline void yum_fs_put(const char *yum_path, const char *yum_text_, const char *yum_mode) {
    \\    FILE *yum_f = fopen(yum_path, yum_mode);
    \\    if (!yum_f) { yum_fs_fail("can't write", yum_path); return; }
    \\    size_t yum_n = strlen(yum_text_);
    \\    if (fwrite(yum_text_, 1, yum_n, yum_f) != yum_n) yum_fs_fail("can't write", yum_path);
    \\    fclose(yum_f);
    \\}
    \\static inline void yum_fs_write_file(const char *yum_path, const char *yum_text_) { yum_fs_put(yum_path, yum_text_, "wb"); }
    \\static inline void yum_fs_append_file(const char *yum_path, const char *yum_text_) { yum_fs_put(yum_path, yum_text_, "ab"); }
    \\static inline void yum_fs_delete_file(const char *yum_path) { if (remove(yum_path) != 0) yum_fs_fail("can't delete", yum_path); }
    \\static inline bool yum_fs_file_exists(const char *yum_path) { struct stat yum_st; return stat(yum_path, &yum_st) == 0; }
    \\static inline int yum_fs_cmp(const void *yum_a, const void *yum_b) { return strcmp(*(const char *const *)yum_a, *(const char *const *)yum_b); }
    \\static inline yum_list_str yum_fs_list_folder(const char *yum_path) {
    \\    yum_list_str yum_names = {0};
    \\    DIR *yum_d = opendir(yum_path);
    \\    if (!yum_d) { yum_fs_fail("can't open the folder", yum_path); return yum_names; }
    \\    for (struct dirent *yum_e; (yum_e = readdir(yum_d)) != NULL;) {
    \\        if (strcmp(yum_e->d_name, ".") == 0 || strcmp(yum_e->d_name, "..") == 0) continue;
    \\        YUM_PUSH(yum_names, yum_copy(yum_e->d_name, strlen(yum_e->d_name) + 1));
    \\    }
    \\    closedir(yum_d);
    \\    if (yum_names.len > 0) qsort(yum_names.items, (size_t)yum_names.len, sizeof *yum_names.items, yum_fs_cmp);
    \\    return yum_names;
    \\}
    \\static inline void yum_fs_make_folder(const char *yum_path) {
    \\    char *yum_p = yum_copy(yum_path, strlen(yum_path) + 1);
    \\    for (char *yum_c = yum_p + 1; ; yum_c++) {
    \\        if (*yum_c == '/' || *yum_c == 0) {
    \\            char yum_keep = *yum_c;
    \\            *yum_c = 0;
    \\            yum_mkdir(yum_p);
    \\            *yum_c = yum_keep;
    \\            if (yum_keep == 0) break;
    \\        }
    \\    }
    \\    struct stat yum_st;
    \\    if (stat(yum_path, &yum_st) != 0) yum_fs_fail("can't make the folder", yum_path);
    \\}
    \\static inline void yum_fs_delete_tree(const char *yum_path) {
    \\    DIR *yum_d = opendir(yum_path);
    \\    if (!yum_d) { remove(yum_path); return; }
    \\    for (struct dirent *yum_e; (yum_e = readdir(yum_d)) != NULL;) {
    \\        if (strcmp(yum_e->d_name, ".") == 0 || strcmp(yum_e->d_name, "..") == 0) continue;
    \\        char *yum_child = yum_grow(NULL, strlen(yum_path) + strlen(yum_e->d_name) + 2);
    \\        sprintf(yum_child, "%s/%s", yum_path, yum_e->d_name);
    \\        yum_fs_delete_tree(yum_child);
    \\    }
    \\    closedir(yum_d);
    \\    yum_rmdir(yum_path);
    \\}
    \\static inline void yum_fs_delete_folder(const char *yum_path) {
    \\    struct stat yum_st;
    \\    if (stat(yum_path, &yum_st) != 0) return;
    \\    yum_fs_delete_tree(yum_path);
    \\    if (stat(yum_path, &yum_st) == 0) yum_fs_fail("can't delete the folder", yum_path);
    \\}
    \\/* open_file / open_folder: show it in the system's default app */
    \\static inline void yum_fs_open(const char *yum_path) {
    \\#if defined(_WIN32)
    \\    const char *yum_tool = "explorer.exe";
    \\#elif defined(__APPLE__)
    \\    const char *yum_tool = "open";
    \\#else
    \\    const char *yum_tool = "xdg-open";
    \\#endif
    \\    char *yum_cmd = yum_grow(NULL, strlen(yum_tool) + strlen(yum_path) * 2 + 32);
    \\    char *yum_w = yum_cmd + sprintf(yum_cmd, "%s \"", yum_tool);
    \\    for (const char *yum_c = yum_path; *yum_c; yum_c++) { if (*yum_c == '"' || *yum_c == '\\' || *yum_c == '$' || *yum_c == '`') *yum_w++ = '\\'; *yum_w++ = *yum_c; }
    \\    strcpy(yum_w, "\"");
    \\    if (system(yum_cmd) != 0) yum_fs_fail("can't open", yum_path);
    \\}
    \\
;

/// The compiler-owned `builtins` section: the runtime, and the file builtins
/// when `code` uses them.
pub fn builtinsSection(cfg: Config, code: []const u8) []const u8 {
    const cp = cfg.comment();
    return u.fmt("{s} yum:begin builtins\n{s} The Yum runtime for C, written by yumc, not by the AI.\n{s}{s}{s} yum:end builtins", .{ cp, cp, runtime, if (std.mem.indexOf(u8, code, "yum_fs_") != null) fs_runtime else "", cp });
}

/// What the default prelude holds: your C headers.
pub fn preludeBody(headers: []const []const u8) []const u8 {
    var s: u.Str = .empty;
    for (headers) |h| u.putf(&s, "#include {s}\n", .{h});
    return u.trimRight(s.items);
}

/// The `exports` section of a library: with a `prefix`, or for a function
/// that can fail, a wrapper under the exported name.
pub fn exportsSection(cfg: Config, file: ast.File) []const u8 {
    if (cfg.kind != .lib) return "";
    var s: u.Str = .empty;
    for (file.fns) |f| {
        if (emit.notExported(file, f) != null) continue;
        const rt = f.ret_type orelse "void";
        const fails = u.eql(rt, "!void");
        if (cfg.prefix.len == 0 and !fails) continue; // the function itself is the export
        const name = u.fmt("{s}{s}{s}", .{ cfg.prefix, f.name, if (cfg.prefix.len == 0) "_ok" else "" });
        var params: u.Str = .empty;
        var args: u.Str = .empty;
        for (f.params, 0..) |p, i| {
            u.putf(&params, "{s}{s}", .{ if (i > 0) ", " else "", decl(cType(file, p.ty), ident(p.name)) });
            u.putf(&args, "{s}{s}", .{ if (i > 0) ", " else "", ident(p.name) });
        }
        if (f.params.len == 0) u.put(&params, "void");
        if (fails) {
            u.putf(&s, "bool {s}({s}) {{ yum_err = 0; {s}({s}); bool yum_ok = !yum_err; yum_err = 0; return yum_ok; }}\n", .{ name, params.items, fnName(f.name), args.items });
        } else if (u.eql(rt, "void") or u.eql(rt, "never")) {
            u.putf(&s, "void {s}({s}) {{ {s}({s}); }}\n", .{ name, params.items, fnName(f.name), args.items });
        } else {
            u.putf(&s, "{s}({s}) {{ return {s}({s}); }}\n", .{ decl(cType(file, rt), name), params.items, fnName(f.name), args.items });
        }
    }
    if (s.items.len == 0) return "";
    const cp = cfg.comment();
    return u.fmt("{s} yum:begin exports\n{s} Compiled by yumc: what other C code calls (see the generated .h), not by the AI.\n{s}{s} yum:end exports", .{ cp, cp, s.items, cp });
}

// ---- laws -------------------------------------------------------------------------

const exhaustive_limit = 200_000;
const random_samples = 2_000;

fn collectLaws(stmts: []const ast.Stmt, out: *std.ArrayList(ast.Law), prose: *std.ArrayList(ast.Law)) void {
    for (stmts) |s| switch (s) {
        .law => |l| if (l.expr != null) u.append(ast.Law, out, l) else u.append(ast.Law, prose, l),
        .intent => |it| collectLaws(it.children, out, prose),
        .@"if" => |f| {
            collectLaws(f.then, out, prose);
            if (f.else_body) |eb| collectLaws(eb, out, prose);
        },
        else => {},
    };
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

fn cString(s: []const u8) []const u8 {
    var out: u.Str = .empty;
    for (s) |ch| switch (ch) {
        '"' => u.put(&out, "\\\""),
        '\\' => u.put(&out, "\\\\"),
        '\n' => u.put(&out, "\\n"),
        '%' => u.put(&out, "%%"),
        else => out.append(u.gpa, ch) catch u.oom(),
    };
    return out.items;
}

/// Smallest and largest value of an integer type, as C.
fn intRange(t: []const u8) struct { []const u8, []const u8 } {
    if (u.eql(t, "int") or u.eql(t, "i64")) return .{ "INT64_MIN", "INT64_MAX" };
    const bits = t[1..];
    if (t[0] == 'u') return .{ "0", u.fmt("UINT{s}_MAX", .{bits}) };
    return .{ u.fmt("INT{s}_MIN", .{bits}), u.fmt("INT{s}_MAX", .{bits}) };
}

/// The test program for the laws: `cc -DYUM_TEST` swaps it in for `main`.
pub fn lawsSection(cfg: Config, file: ast.File) []const u8 {
    var body: u.Str = .empty;
    var calls: u.Str = .empty;
    var n: usize = 0;
    for (file.fns) |f| {
        var ls: std.ArrayList(ast.Law) = .empty;
        var prose: std.ArrayList(ast.Law) = .empty;
        collectLaws(f.body, &ls, &prose);
        for (prose.items) |l| u.putf(&calls, "    if (!yum_prose_law_{s}_{d}()) {{ fprintf(stderr, \"\\nLAW FAILED  {s}:{d}  in fn {s}\\n    {s}\\n\"); yum_ok = 0; }}\n", .{ f.name, l.line, cString(file.path), l.line, f.name, cString(l.text) });
        for (ls.items) |l| {
            n += 1;
            var cx: Cx = .{ .z = .{ .file = file, .f = f, .param_prefix = "yum_" } };
            const claim = cx.expr(l.expr.?);
            const given = if (l.given) |g| cx.expr(g) else null;
            var params: std.ArrayList(ast.Param) = .empty;
            for (f.params) |p| {
                if (mentions(l.expr.?, p.name) or (l.given != null and mentions(l.given.?, p.name))) u.append(ast.Param, &params, p);
            }
            const label = cString(u.fmt("{s}:{d}", .{ file.path, l.line }));
            const text = cString(l.text);

            // the check: 1 = held, 0 = `given` ruled it out, -1 = failed
            u.putf(&body, "\n/* law {s} ({s}): {s} */\nstatic int yum_law_{d}_check(", .{ file.path, f.name, l.text, n });
            var args: u.Str = .empty;
            for (params.items, 0..) |p, i| {
                u.putf(&body, "{s}{s}", .{ if (i > 0) ", " else "", decl(cType(file, p.ty), u.fmt("yum_{s}", .{ident(p.name)})) });
                u.putf(&args, "{s}yum_{s}", .{ if (i > 0) ", " else "", ident(p.name) });
            }
            u.put(&body, if (params.items.len == 0) "void) {\n" else ") {\n");
            if (given) |g| u.putf(&body, "    if (!({s})) return 0;\n", .{g});
            u.putf(&body, "    if (!({s})) {{\n", .{claim});
            u.putf(&body, "        fprintf(stderr, \"\\nLAW FAILED  {s}  in fn {s}\\n    {s}\\n  is false for\\n\");\n", .{ label, f.name, text });
            for (params.items) |p| {
                const v = u.fmt("yum_{s}", .{ident(p.name)});
                if (u.eql(p.ty, "str")) {
                    u.putf(&body, "        fprintf(stderr, \"      {s} = \\\"%s\\\"\\n\", {s});\n", .{ p.name, v });
                } else if (u.eql(p.ty, "bool")) {
                    u.putf(&body, "        fprintf(stderr, \"      {s} = %s\\n\", {s} ? \"true\" : \"false\");\n", .{ p.name, v });
                } else if (u.eql(p.ty, "float")) {
                    u.putf(&body, "        fprintf(stderr, \"      {s} = %g\\n\", {s});\n", .{ p.name, v });
                } else if (ast.isInt(p.ty)) {
                    u.putf(&body, "        fprintf(stderr, \"      {s} = %lld\\n\", (long long){s});\n", .{ p.name, v });
                } else u.putf(&body, "        fprintf(stderr, \"      {s} = %s\\n\", {s}_names[{s}]);\n", .{ p.name, p.ty, v });
            }
            u.put(&body, "        return -1;\n    }\n    return 1;\n}\n");

            u.putf(&body, "static int yum_law_{d}(void) {{\n    long long yum_checked = 0;\n    int yum_res;\n", .{n});
            var product: usize = 1;
            for (params.items) |p| product *|= if (u.eql(p.ty, "bool")) 2 else if (ast.isInt(p.ty)) 19 else if (u.eql(p.ty, "float")) 11 else if (u.eql(p.ty, "str")) 10 else (if (ast.findType(file, p.ty)) |td| td.fields.len else 1);
            if (params.items.len == 0) {
                u.putf(&body, "    yum_res = yum_law_{d}_check();\n    if (yum_res < 0) return 0;\n    yum_checked += yum_res;\n", .{n});
            } else {
                if (product <= exhaustive_limit) {
                    u.put(&body, "    /* every combination of edge values */\n");
                    for (params.items, 0..) |p, i| {
                        const v = u.fmt("yum_{s}", .{ident(p.name)});
                        const ctype = cType(file, p.ty);
                        if (u.eql(p.ty, "bool")) {
                            u.putf(&body, "    for (int yum_e{d} = 0; yum_e{d} < 2; yum_e{d}++) {{ bool {s} = yum_e{d} != 0;\n", .{ i, i, i, v, i });
                        } else if (ast.isInt(p.ty)) {
                            const lo, const hi = intRange(p.ty);
                            const fits = if (u.eql(p.ty, "int") or u.eql(p.ty, "i64")) "" else if (p.ty[0] == 'u') u.fmt(" if (yum_law_ints[yum_e{d}] < 0 || (uint64_t)yum_law_ints[yum_e{d}] > {s}) continue;", .{ i, i, hi }) else u.fmt(" if (yum_law_ints[yum_e{d}] < {s} || yum_law_ints[yum_e{d}] > {s}) continue;", .{ i, lo, i, hi });
                            u.putf(&body, "    for (int yum_e{d} = 0; yum_e{d} < 19; yum_e{d}++) {{{s} {s} {s} = ({s})yum_law_ints[yum_e{d}];\n", .{ i, i, i, fits, ctype, v, ctype, i });
                        } else if (u.eql(p.ty, "float")) {
                            u.putf(&body, "    for (int yum_e{d} = 0; yum_e{d} < 11; yum_e{d}++) {{ double {s} = yum_law_floats[yum_e{d}];\n", .{ i, i, i, v, i });
                        } else if (u.eql(p.ty, "str")) {
                            u.putf(&body, "    for (int yum_e{d} = 0; yum_e{d} < 10; yum_e{d}++) {{ const char *{s} = yum_law_strs[yum_e{d}];\n", .{ i, i, i, v, i });
                        } else {
                            const count = if (ast.findType(file, p.ty)) |td| td.fields.len else 1;
                            u.putf(&body, "    for (int yum_e{d} = 0; yum_e{d} < {d}; yum_e{d}++) {{ {s} {s} = ({s})yum_e{d};\n", .{ i, i, count, i, ctype, v, ctype, i });
                        }
                    }
                    u.putf(&body, "        yum_res = yum_law_{d}_check({s});\n        if (yum_res < 0) return 0;\n        yum_checked += yum_res;\n    ", .{ n, args.items });
                    for (params.items) |_| u.put(&body, "}");
                    u.put(&body, "\n");
                }
                const samples: usize = if (product <= exhaustive_limit) random_samples else random_samples * 10;
                u.putf(&body, "    /* random samples (fixed seed, so failures are reproducible) */\n    yum_law_seed = 0x59554d;\n    for (int yum_s = 0; yum_s < {d}; yum_s++) {{\n", .{samples});
                for (params.items) |p| {
                    const v = u.fmt("yum_{s}", .{ident(p.name)});
                    const ctype = cType(file, p.ty);
                    if (u.eql(p.ty, "bool")) {
                        u.putf(&body, "        bool {s} = (yum_law_next() & 1) != 0;\n", .{v});
                    } else if (ast.isInt(p.ty)) {
                        const lo, const hi = intRange(p.ty);
                        const small = !u.eql(p.ty, "int") and !u.eql(p.ty, "i64") and !u.eql(p.ty, "u64") and !u.eql(p.ty, "i32") and !u.eql(p.ty, "u32");
                        u.putf(&body, "        {s} {s} = ({s})yum_law_int({s}, {s});\n", .{ ctype, v, ctype, if (p.ty[0] == 'u') "0" else if (small) lo else "-1000000", if (small) hi else "1000000" });
                    } else if (u.eql(p.ty, "float")) {
                        u.putf(&body, "        double {s} = ((double)(yum_law_next() >> 11) / 9007199254740992.0 - 0.5) * 2000000.0;\n", .{v});
                    } else if (u.eql(p.ty, "str")) {
                        u.putf(&body, "        const char *{s} = yum_law_strs[yum_law_next() % 10];\n", .{v});
                    } else {
                        const count = if (ast.findType(file, p.ty)) |td| td.fields.len else 1;
                        u.putf(&body, "        {s} {s} = ({s})(yum_law_next() % {d});\n", .{ ctype, v, ctype, count });
                    }
                }
                u.putf(&body, "        yum_res = yum_law_{d}_check({s});\n        if (yum_res < 0) return 0;\n        yum_checked += yum_res;\n    }}\n", .{ n, args.items });
            }
            u.putf(&body, "    if (yum_checked == 0) {{\n        fprintf(stderr, \"\\nLAW VACUOUS  {s}  in fn {s}\\n    {s}\\n  no input satisfied `given`, so nothing was checked\\n\");\n        return 0;\n    }}\n    return 1;\n}}\n", .{ label, f.name, text });
            u.putf(&calls, "    if (!yum_law_{d}()) yum_ok = 0;\n", .{n});
        }
    }
    if (calls.items.len == 0) return "";
    const cp = cfg.comment();
    return u.fmt(
        \\{s} yum:begin laws
        \\{s} Written by yumc from the `law` lines, not by the AI. Regenerated on every build.
        \\#ifdef YUM_TEST
        \\#undef main
        \\static const int64_t yum_law_ints[19] = {{ 0, 1, -1, 2, -2, 3, -3, 7, 10, -10, 100, -100, 255, 256, 1000, -1000, 65535, 1000000, -1000000 }};
        \\static const double yum_law_floats[11] = {{ 0, 1, -1, 0.5, -0.5, 3.14159, 100, -100, 1e6, -1e6, 1e-9 }};
        \\static const char *const yum_law_strs[10] = {{ "", "a", "A", "hello", "Hei verden", " leading", "trailing ", "\xc3\x86\xc3\x98\xc3\x85 \xc3\xa6\xc3\xb8\xc3\xa5", "line\nbreak", "a somewhat longer string with several words in it" }};
        \\static uint64_t yum_law_seed;
        \\static inline uint64_t yum_law_next(void) {{ yum_law_seed ^= yum_law_seed << 13; yum_law_seed ^= yum_law_seed >> 7; yum_law_seed ^= yum_law_seed << 17; return yum_law_seed; }}
        \\static inline int64_t yum_law_int(int64_t yum_lo, int64_t yum_hi) {{ return yum_lo + (int64_t)(yum_law_next() % (uint64_t)(yum_hi - yum_lo + 1)); }}
        \\{s}
        \\int main(void) {{
        \\    int yum_ok = 1;
        \\    (void)yum_law_ints; (void)yum_law_floats; (void)yum_law_strs; (void)yum_law_int;
        \\{s}    return yum_ok ? 0 : 1;
        \\}}
        \\#endif
        \\{s} yum:end laws
    , .{ cp, cp, body.items, calls.items, cp });
}

test "compile a function to C" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    used_types = .empty;
    const T = std.testing;
    const parser = @import("parser.zig");
    const src =
        \\struct Player {
        \\    str name
        \\    int hp = 100
        \\    [int] hits
        \\}
        \\!int risky(int n) {
        \\    <- n;
        \\}
        \\!Player hurt(Player p, u8 amount) {
        \\    q := p;
        \\    q.hp -= amount * 2;
        \\    | play a sound
        \\    if risky(q.hp) < 0 {
        \\        q.hp = 0;
        \\    }
        \\    append(q.hits, q.hp);
        \\    <- q;
        \\}
    ;
    var d: ast.Diags = .{};
    const file = parser.parse("t.yum", src, &d);
    try T.expectEqual(@as(usize, 0), d.list.items.len);
    const c = compileFn(file, file.fns[1], &.{});
    const has = struct {
        fn has(text: []const u8, part: []const u8) !void {
            if (std.mem.indexOf(u8, text, part) == null) {
                std.debug.print("missing `{s}` in:\n{s}\n", .{ part, text });
                return error.Missing;
            }
        }
    }.has;
    try T.expectEqual(@as(usize, 1), c.holes.len);
    try has(c.skeleton, "Player hurt(Player p, uint8_t amount) {");
    try has(c.skeleton, "Player q = p;");
    try has(c.skeleton, "// yum:fill hurt.1");
    // a call that can fail is checked before its value is used
    try has(c.skeleton, "int64_t yum_t0 = risky(q.hp);");
    try has(c.skeleton, "if (yum_err) return (Player){ .name = \"\", .hp = 100 };");
    try has(c.skeleton, "if (yum_t0 < 0) {");
    try has(c.skeleton, "YUM_PUSH(q.hits, q.hp);");
    try has(c.skeleton, "return q;");
    const types = typesBody(file, null);
    try has(types, "typedef struct { int64_t *items; int64_t len, cap; } yum_list_int;");
    try has(types, "struct Player {");
    try has(types, "Player hurt(Player p, uint8_t amount);");
    // the hole markers are the same as for Zig, so filling and reuse are shared
    c.holes[0].code = "puts(\"ouch\");";
    const filled = try emit.fill(c.skeleton, c.holes);
    try has(filled, "// yum:hole L12 play a sound");
    try T.expectEqual(@as(usize, 1), emit.extractHoles(filled).len);
}

/// True if the last statement of `body` leaves the function.
fn endsInReturn(body: []const ast.Stmt) bool {
    return body.len > 0 and body[body.len - 1] == .ret;
}

fn isLiteral(e: ast.Expr) bool {
    return switch (e.kind) {
        .int, .float, .string, .boolean, .null_lit => true,
        .unary => isLiteral(e.lhs.?.*),
        else => false,
    };
}

/// True if working out `e` may do something besides giving a value: it calls
/// one of your functions, changes a list or touches a file.
fn impure(file: ast.File, e: ast.Expr) bool {
    switch (e.kind) {
        .call => {
            const c = e.call.?.*;
            if (std.mem.indexOfScalar(u8, c.name, '.') == null) {
                if (file.findFn(c.name) != null or ast.isListMutator(c.name) or ast.findFileBuiltin(c.name) != null or u.eql(c.name, "print")) return true;
            }
            for (c.args) |a| if (impure(file, a)) return true;
            return false;
        },
        .unary, .field => return impure(file, e.lhs.?.*),
        .binary, .index => return impure(file, e.lhs.?.*) or impure(file, e.rhs.?.*),
        .struct_lit => {
            for (e.fields) |fi| if (impure(file, fi.value)) return true;
            return false;
        },
        .list => {
            for (e.items) |it| if (impure(file, it)) return true;
            return false;
        },
        else => return false,
    }
}
