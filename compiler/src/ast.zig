//! Syntax tree for Yum source (SPEC.md section 3).
const std = @import("std");
const u = @import("util.zig");

pub const ExprKind = enum { string, int, float, boolean, null_lit, ident, call, binary, unary, field, struct_lit, list, index };

/// `name: value` inside a struct literal. A value given by position
/// (`Hello{ "hi" }`) has the name "" until the checker names it after the
/// field in that place.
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
    /// Written inside parentheses: `(a & b)`. Mixing some operators is only allowed then.
    grouped: bool = false,
};

pub const Call = struct {
    name: []const u8,
    args: []Expr,
    line: u32,
    col: u32,
    /// `a.b.name(args)`: the expression before the last `.name` (`a.b`). It is
    /// a union (`Loot.coins(3)`), an import name (`abc.triangle(5)`) or an
    /// object whose method is called (`hero.heal(5)`). The checker turns a
    /// method call into a call of the method's function, with the object as
    /// its first argument (`Hero_heal(hero, 5)`), and clears this.
    recv: ?*Expr = null,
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
    /// Written with `@` instead of `|`: the AI writes Yum code for it, which yumc
    /// then compiles like any other code (fill.zig). It is only still in the
    /// tree while no Yum code has been written for it.
    fill: bool = false,
    /// An `@` line written right above code ("make this playable"): that code,
    /// up to the next empty line or the end of the block, is in `children`,
    /// and what the AI writes takes its place too. The last line it takes;
    /// 0 when it takes none.
    this_end: u32 = 0,
};

/// `§ text`: a note to the AI at this spot (a "by the way"). Unlike a `|` line it
/// asks for no code of its own: it only gives context for the code around it.
pub const Hint = struct {
    text: []const u8,
    line: u32,
    col: u32,
    /// Column where the text starts.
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
    /// A value alone on a line, without `<-`: on the last line of a function
    /// it is what the function returns; anywhere else it does nothing (E012).
    implicit: bool = false,
};

