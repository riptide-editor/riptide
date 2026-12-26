//! Tests: terminals in a keeper, through a window's connections to it.

const std = @import("std");
const rstd = @import("rstd");
const Client = @import("../Client.zig");
const Fixture = @import("Fixture.zig");
const Keeping = @import("../../../ide/terminal/Keeping.zig");
const place = @import("../place.zig");
const wire = @import("../wire.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Shown = Fixture.Shown;

/// Runs a program that waits for a key, says which it was, waits for a line, and ends with a code of its own.
const asks = "cmd.exe /d /v:on /c echo %RIPTIDE_KEEPER_TEST% %OF_THE_TAB%& choice /n /m first?& echo got-!errorlevel!& set /p y=second?& exit 3";

test "keepers: a terminal goes on without its window, and the next shows it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kept: Keeping.Has = .{};
    {
        var k = f.keepers();
        defer k.deinit();
        try testing.expectEqual(.kept, try k.keeping().use(arena, f.session, "C:\\project", &kept));
        try testing.expectEqual(0, kept.terminals.len);
        var t: Shown = undefined;
        try t.open(&k, 7, asks);
        defer t.close();
        // both environments, the window's and the tab's
        try t.waitFor("from the window too");
        try t.waitFor("first?");
        t.pty.resize(.{ .columns = 50, .rows = 8 });
        try testing.expectEqual(50, t.screen.columns);
        // a shell stays with the program in it
        try testing.expectEqualSlices(u64, &.{}, try endingOf(&k, arena, &.{7}));
        k.keeping().leave(&.{7}, &.{});
    }
    {
        var k = f.keepers();
        defer k.deinit();
        try testing.expectEqual(.kept, try k.keeping().use(arena, f.session, "C:\\project", &kept));
        try testing.expectEqual(1, kept.terminals.len);
        try testing.expectEqual(7, kept.terminals[0].keep.tab);
        try testing.expectEqualStrings("a profile", kept.terminals[0].keep.expr);
        try testing.expectEqualStrings(asks, kept.terminals[0].command);
        var t: Shown = undefined;
        try t.take(&k, kept.terminals[0].number, 9);
        defer t.close();
        try t.waitFor("first?");
        try testing.expectEqual(50, t.screen.columns);
        try t.pty.write("y");
        try t.waitFor("got-1");
        try t.pty.write("\r");
        try testing.expectEqual(3, try t.waitForEnd());
        // its end was seen
        try testing.expectEqualSlices(u64, &.{}, try k.keeping().staying(arena));
        k.keeping().leave(&.{9}, &.{});
    }
}

/// Those of `tabs` whose terminals do not stay.
fn endingOf(k: anytype, arena: std.mem.Allocator, tabs: []const u64) ![]const u64 {
    const staying = try k.keeping().staying(arena);
    var out: std.ArrayList(u64) = .empty;
    for (tabs) |t| if (std.mem.findScalar(u64, staying, t) == null) try out.append(arena, t);
    return out.items;
}

test "keepers: a shell at its prompt ends with the window, and one at work does not" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kept: Keeping.Has = .{};
    {
        var k = f.keepers();
        defer k.deinit();
        _ = try k.keeping().use(arena, f.session, "", &kept);
        var idle: Shown = undefined;
        try idle.open(&k, 1, "cmd.exe /d /q /k prompt READY$G");
        defer idle.close();
        var busy: Shown = undefined;
        try busy.open(&k, 2, "cmd.exe /d /q /k prompt READY$G");
        defer busy.close();
        try idle.waitFor("READY>");
        try busy.waitFor("READY>");
        // another program in it, which waits for a key itself
        try busy.pty.write("cmd /d /v:on /c set /p z=working?\r");
        try busy.waitFor("working?");
        for (0..200) |_| {
            if ((try endingOf(&k, arena, &.{ 1, 2 })).len == 1) break;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try testing.expectEqualSlices(u64, &.{1}, try endingOf(&k, arena, &.{ 1, 2 }));
        // though asked to end both, it looks again
        k.keeping().leave(&.{ 1, 2 }, &.{});
    }
    var k = f.keepers();
    defer k.deinit();
    _ = try k.keeping().use(arena, f.session, "", &kept);
    try testing.expectEqual(1, kept.terminals.len);
    try testing.expectEqual(2, kept.terminals[0].keep.tab);
    var t: Shown = undefined;
    try t.take(&k, kept.terminals[0].number, 2);
    try t.waitFor("working?");
    // its tab is closed: it ends, and the keeper with it
    t.close();
}

