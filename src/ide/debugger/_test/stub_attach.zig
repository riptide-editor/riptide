//! Tests: Attach through a stub (#952): the stubs the targets name are in
//! the lister, one chosen asks for its secret and lists its processes, one
//! of those is attached to and let go, and nothing is asked while it runs.

const std = @import("std");
const build_options = @import("build_options");
const rstd = @import("rstd");
const riptide = @import("riptide");
const dbg_test = @import("debugger.zig");
const frame_test = @import("../../_test/frame.zig");
const popup = @import("../../popup.zig");
const attach = @import("../attach.zig");
const stub_attach = @import("../stub_attach.zig");
const stub_host = @import("../../../debug/engine/_test/stub_host.zig");
const waiter = @import("../../../debug/engine/_test/waiter.zig");
const Engine = @import("../Engine.zig");
const Settings = @import("../../../project/Settings.zig");

const testing = std.testing;
const Io = std.Io;
const Fixture = frame_test.Fixture;
const Item = @import("../../../ui/__root__.zig").commands.Item;
const Job = rstd.windows.job.Job;

fn asks(f: *Fixture) bool {
    return popup.open(&f.frame);
}

fn listed(f: *Fixture) bool {
    return std.mem.eql(u8, f.frame.lister.filter_tag, stub_attach.tag);
}

fn stopped(f: *Fixture) bool {
    const d = &f.frame.debugger;
    return !d.running and !d.attaching and d.stopped != null and d.stack.done and !d.place_pending;
}

fn running(f: *Fixture) bool {
    return f.frame.debugger.run_state;
}

fn ended(f: *Fixture) bool {
    return !f.frame.debugger.active() and !f.frame.debugger.detaching;
}

fn refused(f: *Fixture) bool {
    return std.mem.startsWith(u8, f.frame.status, "The processes there could not be listed: nothing listens at ");
}

fn find(items: []const Item, string: []const u8) ?Item {
    for (items) |x| if (std.mem.eql(u8, x.string, string)) return x;
    return null;
}

test "ide debugger: Attach lists a stub's processes and attaches to one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const job: Job = try .create();
    defer job.close();
    var dog: dbg_test.Watchdog = .{ .job = job };
    dog.thread = try std.Thread.spawn(.{}, dbg_test.Watchdog.watch, .{&dog});
    defer dog.end();
    const w: waiter.Waiter = try .start(testing.allocator, job);
    defer w.deinit();
    var woke: Io.Event = .unset;
    var stub: stub_host.Stub = undefined;
    try stub.start(tmp.dir, job.handle);
    var there = true;
    defer if (there) stub.stop();

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const fr = &f.frame;
    f.h.size = .{ .x = 900, .y = 700 };
    fr.io = io;
    fr.debugger.engine = try Engine.start(testing.allocator, io, .{
        .converter = &.{build_options.converter_exe},
        .rdis_dir = try a.print(".zig-cache/tmp/{s}/rdis", .{tmp.sub_path}),
        .job = job.handle,
        .launch_job = job.handle,
        .wake = dbg_test.wakeTest,
        .wake_ctx = &woke,
    });
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, waiter.exe, a);
    std.mem.replaceScalar(u8, exe, '\\', '/');
    try tmp.dir.writeFile(io, .{ .sub_path = Settings.file_name, .data = try a.print(
        \\target: {{ executable: "{s}", address: "{s}" }}
        \\target: {{ executable: "other.exe", address: "{s}" }}
        \\
    , .{ exe, stub.address, stub.address }) });
    try fr.queue.push("open_project", .{ .string = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) });
    try f.step();

    // one row for the two targets' stub, and the secret asked for it
    const rows = try attach.items(fr, a);
    try testing.expectEqualStrings(stub.address, rows[0].string);
    try testing.expect(find(rows[1..], stub.address) == null);
    try fr.queue.push("attach", .{ .string = rows[0].string });
    try dbg_test.stepUntil(&f, &woke, asks);
    try f.step();
    var buf: [riptide.debug.demon.link.handshake.Secret.text_size]u8 = undefined;
    try f.typeText(stub_host.secret.text(&buf));
    try f.popupKey(.@"return");
    try dbg_test.stepUntil(&f, &woke, listed);
    try testing.expect(fr.debugger.stubs.wanted == null and ended(&f));

    const it = find(try stub_attach.items(fr, a), try a.print("{d}@{s}", .{ w.pid, stub.address })) orelse return error.NotListed;
    try testing.expectEqualStrings(std.fs.path.basename(waiter.exe), it.name);
    try testing.expectEqualStrings("attach", it.command);
    fr.lister.open = false;
    try fr.queue.push("attach", .{ .string = it.string });
    try dbg_test.stepUntil(&f, &woke, stopped);
    try testing.expect(fr.debugger.stubs.wanted == null);
    try testing.expect(find(try stub_attach.items(fr, a), it.string) == null);
    const main = for (fr.debugger.stack.rows) |r| {
        if (std.mem.eql(u8, r.place.procedure, "main")) break r;
    } else return error.TestUnexpectedResult;
    try testing.expect(std.ascii.endsWithIgnoreCase(main.place.file, "waiter.c"));

    // not asked while it runs
    try fr.queue.push("run", .{});
    try dbg_test.stepUntil(&f, &woke, running);
    try fr.queue.push("attach", .{ .string = stub.address });
    try f.step();
    try testing.expect(std.mem.startsWith(u8, fr.status, "Halt the program first"));
    try testing.expect(running(&f));
    try fr.queue.push("detach", .{});
    try dbg_test.stepUntil(&f, &woke, ended);
    try testing.expectEqualStrings("Detached", fr.status);
    try testing.expectEqual(@as(u32, 21), try w.end());

    // and without the stub it is said
    const address = try a.dupe(u8, stub.address);
    stub.stop();
    there = false;
    try fr.queue.push("attach", .{ .string = address });
    try dbg_test.stepUntil(&f, &woke, refused);
    try testing.expect(fr.debugger.stubs.wanted == null);
}