/// `import abc abc.yum` or `import shapes lib/shapes.yum`: a name, then a path
/// (the rest of the line, relative to the file, no quotes). The other
/// file's declarations are used through the name: `abc.triangle(5)`.
/// `import abc.yum` has no name: the declarations are used as they are.
pub const Import = struct {
    /// The name the importing file uses for the other file ("" when silent).
    name: []const u8,
    silent: bool = false,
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

/// `name := expr`, `Type name = expr`, `name :: expr` (a constant), or `_ = expr` (discard).
pub const Bind = struct {
    /// "_" for a discard.
    name: []const u8,
    ty: ?[]const u8,
    value: Expr,
    line: u32,
    col: u32,
    /// Declared with `::`: can never be assigned.
    is_const: bool = false,
    /// `Type name;`: no value given, so it starts at the type's zero value
    /// (0, 0.0, false, "", `[]`, `null`, the first enum value, a struct of
    /// defaults and zero values). `value` is then only a placeholder.
    zero: bool = false,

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

/// `if cond { } else if cond { } else { }`, optionally `} unless cond`. An
/// `else if` is stored as an `else` block holding one `If` with `chained = true`.
pub const If = struct {
    cond: Cond,
    /// `if name := maybe {`: `cond` is a `?T` expression; the branch runs when it
    /// holds a value, with `name` as that value.
    bind: ?[]const u8 = null,
    then: []const Stmt,
    else_body: ?[]const Stmt,
    chained: bool = false,
    /// `unless cond` after the chain: when it holds, none of the branches run.
    unless: ?Cond = null,
    line: u32,
    col: u32,
};

/// `target = value` or `target += value` on a local, a global or a field of one.
pub const Assign = struct {
    target: Expr,
    /// "=", "+=", "-=", "*=", "/=" or "%=" (`x++` is `x += 1`).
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
    /// `while name := maybe {`: loops as long as the `?T` in `cond` has a value.
    bind: ?[]const u8 = null,
    body: []const Stmt,
    line: u32,
    col: u32,
};

/// `for x in list`, `for i in lo..hi` (hi excluded), `for i in n` (0..n) or
/// `for n` (repeat n times: the name is "_" and the range starts at 0).
pub const For = struct {
    /// Loop variable, or "_".
    name: []const u8,
    /// `for i, item in list`: the item's index (an `int`, from 0).
    index: ?[]const u8 = null,
    /// The list, the count, or the range start.
    iter: Expr,
    /// Range end, for `lo..hi`.
    range_end: ?Expr = null,
    body: []const Stmt,
    line: u32,
    col: u32,
};

/// `break` or `continue`.
pub const Jump = struct { line: u32, col: u32 };

/// `defer free node;` or `defer { ... }`: runs when the block it is in ends,
/// however it ends (its last line, `<-`, `X`, `U`, or an error passed on).
/// Several run last first.
pub const Defer = struct {
    body: []const Stmt,
    line: u32,
    col: u32,
    /// Added by yumc to free an object that never leaves its block
    /// (autofree.zig): not in the source, so not in its canonical text.
    auto: bool = false,
};

pub const Stmt = union(enum) {
    @"while": While,
    @"for": For,
    @"break": Jump,
    @"continue": Jump,
    intent: Intent,
    hint: Hint,
    explicit: Explicit,
    ret: Ret,
    call: Call,
    attr: Attr,
    law: Law,
    bind: Bind,
    @"if": If,
    assign: Assign,
    match: Match,
    @"defer": Defer,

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
    /// "?" for a parameter written without a type, until check.resolve fills it in.
    ty: []const u8,
    /// Written without a type: the type comes from the calls.
    inferred: bool = false,
    line: u32,
    col: u32,
    /// `int x::` or `int x :: 2`: the function can't change it. A parameter
    /// without `::` is the function's own copy, which it may change.
    is_const: bool = false,
    /// `int x := 2` or `int x :: 2`: the value when a call leaves it out.
    default: ?Expr = null,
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
    /// `extern T name(...)`: a C function from the headers in `.yumconfig`. No body.
    is_extern: bool = false,
    /// `priv`: only the file that declares it may use it; for a method, only
    /// the methods of its class.
    is_priv: bool = false,
    /// A method of a class: its own name (`heal`). The function is named
    /// `Class_name`, and its first parameter is `self`, the object.
    method: ?[]const u8 = null,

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
    /// `priv`: only the file that declares it may use it.
    is_priv: bool = false,
};

/// A `class` is a struct whose values are objects: made on the heap, used
/// through references (copying one copies the reference), freed with `free`
/// or `destroy`, and with methods.
pub const TypeKind = enum { @"struct", @"enum", @"union", @"opaque", class };

/// A struct field (`name: T = default | desc`), enum value (`name`) or union
/// variant (`name` or `name: T`).
pub const Field = struct {
    name: []const u8,
    ty: ?[]const u8 = null,
    default: ?Expr = null,
    desc: ?[]const u8 = null,
    line: u32,
    col: u32,
    /// `priv` inside a `class`: only the class's own methods may use it.
    is_priv: bool = false,
};

pub const TypeDecl = struct {
    kind: TypeKind,
    name: []const u8,
    fields: []const Field,
    /// For `type Name | description`: what the AI should define it as.
    desc: ?[]const u8 = null,
    line: u32,
    col: u32,
    /// `extern type Name`: a pointer to the C type of that name (kind is `opaque`).
    is_extern: bool = false,
    /// `priv`: only the file that declares it may use it.
    is_priv: bool = false,
    /// A record: the type of a `{ 23, name: "x" }` literal, made by the
    /// parser. Its fields' types come from the values (check.zig); a value
    /// given by place is field `_0`, `_1`, ... and every field is also
    /// reached by its place: `rec[1]`.
    anon: bool = false,

    pub fn field(t: TypeDecl, name: []const u8) ?Field {
        for (t.fields) |f| if (u.eql(f.name, name)) return f;
        return null;
    }
};

/// `NAME :: value` or `Type NAME :: value` at the top level. Without a type,
/// `ty` is "" until check.resolve fills it in.
pub const Const = struct {
    name: []const u8,
    ty: []const u8,
    value: Expr,
    line: u32,
    col: u32,
    /// `priv`: only the file that declares it may use it.
    is_priv: bool = false,
    /// A constant of a class (`NAME :: value` inside `class Node { }`): the
    /// class's name. `name` is then `Node_NAME`, and `member` is `NAME`. With
    /// `is_priv`, only the class's own methods may use it.
    owner: ?[]const u8 = null,
    member: []const u8 = "",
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
    /// `import NAME PATH` and `import PATH` lines (resolved by project.load).
    imports: []Import = &.{},
    /// `@ text` lines at the top level: declarations the AI writes as Yum code
    /// (fill.zig). Only the parser's own result has them.
    fills: []Intent = &.{},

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
    /// Other places that explain the error, printed under it.
    notes: []const Note = &.{},
};

pub const Note = struct { line: u32, col: u32, msg: []const u8 };

pub const Diags = struct {
    list: std.ArrayList(Diag) = .empty,

    pub fn add(d: *Diags, severity: Severity, code: []const u8, line: u32, col: u32, msg: []const u8) void {
        u.append(Diag, &d.list, .{ .severity = severity, .code = code, .line = line, .col = col, .msg = msg });
    }
    pub fn err(d: *Diags, code: []const u8, line: u32, col: u32, msg: []const u8) void {
        d.add(.err, code, line, col, msg);
    }
    /// An error with notes that point at other lines.
    pub fn errNotes(d: *Diags, code: []const u8, line: u32, col: u32, msg: []const u8, notes: []const Note) void {
        const owned = u.gpa.dupe(Note, notes) catch u.oom();
        u.append(Diag, &d.list, .{ .severity = .err, .code = code, .line = line, .col = col, .msg = msg, .notes = owned });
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
            showAt(file_path, lines, x.line, x.col, u.fmt("{s} {s}: {s}", .{ kind, x.code, x.msg }));
            for (x.notes) |n| showAt(file_path, lines, n.line, n.col, u.fmt("{s}: {s}", .{ u.cyan("note"), n.msg }));
        }
    }

    /// `file:line:col: text`, then the source line with a caret under the column.
    fn showAt(file_path: []const u8, lines: [][]const u8, line: u32, col: u32, text: []const u8) void {
        const src_file = sourceOf(line);
        const shown_path = if (src_file) |s| s.path else file_path;
        const shown_line = if (src_file) |s| line - s.base else line;
        u.print("{s}:{d}:{d}: {s}\n", .{ shown_path, shown_line, col, text });
        if (line >= 1 and line <= lines.len) {
            const src = lines[line - 1];
            u.print("    {s}\n", .{src});
            var caret: u.Str = .empty;
            var i: u32 = 1;
            while (i < col) : (i += 1) {
                const ch: u8 = if (i - 1 < src.len and src[i - 1] == '\t') '\t' else ' ';
                caret.append(u.gpa, ch) catch u.oom();
            }
            u.print("    {s}{s}\n", .{ caret.items, u.green("^") });
        }
    }
};

pub fn findType(file: File, name: []const u8) ?*const TypeDecl {
    for (file.types) |*t| if (u.eql(t.name, name)) return t;
    return null;
}

// ---- classes (objects) -----------------------------------------------------------

/// The classes of the program being compiled (their names as the program
/// knows them). Set by `noteClasses`, so that a type name alone says whether
/// it is an object where no ast.File is at hand.
pub var class_names: []const []const u8 = &.{};

pub fn noteClasses(file: File) void {
    var list: std.ArrayList([]const u8) = .empty;
    for (file.types) |t| if (t.kind == .class) list.append(u.gpa, t.name) catch u.oom();
    class_names = list.items;
}

/// Is `t` (a type as written, `!` allowed) an object of a class?
pub fn isClass(t: []const u8) bool {
    const b = canFailBase(t);
    for (class_names) |c| if (u.eql(c, b)) return true;
    return false;
}

/// `?T` where `T` is a class: an object, or null.
pub fn isOptClass(t: []const u8) bool {
    const b = canFailBase(t);
    return b.len > 1 and b[0] == '?' and isClass(b[1..]);
}

/// The method `name` of the class `class`, or null.
pub fn findMethod(file: File, class: []const u8, name: []const u8) ?*const Fn {
    for (file.fns) |*f| {
        const m = f.method orelse continue;
        if (u.eql(m, name) and f.params.len > 0 and u.eql(f.params[0].ty, class)) return f;
    }
    return null;
}

/// Does changing `e` (a path like `a.b[i].c` whose root variable has the
/// type `root_ty`) change an object that `e` reaches through a reference,
/// rather than the root variable itself? `node.value = 3` changes the object
/// `node` refers to, not `node`.
pub fn throughObject(file: File, e: Expr, root_ty: []const u8) bool {
    // `*p = 3` changes what `p` points at, not `p`
    if (isDeref(e)) return true;
    if (e.kind != .field and e.kind != .index) return false;
    const base = e.lhs.?.*;
    const bt = pathType(file, base, root_ty) orelse return false;
    if (isClass(bt) or pointee(bt) != null) return true;
    return throughObject(file, base, root_ty);
}

/// The type of a path `a.b[i].c` whose root has the type `root_ty`.
fn pathType(file: File, e: Expr, root_ty: []const u8) ?[]const u8 {
    switch (e.kind) {
        .ident => return canFailBase(root_ty),
        .field => {
            const bt = pathType(file, e.lhs.?.*, root_ty) orelse return null;
            // `p.hp` on a pointer `p` is the field of what it points at
            const td = findType(file, pointee(bt) orelse canFailBase(bt)) orelse return null;
            const f = td.field(e.op) orelse return null;
            return f.ty;
        },
        .index => {
            const bt = canFailBase(pathType(file, e.lhs.?.*, root_ty) orelse return null);
            if (bt.len >= 2 and bt[0] == '[' and bt[bt.len - 1] == ']') return u.trim(bt[1 .. bt.len - 1]);
            return null;
        },
        else => return null,
    }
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

// ---- numbers ----------------------------------------------------------------------

/// Integer types of a fixed size. `int` is any integer: it takes the size of
/// the specific type it meets, and is 64 bits when it meets none.
pub const sized_ints = [_][]const u8{ "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64" };

fn canFailBase(t: []const u8) []const u8 {
    return if (t.len > 0 and t[0] == '!') t[1..] else t;
}

/// The `T` of a pointer type `*T` (written `T *name` or `*T name`), or null
/// when `t` isn't a pointer.
pub fn pointee(t: []const u8) ?[]const u8 {
    const b = canFailBase(t);
    return if (b.len > 1 and b[0] == '*') b[1..] else null;
}

/// `*p` or `&x`: a dereference or an address.
pub fn isDeref(e: Expr) bool {
    return e.kind == .unary and u.eql(e.op, "*");
}

pub fn isAddress(e: Expr) bool {
    return e.kind == .unary and u.eql(e.op, "&");
}

pub fn isSizedInt(t: []const u8) bool {
    const b = canFailBase(t);
    for (sized_ints) |s| if (u.eql(b, s)) return true;
    return false;
}

/// `int` or a specific integer type.
pub fn isInt(t: []const u8) bool {
    return u.eql(canFailBase(t), "int") or isSizedInt(t);
}

/// The type two values meet in: the same type, or the specific integer type
/// when the other one is `int`. Null when they can't be mixed.
pub fn unify(a: []const u8, b: []const u8) ?[]const u8 {
    const x = canFailBase(a);
    const y = canFailBase(b);
    if (u.eql(x, y)) return x;
    if (isInt(x) and isInt(y)) {
        if (u.eql(x, "int")) return y;
        if (u.eql(y, "int")) return x;
    }
    return null;
}

// ---- what the source leaves out ---------------------------------------------------

/// Math builtins: a number in, a float out (`floor`, `ceil` and `round` give an int).
pub const math_fns = [_][]const u8{ "sqrt", "sin", "cos", "tan", "ln", "exp", "floor", "ceil", "round" };

pub fn isMathFn(name: []const u8) bool {
    for (math_fns) |m| if (u.eql(name, m)) return true;
    return false;
}

/// `pi` (also `π`) and `tau` (`τ`): builtin constants, as exact as a float
/// holds them. A local, parameter, global or constant of that name hides them.
pub fn isMathConst(name: []const u8) bool {
    return u.eql(name, "pi") or u.eql(name, "tau");
}

/// Builtins that give a value.
pub const value_builtins = [_][]const u8{ "float", "int", "len", "min", "max", "abs", "str", "pop", "rand", "factorial" } ++ sized_ints ++ math_fns;

pub fn isValueBuiltin(name: []const u8) bool {
    for (value_builtins) |b| if (u.eql(name, b)) return true;
    if (findFileBuiltin(name)) |fb| return !u.eql(fb.ret, "!void");
    if (findTextBuiltin(name) != null) return true;
    return false;
}

/// A builtin for files and folders. Paths are relative to the working folder.
pub const FileBuiltin = struct {
    name: []const u8,
    params: []const []const u8,
    ret: []const u8,
};

pub const file_builtins = [_]FileBuiltin{
    .{ .name = "read_file", .params = &.{"str"}, .ret = "!str" },
    .{ .name = "write_file", .params = &.{ "str", "str" }, .ret = "!void" },
    .{ .name = "append_file", .params = &.{ "str", "str" }, .ret = "!void" },
    .{ .name = "delete_file", .params = &.{"str"}, .ret = "!void" },
    .{ .name = "file_exists", .params = &.{"str"}, .ret = "bool" },
    .{ .name = "list_folder", .params = &.{"str"}, .ret = "![str]" },
    .{ .name = "make_folder", .params = &.{"str"}, .ret = "!void" },
    .{ .name = "delete_folder", .params = &.{"str"}, .ret = "!void" },
    .{ .name = "open_file", .params = &.{"str"}, .ret = "!void" },
    .{ .name = "open_folder", .params = &.{"str"}, .ret = "!void" },
    // the console, not a file: `input("> ")` shows the text, then reads one line
    // (without its line break; "" when there is no more input). `input()` shows nothing.
    .{ .name = "input", .params = &.{"str"}, .ret = "str" },
};

pub fn findFileBuiltin(name: []const u8) ?FileBuiltin {
    for (file_builtins) |fb| if (u.eql(name, fb.name)) return fb;
    return null;
}

/// A builtin for text (SPEC.md 5.4f). `str(x)` and `a + b` on two `str`
/// values are compiled apart: they aren't in this table.
pub const text_builtins = [_]FileBuiltin{
    .{ .name = "contains", .params = &.{ "str", "str" }, .ret = "bool" },
    .{ .name = "starts_with", .params = &.{ "str", "str" }, .ret = "bool" },
    .{ .name = "ends_with", .params = &.{ "str", "str" }, .ret = "bool" },
    .{ .name = "find", .params = &.{ "str", "str" }, .ret = "?int" },
    .{ .name = "slice", .params = &.{ "str", "int", "int" }, .ret = "str" },
    .{ .name = "split", .params = &.{ "str", "str" }, .ret = "[str]" },
    .{ .name = "join", .params = &.{ "[str]", "str" }, .ret = "str" },
    .{ .name = "trim", .params = &.{"str"}, .ret = "str" },
    .{ .name = "upper", .params = &.{"str"}, .ret = "str" },
    .{ .name = "lower", .params = &.{"str"}, .ret = "str" },
    .{ .name = "replace", .params = &.{ "str", "str", "str" }, .ret = "str" },
    .{ .name = "repeat", .params = &.{ "str", "int" }, .ret = "str" },
    .{ .name = "to_int", .params = &.{"str"}, .ret = "?int" },
    .{ .name = "to_float", .params = &.{"str"}, .ret = "?float" },
};

pub fn findTextBuiltin(name: []const u8) ?FileBuiltin {
    for (text_builtins) |tb| if (u.eql(name, tb.name)) return tb;
    return null;
}

/// Whether a local is changed after its declaration. yumc works this out, so
/// the source never says `var` or `const`.
pub const Mut = enum {
    /// Never assigned: a constant in the generated code.
    never,
    /// Assigned (or appended to) by code.
    code,
    /// Only a `|` line or explicit code mentions it, and may change it.
    prose,
};

pub fn mutability(stmts: []const Stmt, name: []const u8) Mut {
    var m: Mut = .never;
    scanMut(stmts, .{ .name = name }, &m);
    return m;
}

/// `mutability` of a local of the type `ty`: changing an object the local
/// refers to (`node.value = 3`, `append(node.kids, k)`) doesn't change the local.
pub fn mutabilityOf(file: File, stmts: []const Stmt, name: []const u8, ty: []const u8) Mut {
    var m: Mut = .never;
    scanMut(stmts, .{ .name = name, .file = file, .ty = ty }, &m);
    return m;
}

/// The local whose changes `scanMut` looks for, with its type when known.
const MutOf = struct {
    name: []const u8,
    file: ?File = null,
    ty: []const u8 = "",

    /// Does changing `target` change the local?
    fn changes(w: MutOf, target: Expr) bool {
        const r = rootName(target) orelse return false;
        if (!u.eql(r, w.name)) return false;
        // `*p = 3`, `(*p).hp = 3`: what `p` points at changes, not `p`
        var t = target;
        while (t.kind == .field or t.kind == .index or isDeref(t)) : (t = t.lhs.?.*) if (isDeref(t)) return false;
        if (w.file) |f| if (throughObject(f, target, w.ty)) return false;
        return true;
    }
};

/// The variable at the root of `a.b[i].c`.
pub fn rootName(e: Expr) ?[]const u8 {
    var r = e;
    while (r.kind == .field or r.kind == .index or isDeref(r)) r = r.lhs.?.*;
    return if (r.kind == .ident) r.text else null;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, word)) |hit| {
        const end = hit + word.len;
        const left = hit == 0 or !u.isIdentChar(text[hit - 1]);
        const right = end >= text.len or !u.isIdentChar(text[end]);
        if (left and right) return true;
        from = hit + 1;
    }
    return false;
}

