//! Tests: what the user's fonts lack drawn with the fallback fonts, the
//! ones RIPTIDE carries read whole: their characters, emoji of several
//! characters in one glyph and in colors, and their licenses kept here.

const std = @import("std");
const carried = @import("carried_fonts");
const fonts = @import("../../ui/core/_test/fonts.zig");
const fallback_fonts = @import("../fallback_fonts.zig");
const icons = @import("../../ui/icons/__root__.zig");
const fnt = @import("rstd").rgl.font.cache;

const testing = std.testing;

test "fallback fonts: the carried fonts' licenses are those in licenses/, with line feeds alone" {
    for (carried.licenses) |l| {
        const lf = try std.mem.replaceOwned(u8, testing.allocator, l[0], "\r\n", "\n");
        defer testing.allocator.free(lf);
        try testing.expectEqualStrings(lf, l[1]);
    }
}

test "fallback fonts: the icons of Nerd Fonts in the interface's font, which lacks them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache: fnt.Cache = .init(testing.allocator);
    defer cache.deinit();
    const main = try fonts.open(&cache, fonts.main);
    try cache.setFallbacks((try fallback_fonts.open(arena.allocator(), &cache, testing.io, "", &.{})).tags);
    const missing = (try cache.runFromString(main, 11, 0, 0, .{}, "\u{10FFFD}")).pieces[0];
    // Powerline, Font Awesome, Material Design, Seti, Codicons
    for ([_][]const u8{ "\u{E0B0}", "\u{F015}", "\u{F0001}", "\u{E5FA}", "\u{EA60}" }) |s| {
        const run = try cache.runFromString(main, 11, 0, 0, .{}, s);
        try testing.expectEqual(1, run.pieces.len);
        const p = run.pieces[0];
        try testing.expect(p.texture != null and !p.colored);
        try testing.expect(p.advance != missing.advance or !std.meta.eql(p.subrect, missing.subrect));
    }
}

test "fallback fonts: ideographs, kana and Hangul, and emoji in colors, each one glyph" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache: fnt.Cache = .init(testing.allocator);
    defer cache.deinit();
    const code = try fonts.open(&cache, fonts.code);
    const opened = try fallback_fonts.open(arena.allocator(), &cache, testing.io, "", &.{});
    try testing.expectEqual(3, opened.tags.len);
    try testing.expect(opened.failed == null);
    try cache.setFallbacks(opened.tags);
    const missing = (try cache.runFromString(code, 11, 0, 0, .{}, "\u{10FFFD}")).pieces[0];
    for ([_][]const u8{ "\u{4E00}", "\u{3042}", "\u{30AB}", "\u{D55C}", "\u{FF21}" }) |s| {
        const run = try cache.runFromString(code, 11, 0, 0, .{}, s);
        try testing.expectEqual(1, run.pieces.len);
        try testing.expect(!run.pieces[0].colored and run.pieces[0].texture != null);
        try testing.expect(run.dim.x > missing.advance);
    }
    // a face, a heart by its selector, a flag, a skin tone, a family, a
    // keycap, the rainbow flag, England's flag of tags
    for ([_][]const u8{
        "\u{1F600}",
        "\u{2764}\u{FE0F}",
        "\u{1F1EF}\u{1F1F5}",
        "\u{1F44D}\u{1F3FD}",
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}",
        "1\u{FE0F}\u{20E3}",
        "\u{1F3F3}\u{FE0F}\u{200D}\u{1F308}",
        "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
    }) |s| {
        for ([_]fnt.RasterFlags{ .{}, .{ .hinted = true, .max_advance = 16 } }) |flags| {
            const run = try cache.runFromString(code, 11, 0, 0, flags, s);
            try testing.expectEqual(1, run.pieces.len);
            try testing.expect(run.pieces[0].colored);
            if (flags.max_advance > 0) try testing.expect(run.dim.x <= 16);
        }
    }
}

test "fallback fonts: Symbols Nerd Font first, then the setting's, then the packages', then the other carried" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "a.ttf", "b.ttf", "c.ttf" }) |f| try tmp.dir.writeFile(testing.io, .{ .sub_path = f, .data = icons.font_data });
    const at = try a.print(".zig-cache/tmp/{s}/", .{tmp.sub_path});
    var cache: fnt.Cache = .init(testing.allocator);
    defer cache.deinit();
    const installed = [_]fallback_fonts.FontFile{ .{ .name = "font-a", .path = try a.print("{s}a.ttf", .{at}) }, .{ .name = "font-b", .path = try a.print("{s}b.ttf", .{at}) } };
    // a file, a font that is not there, and a package taken out of its order
    const opened = try fallback_fonts.open(a, &cache, testing.io, try a.print("{s}c.ttf; no such font.ttf ;font-b;", .{at}), &installed);
    try testing.expectEqualStrings("no such font.ttf", opened.failed orelse return error.TestUnexpectedResult);
    try testing.expectEqual(6, opened.tags.len);
    for ([_][]const u8{ "", "c.ttf", "b.ttf", "a.ttf", "", "" }, opened.tags) |want, tag| {
        try testing.expectEqualStrings(want, std.Io.Dir.path.basename(cache.pathFromTag(tag)));
    }
}

test "fallback fonts: a character that is text is drawn by an outline, the system's, not in colors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var cache: fnt.Cache = .init(testing.allocator);
    defer cache.deinit();
    const code = try fonts.open(&cache, fonts.code);
    cache.useSystemFallback(testing.io) catch return error.SkipZigTest;
    try cache.setFallbacks((try fallback_fonts.open(arena.allocator(), &cache, testing.io, "", &.{})).tags);
    for ([_][]const u8{ "\u{2714}", "\u{2764}", "\u{26A0}", "\u{2764}\u{FE0E}" }) |s| {
        const p = (try cache.runFromString(code, 11, 0, 0, .{}, s)).pieces[0];
        try testing.expect(!p.colored and p.texture != null);
    }
    // an emoji unless a selector says otherwise
    try testing.expect((try cache.runFromString(code, 11, 0, 0, .{}, "\u{2705}")).pieces[0].colored);
}
