//! Tests: which edits take back lines not saved, and what an edit gives.

const std = @import("std");
const lines = @import("../unsaved_lines.zig");

const testing = std.testing;

test "ide agents unsaved lines: an edit elsewhere takes nothing back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = "a\nb\nc\nd\ne\n";
    const now = "a\nb\nmine\nc\nd\ne\n";
    // the user's line stays
    try testing.expect(!try lines.replaced(a, saved, now, now));
    try testing.expect(!try lines.replaced(a, saved, now, "A\nb\nmine\nc\nd\ne\nf\n"));
    // it goes, or is another
    try testing.expect(try lines.replaced(a, saved, now, "A\nb\nc\nd\ne\n"));
    try testing.expect(try lines.replaced(a, saved, now, "a\nb\nmine too\nc\nd\ne\n"));
    // nothing is unsaved
    try testing.expect(!try lines.replaced(a, saved, saved, "x\n"));
}

test "ide agents unsaved lines: a removal is taken back where its line comes again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = "a\nb\nc\nd\n";
    const now = "a\nc\nd\n";
    try testing.expect(try lines.replaced(a, saved, now, saved));
    try testing.expect(!try lines.replaced(a, saved, now, "a\nnew\nc\nd\n"));
    try testing.expect(!try lines.replaced(a, saved, now, "a\nc\nD\n"));
}

test "ide agents unsaved lines: what an edit of a part gives" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("a\nB\nmine\n", (try lines.edited(a, "a\nb\n", "a\nb\nmine\n", "b\n", "B\n")).?);
    // read from the disk, which has not the user's line
    try testing.expectEqualStrings("a\nB\nc\n", (try lines.edited(a, "a\nb\nc\n", "a\nb\nmine\nc\n", "b\nc\n", "B\nc\n")).?);
    try testing.expectEqualStrings("all\n", (try lines.edited(a, "a\n", "b\n", null, "all\n")).?);
    try testing.expect(try lines.edited(a, "a\n", "b\n", "c\n", "d\n") == null);
}