/// Builtins that change the list they are given (SPEC.md 5.4g).
pub const list_mutators = [_][]const u8{ "append", "remove", "insert", "pop", "clear", "reverse", "sort" };

pub fn isListMutator(name: []const u8) bool {
    for (list_mutators) |m| if (u.eql(name, m)) return true;
    return false;
}

/// True if `e` holds a call that changes the list `name` (`pop(name)` in a
/// larger expression, say).
pub fn exprMutates(e: Expr, name: []const u8) bool {
    return exprChanges(e, .{ .name = name });
}

fn exprChanges(e: Expr, w: MutOf) bool {
    switch (e.kind) {
        .call => {
            const c = e.call.?.*;
            // sort and reverse move the items but not the list itself: a constant list in Zig
            if (isListMutator(c.name) and !u.eql(c.name, "sort") and !u.eql(c.name, "reverse") and c.args.len > 0) if (w.changes(c.args[0])) return true;
            for (c.args) |a| if (exprChanges(a, w)) return true;
            return false;
        },
        .unary => {
            // `&x` hands out a way to change `x`
            if (isAddress(e) and w.changes(e.lhs.?.*)) return true;
            return exprChanges(e.lhs.?.*, w);
        },
        .binary, .index => return exprChanges(e.lhs.?.*, w) or exprChanges(e.rhs.?.*, w),
        .field => return exprChanges(e.lhs.?.*, w),
        .struct_lit => {
            for (e.fields) |fi| if (exprChanges(fi.value, w)) return true;
            return false;
        },
        .list => {
            for (e.items) |it| if (exprChanges(it, w)) return true;
            return false;
        },
        else => return false,
    }
}

