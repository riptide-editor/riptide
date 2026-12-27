//! A crash dump written of a program behind a stub (#955), on this side of
//! the connection: opened again, it says what the program did.

const std = @import("std");
const build_options = @import("build_options");
const engine = @import("../__root__.zig");
const harness = @import("harness.zig");
const crash_dump = @import("crash_dump.zig");
const stub_host = @import("stub_host.zig");

const testing = std.testing;
const Harness = harness.Harness;
const Event = engine.Event;

const null_read: harness.Program = .{ .exe = build_options.debuggee_exceptions_exe, .src = build_options.debuggee_exceptions_src };

fn launch(h: *Harness, s: *const stub_host.Stub, exe: []const u8) !void {
    _ = try h.push(.{ .kind = .launch, .cmd_line = &.{exe}, .no_window = true, .stub = s.address, .stub_secret = stub_host.secret });
}

/// A file of the test's folder that is not there yet.
fn newFile(h: *Harness, name: []const u8) ![]const u8 {
    const folder = try h.absolute(try h.arena().print(".zig-cache/tmp/{s}", .{h.tmp.sub_path}));
    return h.arena().print("{s}/{s}", .{ folder, name });
}

fn written(h: *Harness, stop: Event, name: []const u8, full: bool) ![]const u8 {
    const path = try newFile(h, name);
    return (try h.waitKind(try h.push(.{ .kind = .write_crash_dump, .path = path, .entity = stop.entity, .parent = stop.parent, .full_memory = full }), .crash_dump_written)).string;
}

test "stub: a crash dump of a program there opens at its exception, with its stack, registers and memory" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: stub_host.Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    try launch(&h, &s, null_read.exe);
    const live = try h.run(&.{});
    try testing.expectEqual(engine.EventCause.interrupted_by_exception, live.cause);
    const stack = try crash_dump.stackOf(&h, live.entity);
    const regs = try h.ctrl.regBlock(live.entity);
    var page: [64]u8 = undefined;
    try testing.expectEqual(page.len, h.ctrl.read(live.parent, regs.rsp, &page));
    const dumps = [_][]const u8{ try written(&h, live, "small.dmp", false), try written(&h, live, "full.dmp", true) };
    try crash_dump.killAll(&h);

    for (dumps) |path| {
        const stop = try crash_dump.open(&h, path);
        try testing.expect(engine.isDump(stop.entity));
        try testing.expectEqual(engine.EventCause.interrupted_by_exception, stop.cause);
        try testing.expectEqual(live.exception_code, stop.exception_code);
        try testing.expectEqual(live.exception_kind, stop.exception_kind);
        try testing.expectEqual(live.rip_vaddr, stop.rip_vaddr);
        try testing.expectEqual(live.vaddr_rng.min, stop.vaddr_rng.min);
        try testing.expectEqual(try harness.markedLine(null_read.src, "null_read"), (try h.lineOf(stop.parent, stop.rip_vaddr)).line);
        try testing.expectEqualSlices(u64, stack, try crash_dump.stackOf(&h, stop.entity));
        const got = try h.ctrl.regBlock(stop.entity);
        try testing.expectEqual(regs.rsp, got.rsp);
        try testing.expectEqual(regs.rax, got.rax);
        try testing.expectEqualSlices(u8, std.mem.asBytes(&regs.zmm), std.mem.asBytes(&got.zmm));
        var same: [64]u8 = undefined;
        try testing.expectEqual(same.len, h.ctrl.read(stop.parent, regs.rsp, &same));
        try testing.expectEqualSlices(u8, &page, &same);
        try crash_dump.killAll(&h);
    }
}

test "stub: a small crash dump of a program there has its variables, thread-local ones too" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: stub_host.Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    try launch(&h, &s, harness.c_program.exe);
    const src = try h.absolute(harness.c_program.src);
    const live = try h.run(&.{.{ .file_path = src, .line = try harness.markedLine(src, "count_return") }});
    const text = "{n} {r} {deb_counter} {deb_tls}";
    const want = try crash_dump.values(&h, live, text);
    try testing.expectEqualStrings("1 0 13 5\n", want);
    const path = try written(&h, live, "values.dmp", false);
    try crash_dump.killAll(&h);
    const stop = try crash_dump.open(&h, path);
    try testing.expectEqual(engine.EventCause.interrupted_by_trap, stop.cause);
    try testing.expectEqualStrings(want, try crash_dump.values(&h, stop, text));
}

test "stub: of a 32-bit program there no crash dump is written, and no file is left" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var s: stub_host.Stub = undefined;
    try s.start(h.tmp.dir, h.job.handle);
    defer s.stop();
    try launch(&h, &s, harness.x86_program.exe);
    const src = try h.absolute(harness.x86_program.src);
    const live = try h.run(&.{.{ .file_path = src, .line = try harness.markedLine(src, "inner_body") }});
    try testing.expectEqual(engine.EventCause.user_breakpoint, live.cause);
    const path = try newFile(&h, "no.dmp");
    const no = try h.waitKind(try h.push(.{ .kind = .write_crash_dump, .path = path, .entity = live.entity, .parent = live.parent }), .@"error");
    try testing.expectEqualStrings("The crash dump no.dmp could not be written: through a stub only 64-bit programs are written", no.string);
    try testing.expectError(error.FileNotFound, h.tmp.dir.access(testing.io, "no.dmp", .{}));
    try crash_dump.killAll(&h);
}
