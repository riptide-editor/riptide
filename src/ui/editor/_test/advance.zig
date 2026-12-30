//! Tests: the editor places its cursor and finds the mouse's offset at the
//! font's own advance, which is not a whole number of pixels.

const std = @import("std");
const view_test = @import("view.zig");

const testing = std.testing;

test "editor: the cursor and the mouse at the font's exact advance" {
    var fx: view_test.Fixture = undefined;
    try fx.init(5);
    defer fx.deinit();
    // the carried code font at 12 points: 0.6 em of 16 pixels
    const advance = try fx.cache.columnSize(fx.code, 12, .{ .whole_pixel_advance = false });
    try testing.expect(advance != @round(advance));

    const start = fx.buf.lineStart(2);
    var xs: [6]f32 = undefined;
    for (&xs, 0..) |*x, k| {
        try fx.buf.setSelections(&.{.at(start + k)}, 0);
        _ = try fx.frame(true);
        const r = try fx.frame(true);
        x.* = (r.cursor_anchor orelse return error.TestExpectedAnchor).x;
    }
    for (xs, 0..) |x, k| try testing.expectApproxEqAbs(@as(f32, @floatFromInt(k)) * advance, x - xs[0], 1e-3);

    // the mouse a little either side of the middle of each letter
    const y = blk: {
        try fx.buf.setSelections(&.{.at(start)}, 0);
        const r = try fx.frame(true);
        break :blk (r.cursor_anchor orelse return error.TestExpectedAnchor).y - 3;
    };
    for (0..5) |k| {
        const mid = xs[0] + (@as(f32, @floatFromInt(k)) + 0.5) * advance;
        for ([_]f32{ -0.1, 0.1 }, [_]usize{ k, k + 1 }) |d, want| {
            try fx.h.moveMouse(mid + d * advance, y);
            _ = try fx.frame(true);
            const r = try fx.frame(true);
            const h = r.hover orelse return error.TestExpectedHover;
            try testing.expectEqual(start + want, h.off);
            try testing.expectApproxEqAbs(@as(f32, @floatFromInt(want)) * advance, try h.xOf(&fx.h.state, h.off) - h.row_x, 1e-3);
        }
    }
}
