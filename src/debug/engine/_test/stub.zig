//! The engine through a stub (#766) in this process, reached over
//! 127.0.0.1, on the programs `zig build test` builds.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const build_options = @import("build_options");
const engine = @import("../__root__.zig");
const harness = @import("harness.zig");
const waiter = @import("waiter.zig");
const stub_host = @import("stub_host.zig");
const path_maps = @import("../../../project/path_maps.zig");

const testing = std.testing;
const Io = std.Io;
const Harness = harness.Harness;
const Event = engine.Event;
const markedLine = harness.markedLine;
const c_program = harness.c_program;

const secret = stub_host.secret;
const Stub = stub_host.Stub;

fn launch(h: *Harness, s: *const Stub, exe: []const u8) !void {
    _ = try h.push(.{ .kind = .launch, .cmd_line = &.{exe}, .no_window = true, .stub = s.address, .stub_secret = secret });
}

/// Waits until the run of message `id` is under way.
fn isRunning(h: *Harness, id: engine.MsgId) !void {
    while (true) {
        for (h.seen.items) |e| if (e.kind == .started and e.msg_id == id) return;
        if (h.timed_out.load(.acquire)) return error.Timeout;
        for (try h.ctrl.waitEvents(h.arena(), std.time.ns_per_s)) |e| try h.seen.append(h.arena(), e);
    }
}

fn seenError(h: *Harness) ?Event {
    for (h.seen.items) |e| if (e.kind == .@"error") return e;
    return null;
}

test "stub: a program there is launched, stopped, stepped, read, changed and run to its end" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    // elsewhere than its build, as on another machine
    try Io.Dir.cwd().copyFile(c_program.exe, h.tmp.dir, "there.exe", testing.io, .{});
    const there = try h.absolute(try h.arena().print(".zig-cache/tmp/{s}/there.exe", .{h.tmp.sub_path}));
    _ = try h.push(.{ .kind = .launch, .cmd_line = &.{there}, .no_window = true, .stub = s.address, .stub_secret = secret, .local_images = &.{try h.absolute(c_program.exe)} });
    const src = try h.absolute(c_program.src);
    const stop = try h.run(&.{.{ .file_path = src, .line = try markedLine(src, "inner_body"), .id = 1 }});
    try testing.expectEqual(engine.EventCause.user_breakpoint, stop.cause);
    try testing.expect(engine.isStub(stop.parent) and engine.isStub(stop.entity));
    const at = try h.lineOf(stop.parent, stop.rip_vaddr);
    try testing.expectEqual(try markedLine(src, "inner_body"), at.line);
    try testing.expectEqualStrings("deb_inner", try h.procedureName(stop.parent, stop.rip_vaddr));
    // memory and registers, read and written
    const v = try h.globalVaddr(stop, "deb_counter");
    try testing.expectEqual(0, try h.globalInt(stop, "deb_counter"));
    try testing.expect(h.ctrl.processWrite(stop.parent, v, &.{ 9, 0, 0, 0 }));
    try testing.expectEqual(9, try h.globalInt(stop, "deb_counter"));
    var regs = try h.ctrl.regBlock(stop.entity);
    try testing.expectEqual(stop.rip_vaddr, regs.rip);
    const r11 = regs.r11;
    regs.r11 = 0x1122334455667788;
    try testing.expect(try h.ctrl.threadWriteRegs(stop.entity, &regs));
    try testing.expectEqual(0x1122334455667788, (try h.ctrl.regBlock(stop.entity)).r11);
    regs.r11 = r11;
    try testing.expect(try h.ctrl.threadWriteRegs(stop.entity, &regs));
    // a step out, and to its end
    const out = try h.step(.step_out, stop.entity, stop.parent, &.{});
    try testing.expectEqual(engine.EventCause.finished, out.cause);
    try testing.expectEqualStrings("deb_middle", try h.procedureName(out.parent, out.rip_vaddr));
    const over = try h.step(.step_over_line, out.entity, out.parent, &.{});
    try testing.expectEqual(engine.EventCause.finished, over.cause);
    _ = try h.run(&.{});
    try testing.expectEqual(@as(?u64, 13), h.exitCode());
    try testing.expectEqual(null, seenError(&h));
    try s.says(h.arena(), "Connected: a debugger of RIPTIDE");
    try s.says(h.arena(), "as process");
    try s.says(h.arena(), "ended with code 13");
    // nothing is debugged through it any more
    try s.says(h.arena(), "Disconnected");
    // and one on this machine is debugged again
    h.seen.clearRetainingCapacity();
    try h.launch(c_program);
    _ = try h.run(&.{});
    try testing.expectEqual(@as(?u64, 13), h.exitCode());
}

