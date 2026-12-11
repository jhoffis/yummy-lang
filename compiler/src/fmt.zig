//! `yumc fmt`: lays a Yum file out the usual way. Only the space at the start
//! and the end of lines changes (four spaces per block, one more level for a
//! statement that runs on), plus runs of empty lines, which become one. The
//! words stay as they are, so nothing is compiled again because of it; yumc
//! checks that before it writes (see `sameProgram`).
const std = @import("std");
const u = @import("util.zig");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const canon = @import("canon.zig");

/// Parentheses and brackets that `code` leaves open (negative: closes more).
/// Strings are skipped.
fn openParens(code: []const u8) i32 {
    var n: i32 = 0;
    var in_str = false;
    var k: usize = 0;
    while (k < code.len) : (k += 1) {
        const ch = code[k];
        if (in_str) {
            if (ch == '\\') k += 1 else if (ch == '"') in_str = false;
        } else switch (ch) {
            '"' => in_str = true,
            '(', '[' => n += 1,
            ')', ']' => n -= 1,
            else => {},
        }
    }
    return n;
}

pub fn format(source: []const u8) []const u8 {
    const lines = u.splitLines(source);
    var out: u.Str = .empty;
    var depth: usize = 0;
    // parentheses still open from the lines before: a statement that runs on, or `| (` prose
    var open: i32 = 0;
    var in_comment = false;
    var blank = true; // no empty lines at the top
    // inside `| (` ... `)`: prose over several lines, free text
    var in_prose = false;
    // what ends it: `)`, or `}` for a `| {` block (every line a prose line of its own)
    var prose_end: u8 = ')';
    var li: usize = 0;
    while (li < lines.len) : (li += 1) {
        const line = lines[li];
        const t = u.trim(line);
        if (in_comment) {
            // inside `/* ... */`: as written
            u.putf(&out, "{s}\n", .{u.trimRight(line)});
            if (std.mem.indexOf(u8, line, "*/") != null) in_comment = false;
            continue;
        }
        if (t.len == 0) {
            if (!blank) u.put(&out, "\n");
            blank = true;
            continue;
        }
        blank = false;
        if (u.startsWith(t, "/*") and std.mem.indexOf(u8, t, "*/") == null) {
            indent(&out, depth);
            u.putf(&out, "{s}\n", .{t});
            in_comment = true;
            continue;
        }
        if (parser.explicitOpen(line)) |start| {
            // raw target code: copied as it is, up to its closing brace
            indent(&out, depth);
            u.putf(&out, "{s}\n", .{t});
            const end = parser.explicitEnd(lines, li, start) orelse parser.RawEnd{ .line = lines.len - 1, .pos = 0 };
            if (end.line == li) continue;
            li += 1;
            while (li < end.line) : (li += 1) u.putf(&out, "{s}\n", .{u.trimRight(lines[li])});
            const last = u.trim(lines[end.line]);
            if (u.startsWith(last, "}")) {
                indent(&out, depth);
                u.putf(&out, "{s}\n", .{last});
            } else u.putf(&out, "{s}\n", .{u.trimRight(lines[end.line])});
            continue;
        }

        if (in_prose and t[0] != prose_end) {
            indent(&out, depth + 1);
            u.putf(&out, "{s}\n", .{t});
            continue;
        }
        if (in_prose) {
            in_prose = false;
            indent(&out, depth);
            u.putf(&out, "{s}\n", .{t});
            continue;
        }
        const code = u.trim(parser.stripComment(t));
        const closes = code.len > 0 and code[0] == '}';
        if (closes and depth > 0) depth -= 1;
        // a `)` or `]` on a line of its own ends what runs on, at the level it began
        const closer = code.len > 0 and (code[0] == ')' or code[0] == ']');
        const extra: usize = if (open > 0 and !closer) 1 else 0;
        indent(&out, depth + extra);
        u.putf(&out, "{s}\n", .{t});

        const prose = t[0] == '|' or t[0] == '@' or t[0] == '~' or u.startsWith(t, "§");
        if (prose) {
            // free text: only `| (` opens something (prose over several lines)
            const last = if (code.len > 0) code[code.len - 1] else 0;
            if ((t[0] == '|' or t[0] == '@') and (last == '(' or u.eql(code, "| {"))) {
                in_prose = true;
                prose_end = if (last == '(') ')' else '}';
            }
        } else if (code.len > 0) {
            open += openParens(code);
            if (open < 0) open = 0;
            const last = code[code.len - 1];
            if (last == '{') depth += 1;
            // the end of a statement: nothing runs on from here, whatever the text held
            if (last == ';' or last == '{' or closes) open = 0;
        }
    }
    // no empty lines at the end
    while (out.items.len > 1 and out.items[out.items.len - 1] == '\n' and out.items[out.items.len - 2] == '\n') out.items.len -= 1;
    return out.items;
}

fn indent(out: *u.Str, depth: usize) void {
    for (0..depth) |_| u.put(out, "    ");
}

/// Do `a` and `b` mean the same to yumc: the same canonical text and the same findings?
pub fn sameProgram(path: []const u8, a: []const u8, b: []const u8) bool {
    var da: ast.Diags = .{};
    var db: ast.Diags = .{};
    const fa = parser.parse(path, a, &da);
    const fb = parser.parse(path, b, &db);
    if (da.list.items.len != db.list.items.len) return false;
    if (fa.fns.len != fb.fns.len or fa.imports.len != fb.imports.len) return false;
    return u.eql(closersLeft(canon.fileText(fa, &.{}, false)), closersLeft(canon.fileText(fb, &.{}, false)));
}

/// `text` with every line that is only a `}` moved to the left edge: how far
/// in the closing brace of an `explicit` block stands is layout, not meaning.
fn closersLeft(text: []const u8) []const u8 {
    var out: u.Str = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) u.put(&out, "\n");
        first = false;
        u.put(&out, if (u.eql(u.trim(line), "}")) "}" else line);
    }
    return out.items;
}

test "format" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    u.gpa = arena.allocator();
    const src =
        \\
        \\struct Hero {
        \\  str name
        \\      int hp = 3   
        \\}
        \\
        \\
        \\
        \\int twice(int n) {
        \\<- n * 2;
        \\}
        \\main {
        \\  hero := Hero{
        \\  name: "A {",
        \\  };
        \\      if hero.hp > 2 {   // a { in a comment
        \\  print(
        \\  hero.name,
        \\  twice(hero.hp)
        \\  );
        \\          } else {
        \\  | (
        \\  say something :) kind
        \\     and (more
        \\  )
        \\  }
        \\  explicit {
        \\        if (true) { }
        \\  }
        \\}
        \\
        \\
    ;
    const want =
        \\struct Hero {
        \\    str name
        \\    int hp = 3
        \\}
        \\
        \\int twice(int n) {
        \\    <- n * 2;
        \\}
        \\main {
        \\    hero := Hero{
        \\        name: "A {",
        \\    };
        \\    if hero.hp > 2 {   // a { in a comment
        \\        print(
        \\            hero.name,
        \\            twice(hero.hp)
        \\        );
        \\    } else {
        \\        | (
        \\            say something :) kind
        \\            and (more
        \\        )
        \\    }
        \\    explicit {
        \\        if (true) { }
        \\    }
        \\}
        \\
    ;
    const got = format(src);
    try std.testing.expectEqualStrings(want, got);
    // formatting what is formatted changes nothing
    try std.testing.expectEqualStrings(want, format(got));
    try std.testing.expect(sameProgram("t.yum", src, got));
}