test "keepers: after a window that crashed all is there, and one window at a time" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kept: Keeping.Has = .{};
    var first = f.keepers();
    _ = try first.keeping().use(arena, f.session, "", &kept);
    var t: Shown = undefined;
    try t.open(&first, 3, "cmd.exe /d /q /k prompt READY$G");
    try t.waitFor("READY>");
    {
        var second = f.keepers();
        defer second.deinit();
        try testing.expectEqual(.in_use, try second.keeping().use(arena, f.session, "", &kept));
    }
    // the connection breaks, and nobody said that anything may end
    first.clients.items[0].c.cancel();
    first.clients.items[0].leaving = true;
    t.close();
    first.deinit();

    // any window can ask what there is, and end it
    const c = try Client.open(gpa, io, f.session, try place.connect(gpa, io, f.path), "9.9.9", Client.patience_ms);
    defer c.close();
    try testing.expectEqualStrings("1.2.3", c.version);
    var listed = try c.list(arena) orelse return error.TestUnexpectedResult;
    for (0..500) |_| {
        if (listed.len == 1) break;
        try io.sleep(.fromMilliseconds(5), .awake);
        listed = try c.list(arena) orelse return error.TestUnexpectedResult;
    }
    try testing.expectEqual(1, listed.len);
    try testing.expectEqualStrings("a profile", listed[0].title);
    try testing.expectEqualStrings("terminal", listed[0].kind);
    try testing.expect(try c.end(0));
    try testing.expectEqual(0, (try c.list(arena) orelse return error.TestUnexpectedResult).len);
}

test "keepers: a flood does not wait for a window, whose screen is right at its end" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var kept: Keeping.Has = .{};
    var k = f.keepers();
    defer k.deinit();
    _ = try k.keeping().use(arena, f.session, "", &kept);
    var t: Shown = undefined;
    try t.open(&k, 1, "cmd.exe /d /q /c for /L %i in (1,1,3000) do @echo line %i of many");
    defer t.close();
    try testing.expectEqual(0, try t.waitForEnd());
    try testing.expect(try t.has("line 3000 of many"));
    try testing.expect(try t.has("line 2950 of many"));
    try testing.expectEqual(100, t.screen.history.count);
}

test "keepers: a keeper that is gone is no keeper, and its file goes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try place.write(gpa, io, f.path, .{ .pipe = "riptide-keep-none", .pid = 4, .version = "1", .folder = "" });
    try testing.expect(f.there());
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var k = f.keepers();
    defer k.deinit();
    var kept: Keeping.Has = .{};
    try testing.expectEqual(.none, try k.keeping().use(arena_state.allocator(), f.session, "", &kept));
    try testing.expect(!f.there());
}

test "keepers: any window finds what is kept in any project, and ends it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const folder = std.Io.Dir.path.dirname(f.path) orelse return error.TestUnexpectedResult;
    // one that was killed is passed over, and its file goes
    const dead = try std.Io.Dir.path.join(arena, &.{ folder, "dead" ++ place.ending });
    try place.write(gpa, io, dead, .{ .pipe = "riptide-keep-none", .pid = 4, .version = "1", .folder = "" });
    var k = f.keepers();
    defer k.deinit();
    var kept: Keeping.Has = .{};
    _ = try k.keeping().use(arena, f.session, "C:\\project", &kept);
    var t: Shown = undefined;
    try t.open(&k, 1, "cmd.exe /d /q /k prompt READY$G");
    defer t.close();
    try t.waitFor("READY>");

    var other = f.keepers();
    defer other.deinit();
    const list = try other.keeping().everything(arena, folder);
    try testing.expectEqual(1, list.len);
    try testing.expect(list[0].answers);
    try testing.expectEqualStrings("C:\\project", list[0].root);
    try testing.expectEqualStrings(std.Io.Dir.path.basename(f.path), list[0].file);
    try testing.expectEqual(1, list[0].items.len);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, dead, .{}));
    // one that a window shows ends there
    try testing.expect(try other.keeping().end(folder, list[0].file, list[0].items[0].number));
    _ = try t.waitForEnd();
    // one that is gone needs no end
    try testing.expect(try other.keeping().end(folder, "none" ++ place.ending, 0));
}