fn condMutates(c: Cond, w: MutOf) bool {
    return switch (c) {
        .expr => |e| exprChanges(e, w),
        .prose => false,
    };
}

/// `if | read $name, or exit |`: a prose condition may change what it names,
/// as a `|` line may.
fn proseCondMut(c: Cond, w: MutOf, m: *Mut) void {
    if (c == .prose and m.* == .never and hasWord(c.prose, w.name)) m.* = .prose;
}

fn scanMut(stmts: []const Stmt, w: MutOf, m: *Mut) void {
    for (stmts) |s| switch (s) {
        .assign => |a| {
            if (exprChanges(a.value, w)) m.* = .code;
            if (w.changes(a.target)) m.* = .code;
        },
        .call => |c| {
            const cp: Expr = .{ .kind = .call, .text = c.name, .call = @constCast(&c) };
            if (exprChanges(cp, w)) m.* = .code;
        },
        .bind => |b| if (exprChanges(b.value, w)) {
            m.* = .code;
        },
        .ret => |r| if (r.value) |v| {
            if (exprChanges(v, w)) m.* = .code;
        },
        .intent => |it| {
            if (m.* == .never and hasWord(it.text, w.name)) m.* = .prose;
            scanMut(it.children, w, m);
        },
        .explicit => |e| if (m.* == .never and hasWord(e.raw, w.name)) {
            m.* = .prose;
        },
        .@"if" => |f| {
            if (condMutates(f.cond, w)) m.* = .code;
            proseCondMut(f.cond, w, m);
            if (f.unless) |c| {
                if (condMutates(c, w)) m.* = .code;
                proseCondMut(c, w, m);
            }
            scanMut(f.then, w, m);
            if (f.else_body) |eb| scanMut(eb, w, m);
        },
        .@"while" => |wh| {
            if (condMutates(wh.cond, w)) m.* = .code;
            proseCondMut(wh.cond, w, m);
            scanMut(wh.body, w, m);
        },
        .@"for" => |f| scanMut(f.body, w, m),
        .match => |mm| {
            if (exprChanges(mm.value, w)) m.* = .code;
            for (mm.cases) |cs| scanMut(cs.body, w, m);
        },
        .@"defer" => |d| scanMut(d.body, w, m),
        else => {},
    };
}

