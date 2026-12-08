//! Syntax tree for Yum source (SPEC.md section 3).
const std = @import("std");
const u = @import("util.zig");

pub const ExprKind = enum { string, int, float, boolean, ident, call, binary, unary, field, struct_lit, list, index };

/// `name: value` inside a struct literal.
pub const FieldInit = struct { name: []const u8, value: Expr };

pub const Expr = struct {
    kind: ExprKind,
    /// The expression's source text, used when printing canonical source.
    text: []const u8,
    call: ?*Call = null,
    /// Operator for `.binary` (`+`, `==`, `and`, ...) and `.unary` (`not`, `-`).
    op: []const u8 = "",
    /// Left operand of a binary, or the operand of a unary.
    /// `.field`: the base expression is `lhs`, the field name is `op`.
    /// `.struct_lit`: the type name is `op`.
    /// `.index`: `lhs[rhs]`.
    lhs: ?*Expr = null,
    rhs: ?*Expr = null,
    fields: []const FieldInit = &.{},
    /// Items of a `.list` literal.
    items: []const Expr = &.{},
};

pub const Call = struct {
    name: []const u8,
    args: []Expr,
    line: u32,
    col: u32,
};

pub const Intent = struct {
    text: []const u8,
    line: u32,
    col: u32,
    /// Statements nested in `| text { ... }`; empty for a plain line.
    children: []const Stmt,
    has_block: bool,
    /// Column where the text starts, for lines inside a `| { }` prose block (0 = col + 2).
    text_col: u32 = 0,
};

pub const Explicit = struct {
    lang: ?[]const u8,
    /// Everything between the braces, copied as-is.
    raw: []const u8,
    line: u32,
    col: u32,
};

pub const Ret = struct {
    value: ?Expr,
    line: u32,
    col: u32,
};

/// `import "path.yum"` or `import name` (meaning name.yum), relative to the file.
pub const Import = struct {
    path: []const u8,
    line: u32,
    col: u32,
};

pub const Attr = struct {
    key: []const u8,
    value: []const u8,
    line: u32,
    col: u32,
};

/// `name = expr`, `name: T = expr`, `var name[: T] = expr`, or `_ = expr` (discard).
pub const Bind = struct {
    /// "_" for a discard.
    name: []const u8,
    ty: ?[]const u8,
    value: Expr,
    line: u32,
    col: u32,
    /// `var`: a local that can be assigned again.
    mutable: bool = false,

    pub fn isDiscard(b: Bind) bool {
        return u.eql(b.name, "_");
    }
};

pub const Law = struct {
    text: []const u8,
    /// Parsed property, unless the law is written as `| prose`.
    expr: ?Expr,
    /// `given COND`: only inputs where COND holds are checked.
    given: ?Expr = null,
    line: u32,
    col: u32,
};

/// Condition of an `if`: a checked expression, or `| prose` for the AI to turn into one.
pub const Cond = union(enum) {
    expr: Expr,
    prose: []const u8,
};

/// `if cond { ... } else if cond { ... } else { ... }`. An `else if` is stored as an
/// `else` block holding one `If` with `chained = true`.
pub const If = struct {
    cond: Cond,
    then: []const Stmt,
    else_body: ?[]const Stmt,
    chained: bool = false,
    line: u32,
    col: u32,
};

/// `target = value` or `target += value` on a `var`, a `let` or a field of one.
pub const Assign = struct {
    target: Expr,
    /// "=", "+=", "-=", "*=", "/=" or "%=".
    op: []const u8,
    value: Expr,
    line: u32,
    col: u32,
};

/// One `case` of a `match`: `red {`, `circle(r) {` or `else {`.
pub const Case = struct {
    /// Variant name, or "else".
    name: []const u8,
    /// Name bound to a union payload.
    bind: ?[]const u8,
    body: []const Stmt,
    line: u32,
    col: u32,
};

