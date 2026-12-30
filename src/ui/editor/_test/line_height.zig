//! Tests: a row of code text as tall as the font size times the setting,
//! in whole pixels, and the multiples a setting may give.

const std = @import("std");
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