// ---- crossing to C (`extern` declarations and `kind = lib`) ------------------------

pub const CKind = enum { void, int, float, bool, str, @"enum", handle, @"struct" };

/// How a value of the Yum type `t` crosses to C, or null if it can't (lists,
/// `?T`, `!T`, unions, structs holding any of those or a `str`).
pub fn cKind(file: File, t: []const u8) ?CKind {
    if (t.len == 0 or t[0] == '!' or t[0] == '?' or t[0] == '[') return null;
    if (u.eql(t, "void")) return .void;
    if (isInt(t)) return .int;
    if (u.eql(t, "float")) return .float;
    if (u.eql(t, "bool")) return .bool;
    if (u.eql(t, "str")) return .str;
    const td = findType(file, t) orelse return null;
    return switch (td.kind) {
        .@"enum" => .@"enum",
        .@"opaque" => if (td.is_extern) .handle else null,
        .@"union", .class => null,
        .@"struct" => if (cStruct(file, td.*)) .@"struct" else null,
    };
}

/// Can this struct be laid out as a C struct? Every field must cross by value.
pub fn cStruct(file: File, td: TypeDecl) bool {
    for (td.fields) |f| {
        const k = cKind(file, f.ty orelse return false) orelse return false;
        if (k == .str or k == .void) return false;
    }
    return td.fields.len > 0;
}