/// `match value { case { } ... }` over an enum or union.
pub const Match = struct {
    value: Expr,
    cases: []const Case,
    line: u32,
    col: u32,
};

/// `while cond { ... }`; the condition is an expression or `| prose`.
pub const While = struct {
    cond: Cond,
    body: []const Stmt,
    line: u32,
    col: u32,
};

/// `for x in list { }` or `for i in lo..hi { }` (hi excluded).
pub const For = struct {
    /// Loop variable, or "_".
    name: []const u8,
    /// The list, or the range start.
    iter: Expr,
    /// Range end, for `lo..hi`.
    range_end: ?Expr = null,
    body: []const Stmt,
    line: u32,
    col: u32,
};

/// `break` or `continue`.
pub const Jump = struct { line: u32, col: u32 };

pub const Stmt = union(enum) {
    @"while": While,
    @"for": For,
    @"break": Jump,
    @"continue": Jump,
    intent: Intent,
    explicit: Explicit,
    ret: Ret,
    call: Call,
    attr: Attr,
    law: Law,
    bind: Bind,
    @"if": If,
    assign: Assign,
    match: Match,

    pub fn line(s: Stmt) u32 {
        return switch (s) {
            inline else => |v| v.line,
        };
    }
    pub fn col(s: Stmt) u32 {
        return switch (s) {
            inline else => |v| v.col,
        };
    }
};

pub const Param = struct {
    name: []const u8,
    ty: []const u8,
    line: u32,
    col: u32,
};

pub const Fn = struct {
    name: []const u8,
    params: []Param,
    /// Declared return type text, or null for none.
    ret_type: ?[]const u8,
    body: []Stmt,
    line: u32,
    col: u32,
    end_line: u32,

    pub fn returnsValue(f: Fn) bool {
        const t = f.ret_type orelse return false;
        const base = if (t.len > 0 and t[0] == '!') t[1..] else t;
        return !u.eql(base, "void") and !u.eql(base, "never");
    }
    pub fn isNever(f: Fn) bool {
        const t = f.ret_type orelse return false;
        return u.eql(t, "never");
    }
};

pub const Let = struct {
    name: []const u8,
    ty: []const u8,
    desc: ?[]const u8,
    /// Initial value; without one the variable starts at its type's zero value.
    value: ?Expr = null,
    line: u32,
    col: u32,
};

pub const TypeKind = enum { @"struct", @"enum", @"union", @"opaque" };

/// A struct field (`name: T = default | desc`), enum value (`name`) or union
/// variant (`name` or `name: T`).
pub const Field = struct {
    name: []const u8,
    ty: ?[]const u8 = null,
    default: ?Expr = null,
    desc: ?[]const u8 = null,
    line: u32,
    col: u32,
};

pub const TypeDecl = struct {
    kind: TypeKind,
    name: []const u8,
    fields: []const Field,
    /// For `type Name | description`: what the AI should define it as.
    desc: ?[]const u8 = null,
    line: u32,
    col: u32,

    pub fn field(t: TypeDecl, name: []const u8) ?Field {
        for (t.fields) |f| if (u.eql(f.name, name)) return f;
        return null;
    }
};

/// `const NAME: T = value` at the top level.
pub const Const = struct {
    name: []const u8,
    ty: []const u8,
    value: Expr,
    line: u32,
    col: u32,
};

pub const File = struct {
    path: []const u8,
    source: []const u8,
    lines: [][]const u8,
    fns: []Fn,
    lets: []Let,
    attrs: []Attr,
    types: []TypeDecl = &.{},
    consts: []Const = &.{},
    /// `import "file.yum"` lines (resolved by project.load).
    imports: []Import = &.{},

    pub fn findFn(file: File, name: []const u8) ?*const Fn {
        for (file.fns) |*f| if (u.eql(f.name, name)) return f;
        return null;
    }
    pub fn findLet(file: File, name: []const u8) ?*const Let {
        for (file.lets) |*l| if (u.eql(l.name, name)) return l;
        return null;
    }
};

