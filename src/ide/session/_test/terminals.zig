//! Tests: the terminals over a restart (`KeptTerminals`), with a keeper
//! and terminals of the tests' own: an ended shell's text and folder come back in its
//! tab, and what a keeper has is shown in its tab, or in a new one.

const std = @import("std");
const vt = @import("rstd").vt;
const Rig = @import("Rig.zig");
const Fake = @import("../../_test/fake_pty.zig").Fake;
const Keeping = @import("../../terminal/Keeping.zig");
const KeptTerminals = @import("../../KeptTerminals.zig");
const Pty = @import("../../terminal/Pty.zig");
const Session = @import("../Session.zig");
const terminal_view = @import("../../terminal_view.zig");
const view_tabs = @import("../../view_tabs.zig");
const Process = @import("../../../project/Process.zig");
const Wake = Process.Wake;

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Fixture = Rig.Fixture;

const user = "keep_running: 1\n";

/// A keeper that has `list`, and keeps the terminals of `stays`.
const FakeKeeper = struct {
    fake: *Fake,
    list: []const Keeping.Kept = &.{},
    stays: []const u64 = &.{},
    used: usize = 0,
    stopped: usize = 0,
    took: [4]u64 = @splat(0),
    left: ?usize = null,

    const vtable: Keeping.VTable = .{ .use = use, .stop = stop, .take = take, .take_process = takeProcess, .drop = drop, .staying = staying, .leave = leave, .trouble = trouble };

    fn link(self: *FakeKeeper) Keeping {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn of(ctx: *anyopaque) *FakeKeeper {
        return @ptrCast(@alignCast(ctx));
    }

    fn use(ctx: *anyopaque, _: Allocator, _: []const u8, _: []const u8, out: *Keeping.Has) Keeping.Found {
        const self = of(ctx);
        self.used += 1;
        out.* = .{ .terminals = self.list };
        return if (self.list.len == 0) .none else .kept;
    }

    fn stop(ctx: *anyopaque) void {
        of(ctx).stopped += 1;
    }

    fn take(ctx: *anyopaque, gpa: Allocator, number: u32, tab: u64, screen: *vt.Screen, wake: ?Wake) Pty.Started {
        const self = of(ctx);
        self.took[number] = tab;
        return Fake.start(self.fake, gpa, "", "", &.{}, .{ .size = .{ .columns = 80, .rows = 24 }, .host = .server, .screen = screen }, wake);
    }

    fn takeProcess(_: *anyopaque, _: Allocator, _: u32, _: u64, _: u64, _: ?Wake) ?*Process {
        return null;
    }

    fn drop(_: *anyopaque, _: u32) void {}

    fn staying(ctx: *anyopaque, _: Allocator, out: *[]const u64) bool {
        out.* = of(ctx).stays;
        return true;
    }

    fn leave(ctx: *anyopaque, tabs: []const u64, _: []const Keeping.Note) void {
        of(ctx).left = tabs.len;
    }

    fn trouble(_: *anyopaque) []const u8 {
        return "";
    }
};

/// The window closes, as `Interface` has it.
fn close(f: *Fixture) !void {
    try KeptTerminals.closing(&f.frame);
    try KeptTerminals.leave(&f.frame, try Session.keep(&f.frame));
    f.deinit();
}

fn holds(s: *vt.Screen, text: []const u8) !bool {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try vt.replay.remains(s, 1000, &w.writer);
    return std.mem.find(u8, w.written(), text) != null;
}

test "ide kept terminals: an ended shell's folder and text come back in its tab" {
    var r: Rig = undefined;
    try r.init(testing.io);
    defer r.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var k: FakeKeeper = .{ .fake = &fake };
    r.starter = .{ .ctx = &fake, .start = Fake.start };
    r.link = k.link();
    var f: Fixture = undefined;
    try r.openUser(&f, "p", user);
    {
        errdefer f.deinit();
        _ = try view_tabs.show(&f.frame, terminal_view.name);
        for (0..3) |_| try f.step();
        try testing.expectEqual(@as(usize, 1), fake.starts);
        const q = try r.path("q");
        const named = try r.arena.allocator().print("\x1b]7;{s}\x07built it\r\n", .{q});
        fake.draw(named);
        try f.step();
    }
    try close(&f);
    try testing.expectEqual(@as(?usize, 1), k.left);

    try r.openUser(&f, null, user);
    {
        errdefer f.deinit();
        for (0..3) |_| try f.step();
        try testing.expectEqual(@as(usize, 2), fake.starts);
        try testing.expectEqualStrings(try r.path("q"), fake.cwd);
        try testing.expect(try holds(f.frame.terminals.list.items[0].screen, "built it"));
        try testing.expectEqual(@as(usize, 0), f.frame.kept_terminals.old.items.len);
    }
    try close(&f);
}

test "ide kept terminals: what a keeper has is shown in its tab, or in a new one" {
    var r: Rig = undefined;
    try r.init(testing.io);
    defer r.deinit();
    var fake: Fake = .{};
    defer fake.deinit();
    var other: Fake = .{};
    defer other.deinit();
    var k: FakeKeeper = .{ .fake = &other };
    r.starter = .{ .ctx = &fake, .start = Fake.start };
    r.link = k.link();
    var f: Fixture = undefined;
    try r.openUser(&f, "p", user);
    const tab: u64 = tab: {
        errdefer f.deinit();
        const t = try view_tabs.show(&f.frame, terminal_view.name);
        for (0..3) |_| try f.step();
        break :tab t.id;
    };
    k.stays = &.{tab};
    try close(&f);
    // nothing ends
    try testing.expectEqual(@as(?usize, 0), k.left);

    k.list = &.{
        .{ .number = 1, .keep = .{ .tab = tab, .title = "one" }, .command = "cmd.exe" },
        .{ .number = 2, .keep = .{ .tab = tab + 1000, .title = "two" }, .command = "cmd.exe" },
    };
    const starts = fake.starts;
    try r.openUser(&f, null, user);
    errdefer f.deinit();
    for (0..3) |_| try f.step();
    try testing.expectEqual(tab, k.took[1]);
    try testing.expect(k.took[2] != 0 and k.took[2] != tab);
    try testing.expectEqual(starts, fake.starts);
    try testing.expectEqual(@as(usize, 2), f.frame.terminals.list.items.len);
    // turned off, nothing more is kept, and all end with their tabs
    k.list = &.{};
    k.left = null;
    try KeptTerminals.turn(&f.frame, false);
    try testing.expect(k.stopped != 0);
    try close(&f);
    try testing.expectEqual(@as(?usize, null), k.left);
}

test "ide kept terminals: the setting, off by default" {
    const gpa = testing.allocator;
    inline for (.{ .{ "", false, "" }, .{ "keep_running: 1\n", true, "keep_running: 1\n" }, .{ "keep_running: true\n", true, "keep_running: 1\n" }, .{ "keep_running: 0\n", false, "" } }) |c| {
        var k: KeptTerminals = try .init(gpa, c[0]);
        defer k.deinit();
        try testing.expectEqual(c[1], k.on);
        const text = try k.write(gpa);
        defer gpa.free(text);
        try testing.expectEqualStrings(c[2], text);
    }
}