// ---- names that code uses ----------------------------------------------------

/// Does code in `stmts` use the name (read it, change it, call through it)?
/// Prose and `explicit` code don't count: what the AI writes may or may not.
/// A name that isn't used must still be touched in Zig (`_ = &x;`), which
/// rejects unused locals.
pub fn usesName(stmts: []const Stmt, name: []const u8) bool {
    for (stmts) |s| if (stmtUses(s, name)) return true;
    return false;
}

fn condUses(c: Cond, name: []const u8) bool {
    return switch (c) {
        .expr => |e| exprUses(e, name),
        .prose => false,
    };
}

fn stmtUses(s: Stmt, name: []const u8) bool {
    return switch (s) {
        .@"while" => |w| condUses(w.cond, name) or usesName(w.body, name),
        .@"for" => |f| exprUses(f.iter, name) or (f.range_end != null and exprUses(f.range_end.?, name)) or usesName(f.body, name),
        .@"break", .@"continue", .attr, .hint, .explicit => false,
        .intent => |it| usesName(it.children, name),
        .ret => |r| r.value != null and exprUses(r.value.?, name),
        .call => |c| callUses(c, name),
        .@"defer" => |d| usesName(d.body, name),
        .law => |l| (l.expr != null and exprUses(l.expr.?, name)) or (l.given != null and exprUses(l.given.?, name)),
        .bind => |b| !b.zero and exprUses(b.value, name),
        .@"if" => |f| condUses(f.cond, name) or (f.unless != null and condUses(f.unless.?, name)) or usesName(f.then, name) or (f.else_body != null and usesName(f.else_body.?, name)),
        .assign => |a| exprUses(a.target, name) or exprUses(a.value, name),
        .match => |m| blk: {
            if (exprUses(m.value, name)) break :blk true;
            for (m.cases) |c| if (usesName(c.body, name)) break :blk true;
            break :blk false;
        },
    };
}

