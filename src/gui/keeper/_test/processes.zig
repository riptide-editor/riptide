//! Tests: processes without a terminal in a keeper, through a window's
//! connection to it, and a build and an agent of an interface over a close.

const std = @import("std");
const build_options = @import("build_options");
const Fixture = @import("Fixture.zig");
const Keeper = @import("../Keeper.zig");
const Keepers = @import("../Keepers.zig");
const Keeping = @import("../../../ide/terminal/Keeping.zig");
const KeptTerminals = @import("../../../ide/KeptTerminals.zig");
const Process = @import("../../../project/Process.zig");
const Rig = @import("../../../ide/session/_test/Rig.zig");
const Session = @import("../../../ide/session/Session.zig");
const place = @import("../place.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

fn runner(k: *Keepers) Process.Runner {
    return .{ .ctx = k, .begin = begin };
}

fn begin(ctx: ?*anyopaque, p: *Process) bool {
    const k: *Keepers = @ptrCast(@alignCast(ctx orelse return false));
    if (k.beginProcess(p)) return true;
    p.begin() catch return false;
    return true;
}

/// Reads until `out` has `want`, or the end where that is null.
fn read(p: *Process, out: *std.ArrayList(u8), want: ?[]const u8) !?Process.End {
    for (0..6000) |_| {
        const end = try p.take(gpa, out);
        if (want) |w| {
            if (std.mem.find(u8, out.items, w) != null) return end;
        } else if (end) |e| return e;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    std.debug.print("it wrote: {s}\n", .{out.items});
    return error.TestTimedOut;
}

const line = [_][]const u8{ "cmd.exe", "/d", "/v:on", "/c", "echo one& set /p x=& echo got !x!& echo bad 1>&2" };
const options: Process.Options = .{ .input = true, .split_errors = true, .keep = .{ .kind = "build", .title = "A build", .state = "build" } };

test "keepers: a process goes on without its window, and the next reads on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var has: Keeping.Has = .{};
    var taken: u64 = 0;
    {
        var k = f.keepers();
        defer k.deinit();
        try testing.expectEqual(.kept, try k.keeping().use(arena, f.session, "C:\\project", &has));
        var o = options;
        o.runner = runner(&k);
        const p = try Process.start(gpa, io, &line, o);
        try testing.expect(p.number != 0);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        _ = try read(p, &out, "one");
        taken = p.taken;
        // what is on its way to it arrives
        try p.write("a word\r\n");
        k.keeping().leave(&.{}, &.{.{ .keeper = p.keeper, .text = "the note", .processes = &.{p} }});
    }
    {
        var k = f.keepers();
        defer k.deinit();
        try testing.expectEqual(.kept, try k.keeping().use(arena, f.session, "C:\\project", &has));
        try testing.expectEqualStrings("the note", has.note);
        try testing.expectEqual(1, has.processes.len);
        const x = has.processes[0];
        try testing.expectEqualStrings("build", x.kind);
        try testing.expectEqualStrings(line[4], x.argv[4]);
        const p = k.keeping().takeProcess(gpa, x.number, taken, 0, null) orelse return error.TestUnexpectedResult;
        defer p.finish();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const end = try read(p, &out, null) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Process.End{ .exited = 0 }, end);
        try testing.expect(std.mem.find(u8, out.items, "got a word") != null);
        try testing.expect(std.mem.find(u8, out.items, "one") == null);
        var errors: std.ArrayList(u8) = .empty;
        defer errors.deinit(gpa);
        try p.takeErrors(gpa, &errors);
        try testing.expectEqualStrings("bad", std.mem.trim(u8, errors.items, " \r\n"));
    }
    // with nothing left, the keeper has ended (`deinit` waits for it)
}

test "keepers: a process is stopped, and one whose window crashed is read from its beginning" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var has: Keeping.Has = .{};
    {
        var k = f.keepers();
        _ = try k.keeping().use(arena, f.session, "", &has);
        var o = options;
        o.runner = runner(&k);
        const stopped = try Process.start(gpa, io, &line, o);
        stopped.stop();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try testing.expectEqual(Process.End.stopped, (try read(stopped, &out, null)).?);
        stopped.finish();
        const p = try Process.start(gpa, io, &line, o);
        _ = try read(p, &out, "one");
        // as in a crash, nobody says anything to the keeper
        k.clients.items[0].c.cancel();
        while (!k.clients.items[0].gone.load(.acquire)) try io.sleep(.fromMilliseconds(5), .awake);
        p.finish();
        k.deinit();
    }
    var k = f.keepers();
    defer k.deinit();
    for (0..1000) |_| {
        // the keeper sees the end of the connection a moment later
        if (try k.keeping().use(arena, f.session, "", &has) != .in_use) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(1, has.processes.len);
    try testing.expectEqualStrings("", has.note);
    const p = k.keeping().takeProcess(gpa, has.processes[0].number, 0, 0, null) orelse return error.TestUnexpectedResult;
    defer p.finish();
    try p.write("x\r\n");
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try testing.expectEqual(Process.End{ .exited = 0 }, (try read(p, &out, null)).?);
    try testing.expect(std.mem.startsWith(u8, out.items, "one"));
}