test "stub: a program's output comes in its order, and an exception stops at its line" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    const a = h.arena();
    _ = try h.push(.{ .kind = .launch, .cmd_line = &.{build_options.interleaved_exe}, .no_window = true, .capture_output = true, .stub = s.address, .stub_secret = secret });
    _ = try h.run(&.{});
    try testing.expectEqual(@as(?u64, 13), h.exitCode());
    var got: std.ArrayList(u8) = .empty;
    for (h.seen.items) |e| switch (e.kind) {
        .output, .debug_string => try got.appendSlice(a, e.string),
        .end_proc => break,
        else => {},
    };
    var want: std.ArrayList(u8) = .empty;
    for (0..30) |i| try want.print(a, "out {d}\ndeb {d}\nerr {d}\n", .{ i, i, i });
    try testing.expectEqualStrings(want.items, try std.mem.replaceOwned(u8, a, got.items, "\r\n", "\n"));

    try launch(&h, &s, build_options.debuggee_exceptions_exe);
    const src = build_options.debuggee_exceptions_src;
    const stop = try h.waitStopped(try h.push(.{ .kind = .run, .exception_filters = engine.exception_codes.defaults() }));
    try testing.expectEqual(engine.EventCause.interrupted_by_exception, stop.cause);
    try testing.expectEqual(@as(u32, 0xc0000005), stop.exception_code);
    try testing.expectEqual(try markedLine(src, "null_read"), (try h.lineOf(stop.parent, stop.rip_vaddr)).line);
    _ = try h.waitStopped(try h.push(.{ .kind = .kill, .entity = stop.parent, .exit_code = 5 }));
    try s.says(h.arena(), "ended with code 5");
}

test "stub: one that runs is halted, and let go by the debugger's end" {
    var h: Harness = undefined;
    try h.init();
    var s: Stub = undefined;
    {
        errdefer h.deinit();
        try s.start(h.tmp.dir, h.job.handle);
    }
    defer s.stop();
    const w: waiter.Waiter = try .start(testing.allocator, h.job);
    defer w.deinit();
    {
        errdefer h.deinit();
        const at = try h.waitStopped(try h.push(.{ .kind = .attach, .os_id = w.pid, .stub = s.address, .stub_secret = secret }));
        try testing.expectEqual(engine.EventCause.finished, at.cause);
        try testing.expectEqual(w.pid, at.os_id);
        const id = try h.push(.{ .kind = .run });
        try isRunning(&h, id);
        h.ctrl.halt();
        const stop = try h.waitStopped(id);
        try testing.expectEqual(engine.EventCause.interrupted_by_halt, stop.cause);
        try isRunning(&h, try h.push(.{ .kind = .run }));
    }
    h.ctrl.deinit();
    const code = w.end();
    h.deinitRest();
    try testing.expectEqual(@as(u32, 21), try code);
}

test "stub: a lost connection ends what was behind it, stopped or running" {
    for ([_]bool{ false, true }) |running| {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        var s: Stub = undefined;
        try s.start(h.tmp.dir, h.job.handle);
        {
            errdefer s.stop();
            try launch(&h, &s, waiter.exe);
            const src = try h.absolute(waiter.src);
            const stop = try h.run(&.{.{ .file_path = src, .line = try markedLine(src, "tick_body"), .id = 1 }});
            try testing.expectEqual(engine.EventCause.user_breakpoint, stop.cause);
            if (running) try isRunning(&h, try h.push(.{ .kind = .run }));
        }
        h.seen.clearRetainingCapacity();
        s.stop();
        const end = h.di.nowUs() + harness.deadline_ms * 1000;
        while (h.countSeen(.end_proc) == 0 or h.countSeen(.stopped) == 0) {
            if (h.di.nowUs() > end) return error.Timeout;
            for (try h.ctrl.waitEvents(h.arena(), std.time.ns_per_s)) |e| try h.seen.append(h.arena(), e);
        }
        for (h.seen.items) |e| if (e.kind == .end_proc) try testing.expect(std.mem.find(u8, e.string, "connection") != null);
        {
            const store = h.ctrl.lockEntities();
            defer h.ctrl.unlockEntities();
            var it = store.root.first;
            while (it) |e| : (it = e.next) try testing.expect(e.kind != .process);
        }
        // it ended the program it had started
        try s.says(h.arena(), "ended with code 0");
    }
}