fn callUses(c: Call, name: []const u8) bool {
    if (c.recv) |rv| if (exprUses(rv.*, name)) return true;
    for (c.args) |a| if (exprUses(a, name)) return true;
    return false;
}

fn exprUses(e: Expr, name: []const u8) bool {
    return switch (e.kind) {
        .ident => u.eql(e.text, name),
        .call => callUses(e.call.?.*, name),
        .struct_lit => for (e.fields) |fi| {
            if (exprUses(fi.value, name)) break true;
        } else false,
        .list => for (e.items) |it| {
            if (exprUses(it, name)) break true;
        } else false,
        .binary, .unary, .index, .field => (e.lhs != null and exprUses(e.lhs.?.*, name)) or (e.rhs != null and exprUses(e.rhs.?.*, name)),
        .string, .int, .float, .boolean, .null_lit => false,
    };
}

// ---- mixing integer types -------------------------------------------------------

/// The values an integer expression can have, as far as yumc can prove.
pub const Range = struct { lo: i128, hi: i128 };

/// All the values of an integer type (`int` is 64 bits).
pub fn typeRange(t: []const u8) Range {
    const b = canFailBase(t);
    if (b.len >= 2 and (b[0] == 'u' or b[0] == 'i')) if (std.fmt.parseInt(u7, b[1..], 10)) |bits| {
        if (b[0] == 'u') return .{ .lo = 0, .hi = (@as(i128, 1) << bits) - 1 };
        return .{ .lo = -(@as(i128, 1) << (bits - 1)), .hi = (@as(i128, 1) << (bits - 1)) - 1 };
    } else |_| {};
    return typeRange("i64");
}

fn fitsRange(r: Range, t: []const u8) bool {
    const tr = typeRange(t);
    return r.lo >= tr.lo and r.hi <= tr.hi;
}

/// The type of a leaf of an expression, from whoever is asking (the checker or an emitter).
pub const TypeOf = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, e: Expr) ?[]const u8,
};

/// What `e` can be: exact for literals and constants, worked out through
/// `+ - * / %` and `-x`, and otherwise every value of its type.
pub fn exprRange(file: File, e: Expr, tof: TypeOf) Range {
    const clamp = std.math.maxInt(i64);
    switch (e.kind) {
        .int => {
            const v = std.fmt.parseInt(i128, std.mem.trim(u8, e.text, "()"), 0) catch return typeRange("i64");
            return .{ .lo = v, .hi = v };
        },
        .ident => if (findConst(file, e.text)) |k| if (k.value.kind == .int or k.value.kind == .unary or k.value.kind == .binary) {
            return exprRange(file, k.value, tof);
        },
        .unary => if (u.eql(e.op, "-")) {
            const r = exprRange(file, e.lhs.?.*, tof);
            return .{ .lo = -r.hi, .hi = -r.lo };
        },
        .binary => {
            const a = exprRange(file, e.lhs.?.*, tof);
            const b = exprRange(file, e.rhs.?.*, tof);
            if (u.eql(e.op, "+")) return .{ .lo = a.lo + b.lo, .hi = a.hi + b.hi };
            if (u.eql(e.op, "-")) return .{ .lo = a.lo - b.hi, .hi = a.hi - b.lo };
            if (u.eql(e.op, "*") and @max(@abs(a.lo), @abs(a.hi)) <= clamp and @max(@abs(b.lo), @abs(b.hi)) <= clamp) {
                const ps = [_]i128{ a.lo * b.lo, a.lo * b.hi, a.hi * b.lo, a.hi * b.hi };
                return .{ .lo = @min(@min(ps[0], ps[1]), @min(ps[2], ps[3])), .hi = @max(@max(ps[0], ps[1]), @max(ps[2], ps[3])) };
            }
            // `x % k` with k > 0: below k (and not below 0 for x that isn't)
            if (u.eql(e.op, "%") and b.lo > 0) {
                const k = b.hi - 1;
                return .{ .lo = if (a.lo >= 0) 0 else -k, .hi = if (a.hi <= 0) 0 else k };
            }
            // `x / k` with k > 0: shrinks toward 0
            if (u.eql(e.op, "/") and b.lo > 0) return .{ .lo = @divTrunc(a.lo, b.lo), .hi = @divTrunc(a.hi, b.lo) };
        },
        else => {},
    }
    if (tof.f(tof.ctx, e)) |t| if (isInt(t)) return typeRange(t);
    return typeRange("i64");
}

