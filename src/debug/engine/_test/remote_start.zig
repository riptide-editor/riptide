//! A gdb target's `start` command (#919): waited for until its server
//! listens, ended with the target, and given up where it ends by itself or
//! the user stops it. Programs of the tests' stand for QEMU, and
//! `guest.zig` listens in their place.

const std = @import("std");
const build_options = @import("build_options");
const engine = @import("../__root__.zig");
const harness = @import("harness.zig");
const Guest = @import("guest.zig").Guest;
const Waiter = @import("waiter.zig").Waiter;

const testing = std.testing;
const Harness = harness.Harness;

const elf = build_options.guest_elf;

/// A port of this machine nothing listens at.
pub fn freePort(io: std.Io) !u16 {
    var l = try (try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
    defer l.deinit(io);
    return l.socket.address.getPort();
}

/// The waiter that runs in `job`, once it does.
pub fn waiterIn(gpa: std.mem.Allocator, job: anytype) !Waiter {
    for (0..1000) |_| {
        const ids = try job.processIds(gpa);
        defer gpa.free(ids);
        for (ids) |id| return Waiter.open(id) catch continue;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.NoWaiter;
}

fn connect(h: *Harness, port: u16, exe: []const u8) !engine.MsgId {
    const command = try h.arena().dupe(u8, try h.arena().print("\"{s}\"", .{exe}));
    std.mem.replaceScalar(u8, command, '/', '\\');
    return h.push(.{ .kind = .connect, .gdb = try h.arena().print("127.0.0.1:{d}", .{port}), .cmd_line = &.{elf}, .start = command, .no_window = true, .capture_output = true, .job = h.job.handle });
}

test "engine remote: a start command's server is waited for, and it ends with the target" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const port = try freePort(testing.io);
    _ = try connect(&h, port, build_options.waiter_exe);
    const run = try h.push(.{ .kind = .run, .run_flags = .{ .stop_on_entry_point = true } });
    const waiter = try waiterIn(testing.allocator, h.job);
    defer waiter.deinit();
    const guest = try Guest.start(testing.allocator, testing.io, elf, 0, port);
    const stop = h.waitStopped(run) catch |err| {
        _ = guest.finish() catch {};
        return err;
    };
    try testing.expectEqual(engine.EventCause.entry_point, stop.cause);
    try testing.expect(!waiter.ended(0));
    _ = try h.waitStopped(try h.push(.{ .kind = .kill_all }));
    try testing.expect(waiter.ended(harness.deadline_ms));
    try testing.expectEqual(.killed, try guest.finish());
}

test "engine remote: a start command let go with its target runs on" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const port = try freePort(testing.io);
    _ = try connect(&h, port, build_options.waiter_exe);
    const run = try h.push(.{ .kind = .run, .run_flags = .{ .stop_on_entry_point = true } });
    const waiter = try waiterIn(testing.allocator, h.job);
    defer waiter.deinit();
    const guest = try Guest.start(testing.allocator, testing.io, elf, 0, port);
    const stop = h.waitStopped(run) catch |err| {
        _ = guest.finish() catch {};
        return err;
    };
    _ = try h.waitStopped(try h.push(.{ .kind = .detach, .entity = stop.parent }));
    try testing.expectEqual(.detached, try guest.finish());
    try testing.expect(!waiter.ended(200));
    try testing.expectEqual(21, try waiter.end());
}

test "engine remote: a start command that ends, or is stopped, connects to nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const port = try freePort(testing.io);
    const gone = try h.waitKind(try connect(&h, port, build_options.interleaved_exe), .@"error");
    try testing.expect(std.mem.endsWith(u8, gone.string, ": the start command ended with code 13 before anything listened there"));
    try testing.expect(h.countSeen(.output) != 0);
    const none = try h.waitKind(try connect(&h, port, "no-such-program.exe"), .@"error");
    try testing.expect(std.mem.endsWith(u8, none.string, ": Windows could not run the start command"));

    // Halt, then Kill All, which waits in the queue
    for ([_]bool{ true, false }) |halts| {
        const id = try connect(&h, port, build_options.waiter_exe);
        const waiter = try waiterIn(testing.allocator, h.job);
        defer waiter.deinit();
        if (halts) h.ctrl.halt() else _ = try h.push(.{ .kind = .kill_all });
        const e = try h.waitKind(id, .@"error");
        try testing.expect(std.mem.endsWith(u8, e.string, ": it was stopped before anything listened there"));
        try testing.expect(waiter.ended(harness.deadline_ms));
    }
}