/// A keeper on a thread, of the session of the project `p` of a `Rig`.
const Kept = struct {
    path: []const u8,
    thread: std.Thread,

    fn start(r: *Rig) !Kept {
        const path = try place.pathOf(r.arena.allocator(), try r.filePath("p"));
        try std.Io.Dir.cwd().createDirPath(io, r.sessions);
        const thread = try std.Thread.spawn(.{}, run, .{path});
        for (0..1000) |_| {
            if (std.Io.Dir.cwd().access(io, path, .{})) return .{ .path = path, .thread = thread } else |_| {}
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimedOut;
    }

    fn run(path: []const u8) void {
        _ = Keeper.run(gpa, io, path, "C:\\project", "1.2.3") catch |err| std.debug.panic("the keeper failed: {t}", .{err});
    }
};

/// The window closes, as `Interface` has it.
fn close(f: *Rig.Fixture) !void {
    try KeptTerminals.closing(&f.frame);
    try KeptTerminals.leave(&f.frame, try Session.keep(&f.frame));
    f.deinit();
}

fn until(f: *Rig.Fixture, comptime cond: fn (*Rig.Fixture) bool) !void {
    for (0..3000) |_| {
        try f.step();
        if (cond(f)) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TestTimedOut;
}

fn hasOne(f: *Rig.Fixture) bool {
    const p = if (f.frame.projects.current) |*p| p else return false;
    return std.mem.find(u8, p.build.output.items, "one") != null;
}

fn built(f: *Rig.Fixture) bool {
    const p = if (f.frame.projects.current) |*p| p else return false;
    return p.build.end != null;
}

fn ready(f: *Rig.Fixture) bool {
    const c = connection(f) orelse return false;
    return c.state == .ready and !c.session.running;
}

fn asking(f: *Rig.Fixture) bool {
    const c = connection(f) orelse return false;
    return c.session.asked.items.len != 0;
}

const Connection = @import("../../../ide/agents/acp/Connection.zig");

fn connection(f: *Rig.Fixture) ?*Connection {
    const a = &f.frame.acp;
    return if (a.tabs.items.len == 0) null else a.tabs.items[0].conn;
}

test "keepers: a build and an agent in the middle of a turn go on over a close" {
    var r: Rig = undefined;
    try r.init(io);
    defer r.deinit();
    const arena = r.arena.allocator();
    var environ = try testing.environ.createMap(gpa);
    defer environ.deinit();
    const keeper: Kept = try .start(&r);
    defer keeper.thread.join();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const agent = try std.Io.Dir.path.resolveAlloc(arena, &.{ cwd, build_options.fake_acp_exe });
    var tab: u64 = 0;
    {
        var k: Keepers = .init(gpa, io, &environ, .{ .version = "1.2.3" });
        defer k.deinit();
        r.link = k.keeping();
        r.runner = runner(&k);
        var f: Rig.Fixture = undefined;
        try r.openUser(&f, "p", "keep_running: 1\n");
        {
            errdefer f.deinit();
            const p = if (f.frame.projects.current) |*p| p else return error.TestUnexpectedResult;
            var o = f.frame.projects.process_options;
            o.keep = options.keep;
            o.input = true;
            p.build.clear();
            p.build.kind = .run;
            p.build.process = try .start(gpa, io, &line, o);
            try until(&f, hasOne);
            try f.frame.acp.profiles.own.append(gpa, .{ .name = try gpa.dupe(u8, "Fake"), .command = try gpa.dupe(u8, agent) });
            try f.frame.queue.push("new_agent_session", .{});
            try until(&f, ready);
            const c = connection(&f) orelse return error.TestUnexpectedResult;
            try testing.expect(c.process.number != 0);
            try testing.expect(try c.prompt("wait"));
            try until(&f, asking);
            tab = f.frame.acp.tabs.items[0].tab;
        }
        try close(&f);
    }
    var k: Keepers = .init(gpa, io, &environ, .{ .version = "1.2.3" });
    defer k.deinit();
    r.link = k.keeping();
    r.runner = runner(&k);
    var f: Rig.Fixture = undefined;
    try r.openUser(&f, "p", "keep_running: 1\n");
    {
        errdefer f.deinit();
        const p = if (f.frame.projects.current) |*p| p else return error.TestUnexpectedResult;
        try testing.expect(p.build.running());
        try testing.expect(hasOne(&f));
        try (p.build.process orelse return error.TestUnexpectedResult).write("more\r\n");
        try until(&f, built);
        try testing.expect(std.mem.find(u8, p.build.output.items, "got more") != null);
        try testing.expectEqual(1, std.mem.count(u8, p.build.output.items, "one"));
        // the agent still asks, in its tab, and hears that the turn is canceled
        const c = connection(&f) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(tab, f.frame.acp.tabs.items[0].tab);
        try testing.expect(asking(&f));
        try c.cancel();
        try until(&f, ready);
        try testing.expect(try c.prompt("servers"));
        try until(&f, ready);
    }
    // its tab is closed with the window's setting off: all ends
    try KeptTerminals.turn(&f.frame, false);
    try close(&f);
}
