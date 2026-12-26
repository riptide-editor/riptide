//! Elements in blocks and single bits (#908), in made-up memory: two blocks
//! of three numbers behind pointers to them, and words of bits.

const std = @import("std");
const bins = @import("rstd_test_bins");
const eval = @import("../__root__.zig");
const Fixture = @import("fixture.zig").Fixture;
const Process = @import("process.zig").Process;
const s = @import("stopped.zig");

const at: u64 = 0x600000;

fn expectValue(f: *Fixture, text: []const u8, want: []const u8) !void {
    const e = try eval.bundles.evalFromString(&f.c, text);
    try std.testing.expectEqualStrings(want, try eval.viz.string_iter.valueStringFromEval(&f.c, f.a(), &.{}, e, 1024));
}

test "lens_blocks: elements behind an array of pointers, and bits" {
    var f: Fixture = undefined;
    try f.init(bins.prog_c_pdb, bins.prog_c_image, s.module_base);
    defer f.deinit();
    var p: Process = .{};
    try s.stopInScale(&f, &p, .{});
    // the pointers, then the blocks
    try p.poke(f.a(), at, std.mem.sliceAsBytes(&[_]u64{ at + 32, at + 64, 0, 0 }));
    try p.poke(f.a(), at + 32, std.mem.sliceAsBytes(&[_]u32{ 0, 1, 2, 9, 9, 9, 9, 9, 3, 4, 5 }));
    try expectValue(&f, "blocks((uint32 **)0x600000, 3, 1, 4)", "[1, 2, 3, 4]");
    try expectValue(&f, "blocks((uint32 **)0x600000, 3, 0, 0)", "[]");
    try expectValue(&f, "blocks((uint32 **)0x600000, 3, 1, 4)[2]", "3");
    // no fifth, and nothing behind the third pointer
    try expectValue(&f, "blocks((uint32 **)0x600000, 3, 1, 4)[4]", "");
    try p.poke(f.a(), at + 128, std.mem.sliceAsBytes(&[_]u32{ 0x8000_0005, 1 }));
    try expectValue(&f, "bits((uint32 *)0x600080, 0, 4)", "[true, false, true, false]");
    try expectValue(&f, "bits((uint32 *)0x600080, 31, 3)", "[true, true, false]");
}