test "stub: what keeps a program from being started is said" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    var there = true;
    defer if (there) s.stop();
    const Case = struct { stub: []const u8, secret: ?riptide.debug.demon.link.handshake.Secret, says: []const u8, cause: engine.EventCause = .null };
    const cases = [_]Case{
        .{ .stub = s.address, .secret = null, .says = "is not known", .cause = .wrong_secret },
        .{ .stub = s.address, .secret = .{ .bytes = @splat(8) }, .says = "did not take the secret", .cause = .wrong_secret },
        .{ .stub = "192.0.2.1:7274", .secret = secret, .says = "tunnel" },
        .{ .stub = "nowhere", .secret = secret, .says = "is no address" },
        .{ .stub = s.address, .secret = secret, .says = "There was an error starting no-such-program.exe" },
    };
    for (cases) |c| {
        h.seen.clearRetainingCapacity();
        const e = try h.waitKind(try h.push(.{ .kind = .launch, .cmd_line = &.{"no-such-program.exe"}, .no_window = true, .stub = c.stub, .stub_secret = c.secret }), .@"error");
        if (std.mem.find(u8, e.string, c.says) == null) {
            std.debug.print("stub test: \"{s}\" does not say {s}\n", .{ e.string, c.says });
            return error.WrongText;
        }
        try testing.expectEqual(c.cause, e.cause);
    }
    try s.says(h.arena(), "a wrong secret (1 so far)");
    // beside a program of this machine
    try h.launch(c_program);
    const src = try h.absolute(c_program.src);
    _ = try h.run(&.{.{ .file_path = src, .line = try markedLine(src, "main_call"), .id = 1 }});
    const beside = try h.waitKind(try h.push(.{ .kind = .launch, .cmd_line = &.{c_program.exe}, .no_window = true, .stub = s.address, .stub_secret = secret }), .@"error");
    try testing.expect(std.mem.find(u8, beside.string, "this machine") != null);
    _ = try h.run(&.{});
    // nothing listens
    var at: [32]u8 = undefined;
    const old = try std.mem.print(&at, "{s}", .{s.address});
    there = false;
    s.stop();
    const e = try h.waitKind(try h.push(.{ .kind = .launch, .cmd_line = &.{c_program.exe}, .no_window = true, .stub = old, .stub_secret = secret }), .@"error");
    try testing.expect(std.mem.find(u8, e.string, "nothing listens") != null);
}

test "stub: a file path map says where a module's image is here" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    const a = h.arena();
    const io = testing.io;
    const cwd = Io.Dir.cwd();
    try h.tmp.dir.createDir(io, "there", .default_dir);
    try h.tmp.dir.createDir(io, "here", .default_dir);
    const pdb = try a.print("{s}.pdb", .{c_program.exe[0 .. c_program.exe.len - ".exe".len]});
    const pdb_name = Io.Dir.path.basename(pdb);
    try cwd.copyFile(c_program.exe, h.tmp.dir, "there/app.exe", io, .{});
    try cwd.copyFile(c_program.exe, h.tmp.dir, "here/app.exe", io, .{});
    try cwd.copyFile(pdb, h.tmp.dir, try a.print("here/{s}", .{pdb_name}), io, .{});
    const folder = try h.absolute(try a.print(".zig-cache/tmp/{s}", .{h.tmp.sub_path}));
    const maps = [_]path_maps.PathMap{.{ .source = try a.print("{s}/there", .{folder}), .dest = try a.print("{s}/here", .{folder}) }};
    _ = try h.push(.{ .kind = .launch, .cmd_line = &.{try a.print("{s}/there/app.exe", .{folder})}, .no_window = true, .stub = s.address, .stub_secret = secret });
    // the module comes with the first run, whose message has the maps too
    const src = try h.absolute(c_program.src);
    const id = try h.push(.{ .kind = .run, .path_maps = &maps, .user_bps = &.{.{ .file_path = src, .line = try markedLine(src, "inner_body"), .id = 1 }} });
    const stop = try h.waitStopped(id);
    try testing.expectEqual(engine.EventCause.user_breakpoint, stop.cause);
    const found = for (h.seen.items) |e| {
        if (e.kind == .module_debug_info_path_change and std.mem.endsWith(u8, e.string, pdb_name)) break e.string;
    } else return error.NoDebugInfo;
    try testing.expect(std.ascii.endsWithIgnoreCase(found, try a.print("here/{s}", .{pdb_name})));
    try testing.expectEqualStrings("deb_inner", try h.procedureName(stop.parent, stop.rip_vaddr));
    _ = try h.waitStopped(try h.push(.{ .kind = .kill_all, .exit_code = 1 }));
}
