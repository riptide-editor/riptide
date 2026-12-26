//! Whether an agent's edit would take back lines the user changed and did
//! not save (#934): the edit's text against the file's text as it is here,
//! where that is not what the file has on disk.

const std = @import("std");
const rstd = @import("rstd");

const Allocator = std.mem.Allocator;
const diff = rstd.text.diff;

/// Whether putting `result` in place of `now`, whose file has `saved`,
/// replaces or takes out a line that is not saved, or brings back one whose
/// removal is not saved.
pub fn replaced(arena: Allocator, saved: []const u8, now: []const u8, result: []const u8) Allocator.Error!bool {
    const s = try diff.split(arena, saved);
    const n = try diff.split(arena, now);
    const r = try diff.split(arena, result);
    const mine = try diff.regions(arena, s, n);
    for (try diff.regions(arena, n, r)) |t| {
        const end = t.old + t.old_len;
        for (mine) |m| {
            if (t.old < m.new + m.new_len and m.new < end) return true;
            if (m.new_len != 0 or m.new < t.old or m.new > end) continue;
            // a removal is undone only where one of its lines comes back
            for (s[m.old..][0..m.old_len]) |line| {
                if (std.mem.trim(u8, line, " \t\r\n").len == 0) continue;
                for (r[t.new..][0..t.new_len]) |x| if (std.mem.eql(u8, x, line)) return true;
            }
        }
    }
    return false;
}

/// The text the edit of `old` into `new` gives a file: put into `now`, which
/// the agent may have read here, else into `saved`, which it read from the
/// disk; `new` itself where there is no `old`. Null where neither has `old`.
pub fn edited(arena: Allocator, saved: []const u8, now: []const u8, old: ?[]const u8, new: []const u8) Allocator.Error!?[]const u8 {
    const o = old orelse return new;
    if (o.len == 0) return new;
    for ([_][]const u8{ now, saved }) |text| {
        const at = std.mem.find(u8, text, o) orelse continue;
        return try std.mem.concat(arena, u8, &.{ text[0..at], new, text[at + o.len ..] });
    }
    return null;
}

test {
    _ = @import("_test/unsaved_lines.zig");
}