/// Two different integer types in `l op r` (`u8 + i32`). If yumc can prove
/// the result fits the smaller type, it is that type; otherwise it is the
/// smallest type that holds every value of both (`i32` here) and `widened`
/// says so, for a warning.
pub const Mixed = struct { ty: []const u8, widened: bool };

pub fn mixInts(file: File, op: []const u8, l: Expr, lt: []const u8, r: Expr, rt: []const u8, tof: TypeOf) Mixed {
    const a = canFailBase(lt);
    const b = canFailBase(rt);
    if (unify(a, b)) |t| return .{ .ty = t, .widened = false };
    const ar = typeRange(a);
    const br = typeRange(b);
    const narrow = if (ar.hi - ar.lo <= br.hi - br.lo) a else b;
    const whole: Expr = .{ .kind = .binary, .op = op, .lhs = @constCast(&l), .rhs = @constCast(&r), .text = "" };
    if (fitsRange(exprRange(file, whole, tof), narrow)) return .{ .ty = narrow, .widened = false };
    const both: Range = .{ .lo = @min(ar.lo, br.lo), .hi = @max(ar.hi, br.hi) };
    for ([_][]const u8{ "i8", "u8", "i16", "u16", "i32", "u32", "i64" }) |t| {
        if (fitsRange(both, t)) return .{ .ty = t, .widened = true };
    }
    return .{ .ty = "i64", .widened = true };
}

// ---- records ----------------------------------------------------------------------

/// Records made while a file is parsed (see TypeDecl.anon); parseAt takes them.
pub var records: std.ArrayList(TypeDecl) = .empty;
/// Numbers the records of the whole run, so files never share a name.
pub var record_count: usize = 0;

/// `rec[i]` on a record: the field in place `i` (a whole number written out).
pub fn recordField(file: File, ty: []const u8, index: Expr) ?Field {
    const td = findType(file, ty) orelse return null;
    if (!td.anon or index.kind != .int) return null;
    const i = std.fmt.parseInt(usize, index.text, 0) catch return null;
    return if (i < td.fields.len) td.fields[i] else null;
}

/// Is there a line the AI writes or reads in these statements, or in the
/// blocks inside them: `|` (also as a condition or a law), `@` or `§`?
/// (What a `~` mood can shape.)
pub fn hasAiLine(stmts: []const Stmt) bool {
    for (stmts) |s| if (filledAt(s.line())) return true else switch (s) {
        .intent, .hint => return true,
        .law => |l| if (l.expr == null) return true,
        .@"if" => |f| if (f.cond == .prose or (f.unless != null and f.unless.? == .prose) or hasAiLine(f.then) or (f.else_body != null and hasAiLine(f.else_body.?))) return true,
        .@"while" => |w| if (w.cond == .prose or hasAiLine(w.body)) return true,
        .@"for" => |f| if (hasAiLine(f.body)) return true,
        .@"defer" => |d| if (hasAiLine(d.body)) return true,
        .match => |m| for (m.cases) |c| if (hasAiLine(c.body)) return true,
        else => {},
    };
    return false;
}

/// The lines of the `@` lines that were replaced by their Yum code in this
/// load (fill.zig): what the AI wrote there still counts as AI-written for a
/// `~` above it. The statements of that code carry the `@` line's number.
pub var filled_lines: std.ArrayList(u32) = .empty;

fn filledAt(line: u32) bool {
    return std.mem.indexOfScalar(u32, filled_lines.items, line) != null;
}
