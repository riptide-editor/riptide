//! Tests: whether the code font's contextual alternates are drawn, read
//! from the user file, set in User Settings and written back.

const std = @import("std");
const frame_test = @import("frame.zig");
const font_settings = @import("../font_settings.zig");

const testing = std.testing;

fn readOn(text: []const u8) !bool {
    var s = try font_settings.read(testing.allocator, text);
    defer s.deinit();
    return s.contextual_alternates;
}

test "ide contextual alternates: read, written, and on by default" {
    const gpa = testing.allocator;
    try testing.expect(try readOn(""));
    try testing.expect(try readOn("contextual_alternates: maybe\n"));
    try testing.expect(!try readOn("contextual_alternates: false\n"));
    for ([_]bool{ true, false }) |on| {
        var s: font_settings.Settings = .{ .gpa = gpa, .contextual_alternates = on };
        defer s.deinit();
        const out = try s.write(gpa);
        defer gpa.free(out);
        try testing.expectEqual(on, std.mem.find(u8, out, "contextual_alternates") == null);
        try testing.expectEqual(on, try readOn(out));
    }
}

test "ide contextual alternates: turned off in User Settings" {
    var f: frame_test.Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.h.size = .{ .x = 1200, .y = 1100 };
    for (0..3) |_| try f.step();
    try f.frame.queue.push("edit_user_theme", .{});
    for (0..3) |_| try f.step();
    try testing.expect(f.frame.font_settings.contextual_alternates);
    try f.click(.left, "###contextual_alternates");
    try testing.expect(!f.frame.font_settings.contextual_alternates);
    const out = try f.frame.userText(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expect(!try readOn(out));
}
