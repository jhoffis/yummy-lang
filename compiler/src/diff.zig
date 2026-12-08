//! Line diff (longest common subsequence) for `yumc diff`.
const std = @import("std");
const u = @import("util.zig");

pub const Op = enum { same, del, add };
pub const Line = struct { op: Op, text: []const u8 };

pub fn lines(old: []const u8, new: []const u8) []Line {
    const a = u.splitLines(u.trimRight(old));
    const b = u.splitLines(u.trimRight(new));
    const n = a.len;
    const m = b.len;
    // lcs[i][j] = LCS length of a[i..] and b[j..]
    const lcs = u.gpa.alloc(u32, (n + 1) * (m + 1)) catch u.oom();
    @memset(lcs, 0);
    const w = m + 1;
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        var j: usize = m;
        while (j > 0) {
            j -= 1;
            lcs[i * w + j] = if (u.eql(a[i], b[j])) lcs[(i + 1) * w + j + 1] + 1 else @max(lcs[(i + 1) * w + j], lcs[i * w + j + 1]);
        }
    }
    var out: std.ArrayList(Line) = .empty;
    i = 0;
    var j: usize = 0;
    while (i < n or j < m) {
        if (i < n and j < m and u.eql(a[i], b[j])) {
            u.append(Line, &out, .{ .op = .same, .text = a[i] });
            i += 1;
            j += 1;
        } else if (i < n and (j == m or lcs[(i + 1) * w + j] >= lcs[i * w + j + 1])) {
            u.append(Line, &out, .{ .op = .del, .text = a[i] });
            i += 1;
        } else {
            u.append(Line, &out, .{ .op = .add, .text = b[j] });
            j += 1;
        }
    }
    return out.items;
}

/// Print a diff, showing changed lines with one line of context around them.
pub fn show(old: []const u8, new: []const u8) void {
    const d = lines(old, new);
    for (d, 0..) |l, k| {
        switch (l.op) {
            .add => u.print("    {s}\n", .{u.green(u.fmt("+ {s}", .{l.text}))}),
            .del => u.print("    {s}\n", .{u.red(u.fmt("- {s}", .{l.text}))}),
            .same => {
                const near = (k > 0 and d[k - 1].op != .same) or (k + 1 < d.len and d[k + 1].op != .same);
                if (near) u.print("    {s}\n", .{u.dim(u.fmt("  {s}", .{l.text}))});
            },
        }
    }
}
