//! Tests: a row of code text as tall as the font size times the setting,
//! in whole pixels, and the multiples a setting may give.

const std = @import("std");
const rstd = @import("rstd");
const editor = @import("../__root__.zig");

const testing = std.testing;
const line_height = editor.line_height;

test "line height: the font size in pixels times the setting, to the nearest pixel" {
    // 11 points is 14.67 pixels
    try testing.expectEqual(@as(f32, 15), line_height.pixels(11, 1));
    try testing.expectEqual(@as(f32, 18), line_height.pixels(11, 1.2));
    try testing.expectEqual(@as(f32, 22), line_height.pixels(11, 1.5));
    try testing.expectEqual(@as(f32, 16), line_height.pixels(12, 1));
    try testing.expectEqual(@as(f32, 1), line_height.pixels(0, 1));
}

test "line height: by default, 1.2 times the font size" {
    try testing.expectEqual(@as(f32, 1.2), line_height.default);
    try testing.expect(line_height.taken(line_height.default));
    try testing.expectEqual(@as(f32, 18), line_height.pixels(11, line_height.default));
}

test "line height: multiples from a half to four are taken" {
    for ([_]f32{ 0.5, 1, 1.3, 4 }) |v| try testing.expect(line_height.taken(v));
    for ([_]f32{ 0, 0.4, 4.5, -1, std.math.nan(f32), std.math.inf(f32) }) |v| try testing.expect(!line_height.taken(v));
}

test "line height: how far a font's highest glyph rises above a row's top" {
    // a font of ascent 900, descent 200 and highest glyph 1017 units of 1000 at 11 points
    const m: rstd.rgl.font.cache.Metrics = .{ .ascent = 13.2, .descent = 2.933, .top = 14.916 };
    // rows of 15, 18 and 22 pixels have their baselines 12, 14 and 16 below their tops
    try testing.expectEqual(@as(f32, 3), line_height.overshoot(m, 15, 0));
    try testing.expectEqual(@as(f32, 1), line_height.overshoot(m, 18, 0));
    try testing.expectEqual(@as(f32, 0), line_height.overshoot(m, 22, 0));
    // and clear of a pixel something draws over at the top
    try testing.expectEqual(@as(f32, 4), line_height.overshoot(m, 15, 1));
    try testing.expectEqual(@as(f32, 2), line_height.overshoot(m, 18, 1));
    try testing.expectEqual(@as(f32, 0), line_height.overshoot(m, 22, 1));
    // never more than the row, and nothing for a font without a top
    try testing.expectEqual(@as(f32, 4), line_height.overshoot(.{ .ascent = 13.2, .descent = 2.933, .top = 40 }, 4, 1));
    try testing.expectEqual(@as(f32, 0), line_height.overshoot(.{ .ascent = 13.2, .descent = 2.933 }, 18, 1));
}
