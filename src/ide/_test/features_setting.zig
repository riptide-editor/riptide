//! Tests: the OpenType features of code text, read from the user file with
//! contextual alternates, set in User Settings and given to the font cache.

const std = @import("std");
const frame_test = @import("frame.zig");
const font_settings = @import("../font_settings.zig");

const testing = std.testing;

fn expectTags(want: []const []const u8, got: []const [4]u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, &g);
}

test "ide font features: after contextual alternates, which an entry for calt overrides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { text: []const u8, want: []const []const u8, skipped: ?[]const u8 = null }{
        .{ .text = "", .want = &.{"calt"} },
        .{ .text = "font_features: \"ss01, cv02 off, zero\"\n", .want = &.{ "calt", "ss01", "zero" } },
        .{ .text = "font_features: \"calt off, ss02\"\n", .want = &.{"ss02"} },
        .{ .text = "contextual_alternates: 0\n", .want = &.{} },
        .{ .text = "contextual_alternates: 0\nfont_features: calt\n", .want = &.{"calt"} },
        .{ .text = "font_features: \"ss01, ligatures, cv01 2\"\n", .want = &.{ "calt", "ss01" }, .skipped = "ligatures" },
    };
    for (cases) |c| {
        var s = try font_settings.read(testing.allocator, c.text);
        defer s.deinit();
        const f = try s.codeFeatures(a);
        try expectTags(c.want, f.tags);
        if (c.skipped) |want| try testing.expectEqualStrings(want, f.skipped orelse return error.TestUnexpectedResult) else try testing.expect(f.skipped == null);
        const out = try s.write(testing.allocator);
        defer testing.allocator.free(out);
        var again = try font_settings.read(testing.allocator, out);
        defer again.deinit();
        try testing.expectEqualStrings(s.font_features, again.font_features);
    }
}

test "ide font features: set in User Settings, drawn by the cache, a bad entry in the status bar" {
    var f: frame_test.Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.frame.io = testing.io;
    f.h.size = .{ .x = 1200, .y = 1100 };
    for (0..3) |_| try f.step();
    try f.frame.queue.push("edit_user_theme", .{});
    for (0..3) |_| try f.step();
    try testing.expect(f.frame.fonts.code_features);
    // a double click edits the field, and Return sets it
    const p = try f.center("###font_features");
    try f.h.moveMouse(p.x, p.y);
    try f.step();
    for (0..2) |_| {
        try f.h.press(.left);
        try f.h.release(.left);
    }
    for (0..2) |_| try f.step();
    try f.typeText("ss01, cv02 off, bad");
    try f.key(.@"return", 0);
    try testing.expectEqualStrings("ss01, cv02 off, bad", f.frame.font_settings.font_features);
    try expectTags(&.{ "calt", "ss01" }, f.cache.features());
    try testing.expectEqualStrings("The font feature \"bad\" could not be read", f.frame.status);
    try testing.expect(f.frame.fonts.code_features);
    // contextual alternates off as well leaves ss01
    try f.click(.left, "###contextual_alternates");
    try f.step();
    try expectTags(&.{"ss01"}, f.cache.features());
    const out = try f.frame.userText(testing.allocator);
    defer testing.allocator.free(out);
    var s = try font_settings.read(testing.allocator, out);
    defer s.deinit();
    try testing.expectEqualStrings("ss01, cv02 off, bad", s.font_features);
    try testing.expect(!s.contextual_alternates);
}

test "ide font features: none left, code text is drawn by the font's own glyphs" {
    var f: frame_test.Fixture = undefined;
    try f.initUser(testing.allocator, "contextual_alternates: 0\n");
    defer f.deinit();
    f.frame.io = testing.io;
    f.frame.fonts_changed = true;
    try f.step();
    try testing.expect(!f.frame.fonts.code_features);
    try testing.expectEqual(0, f.cache.features().len);
}
