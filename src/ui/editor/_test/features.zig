//! Tests: code text drawn by the font's OpenType features keeps one column
//! a character, so a click lands where it would without them.

const std = @import("std");
const view_test = @import("view.zig");

const testing = std.testing;

const line = "a -> b === c != d // e /* f */ www <= >=\n";

/// Where a click at each of a row's points puts the cursor.
fn clicks(on: bool) ![100]usize {
    var fx: view_test.Fixture = undefined;
    try fx.init(1);
    defer fx.deinit();
    fx.buf.deinit();
    fx.buf = try .initText(testing.allocator, line);
    if (on) try fx.cache.setFeatures(&.{ "calt".*, "ss01".*, "ss02".* });
    fx.font_features = on;
    for (0..2) |_| _ = try fx.frame(true);
    var out: [100]usize = undefined;
    for (&out, 0..) |*c, i| {
        // apart, so that no click is a double one
        fx.h.now_us += 1_000_000;
        try fx.h.moveMouse(@floatFromInt(i * 5), 6);
        try fx.h.press(.left);
        _ = try fx.frame(true);
        try fx.h.release(.left);
        _ = try fx.frame(true);
        c.* = fx.buf.primarySelection().cursor;
    }
    return out;
}

test "editor features: a click inside a ligature puts the cursor where it does without it" {
    const off = try clicks(false);
    const on = try clicks(true);
    try testing.expectEqualSlices(usize, &off, &on);
    // the clicks reach every character, the ones the ligatures took too
    for (1..line.len - 1) |k| try testing.expect(std.mem.findScalar(usize, &on, k) != null);
}

test "editor features: ss01 draws the default font's ligatures of equals signs, each character in its column" {
    var fx: view_test.Fixture = undefined;
    try fx.init(1);
    defer fx.deinit();
    const plain = try fx.cache.runFromString(fx.code, 12, 0, 0, .{ .features = true }, "a == b");
    const plain_w = plain.dim.x;
    const plain_pieces = try testing.allocator.dupe(@TypeOf(plain.pieces[0]), plain.pieces);
    defer testing.allocator.free(plain_pieces);
    try fx.cache.setFeatures(&.{"ss01".*});
    const liga = try fx.cache.runFromString(fx.code, 12, 0, 0, .{ .features = true }, "a == b");
    try testing.expectEqual(plain_pieces.len, liga.pieces.len);
    try testing.expectEqual(plain_w, liga.dim.x);
    var changed = false;
    for (plain_pieces, liga.pieces) |p, q| {
        try testing.expectEqual(p.advance, q.advance);
        if (!std.meta.eql(p.subrect, q.subrect)) changed = true;
    }
    try testing.expect(changed);
}