// ---- diagnostics (SPEC.md section 6) ----------------------------------------

pub const Severity = enum { err, warn };

pub const Diag = struct {
    severity: Severity,
    code: []const u8,
    line: u32,
    col: u32,
    msg: []const u8,
};

pub const Diags = struct {
    list: std.ArrayList(Diag) = .empty,

    pub fn add(d: *Diags, severity: Severity, code: []const u8, line: u32, col: u32, msg: []const u8) void {
        u.append(Diag, &d.list, .{ .severity = severity, .code = code, .line = line, .col = col, .msg = msg });
    }
    pub fn err(d: *Diags, code: []const u8, line: u32, col: u32, msg: []const u8) void {
        d.add(.err, code, line, col, msg);
    }
    pub fn warn(d: *Diags, code: []const u8, line: u32, col: u32, msg: []const u8) void {
        d.add(.warn, code, line, col, msg);
    }
    pub fn errorCount(d: Diags) usize {
        var n: usize = 0;
        for (d.list.items) |x| {
            if (x.severity == .err) n += 1;
        }
        return n;
    }
    pub fn warningCount(d: Diags) usize {
        return d.list.items.len - d.errorCount();
    }

    /// Print as `file:line:col: error E001: message`, with the source line and a caret.
    pub fn report(d: *Diags, file_path: []const u8, lines: [][]const u8) void {
        // several files: the line number says which one (see `sources`)
        std.mem.sort(Diag, d.list.items, {}, struct {
            fn lt(_: void, a: Diag, b: Diag) bool {
                return if (a.line != b.line) a.line < b.line else a.col < b.col;
            }
        }.lt);
        for (d.list.items) |x| {
            const kind = if (x.severity == .err) u.red("error") else u.yellow("warning");
            const src_file = sourceOf(x.line);
            const shown_path = if (src_file) |s| s.path else file_path;
            const shown_line = if (src_file) |s| x.line - s.base else x.line;
            u.print("{s}:{d}:{d}: {s} {s}: {s}\n", .{ shown_path, shown_line, x.col, kind, x.code, x.msg });
            if (x.line >= 1 and x.line <= lines.len) {
                const src = lines[x.line - 1];
                u.print("    {s}\n", .{src});
                var caret: u.Str = .empty;
                var i: u32 = 1;
                while (i < x.col) : (i += 1) {
                    const ch: u8 = if (i - 1 < src.len and src[i - 1] == '\t') '\t' else ' ';
                    caret.append(u.gpa, ch) catch u.oom();
                }
                u.print("    {s}{s}\n", .{ caret.items, u.green("^") });
            }
        }
    }
};

pub fn findType(file: File, name: []const u8) ?*const TypeDecl {
    for (file.types) |*t| if (u.eql(t.name, name)) return t;
    return null;
}

pub fn findConst(file: File, name: []const u8) ?*const Const {
    for (file.consts) |*c| if (u.eql(c.name, name)) return c;
    return null;
}

// ---- several source files (SPEC.md section 4.5) -------------------------------

/// One source file of a project. Every file gets its own range of line
/// numbers, so a line number alone says which file it is in.
pub const Source = struct {
    path: []const u8,
    /// The number given to the file's first line, minus one.
    base: u32,
    /// How many lines the file has.
    count: u32,
};

/// The project's files, the main file first. Set by project.load.
pub var sources: []const Source = &.{};

pub fn sourceOf(line: u32) ?Source {
    for (sources) |s| if (line > s.base and line <= s.base + s.count) return s;
    return null;
}

/// A line number for a message: `line 12` in a one-file program, `util.yum:12` when there are several.
pub fn at(line: u32) []const u8 {
    const s = sourceOf(line) orelse return u.fmt("line {d}", .{line});
    if (sources.len <= 1) return u.fmt("line {d}", .{line});
    return u.fmt("{s}:{d}", .{ s.path, line - s.base });
}
