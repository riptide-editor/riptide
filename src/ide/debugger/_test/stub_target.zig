//! Tests: a project's target with an `address` (#766) is debugged through
//! the stub there: its secret asked for in the window, a wrong one asked
//! for again, none given dropping the launch, and kept for the next.

const std = @import("std");
const build_options = @import("build_options");
const rstd = @import("rstd");
const riptide = @import("riptide");
const dbg_test = @import("debugger.zig");
const frame_test = @import("../../_test/frame.zig");
const popup = @import("../../popup.zig");
const stub_host = @import("../../../debug/engine/_test/stub_host.zig");
const Debugger = @import("../Debugger.zig");
const Engine = @import("../Engine.zig");
const Settings = @import("../../../project/Settings.zig");
const Target = @import("../../../project/debugging.zig").Target;
const harness = @import("../../../debug/engine/_test/harness.zig");
const modifier = @import("../../../ui/core/__root__.zig").wm.modifier;

const testing = std.testing;
const Io = std.Io;
const Fixture = frame_test.Fixture;
const Job = rstd.windows.job.Job;

fn atBreakpoint(f: *Fixture) bool {
    return std.mem.startsWith(u8, f.frame.status, "Stopped at a breakpoint at debuggee.c:");
}

fn asks(f: *Fixture) bool {
    return popup.open(&f.frame);
}

fn over(f: *Fixture) bool {
    return !f.frame.debugger.active();
}

test "ide debugger: a target with an address is launched with that machine's paths" {
    var d: Debugger = .init(testing.allocator);
    defer d.deinit();
    const targets = [_]Target{.{ .executable = "bin/app.exe", .address = " 127.0.0.1:7274 ", .remote_executable = "D:/there/app.exe", .arguments = "-v", .stdin_path = "in.txt" }};
    try d.stubs.put("127.0.0.1:7274", stub_host.secret);
    try d.push(.run);
    try d.tick(.{ .targets = &targets, .folder = "C:/p" });
    const m = d.msgs.items[0];
    try testing.expectEqualStrings("D:/there/app.exe", m.cmd_line[0]);
    try testing.expectEqualStrings("-v", m.cmd_line[1]);
    try testing.expectEqualStrings("D:/there", m.path);
    try testing.expectEqualStrings("in.txt", m.stdin_path);
    try testing.expectEqualStrings("127.0.0.1:7274", m.stub);
    try testing.expectEqual(stub_host.secret, m.stub_secret);
    try testing.expectEqual(1, m.local_images.len);
    try testing.expect(Io.Dir.path.isAbsolute(m.local_images[0]) and std.ascii.endsWithIgnoreCase(m.local_images[0], "app.exe"));
}

test "ide debugger: a target's stub is asked for its secret, and the program debugged through it" {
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
    var woke: Io.Event = .unset;
    var stub: stub_host.Stub = undefined;
    try stub.start(tmp.dir, job.handle);
    defer stub.stop();

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.h.size = .{ .x = 900, .y = 700 };
    f.frame.io = io;
    f.frame.debugger.engine = try Engine.start(testing.allocator, io, .{
        .converter = &.{build_options.converter_exe},
        .rdis_dir = try a.print(".zig-cache/tmp/{s}/rdis", .{tmp.sub_path}),
        .job = job.handle,
        .launch_job = job.handle,
        .wake = dbg_test.wakeTest,
        .wake_ctx = &woke,
    });
    const c = harness.c_program;
    const exe = try Io.Dir.cwd().realPathFileAlloc(io, c.exe, a);
    const src = try Io.Dir.cwd().realPathFileAlloc(io, c.src, a);
    for ([_][]u8{ exe, src }) |p| std.mem.replaceScalar(u8, p, '\\', '/');
    try tmp.dir.writeFile(io, .{ .sub_path = Settings.file_name, .data = try a.print(
        \\target: {{ executable: "{s}", address: "{s}", enabled: 1 }}
        \\breakpoint: {{ source_location: "{s}:{d}:1" }}
        \\
    , .{ exe, stub.address, src, try harness.markedLine(c.src, "inner_body") }) });
    try f.frame.queue.push("open_project", .{ .string = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) });
    try f.step();

    // none given: nothing starts
    try f.frame.queue.push("run", .{});
    try dbg_test.stepUntil(&f, &woke, asks);
    try f.popupKey(.esc);
    try testing.expect(!asks(&f) and over(&f));
    try testing.expect(std.mem.startsWith(u8, f.frame.status, "Not started: the secret of the stub at 127.0.0.1:"));

    // no secret, then a wrong one: asked again each time
    try f.frame.queue.push("run", .{});
    try dbg_test.stepUntil(&f, &woke, asks);
    try f.step();
    try f.typeText("abc");
    try f.popupKey(.@"return");
    try testing.expect(asks(&f));
    var buf: [riptide.debug.demon.link.handshake.Secret.text_size]u8 = undefined;
    const wrong: riptide.debug.demon.link.handshake.Secret = .{ .bytes = @splat(9) };
    try f.key(.a, modifier.ctrl);
    try f.typeText(wrong.text(&buf));
    try f.popupKey(.@"return");
    try testing.expect(!asks(&f));
    try dbg_test.stepUntil(&f, &woke, asks);
    try stub.says(a, "a wrong secret (1 so far)");

    // the right one
    try f.step();
    try f.typeText(stub_host.secret.text(&buf));
    try f.popupKey(.@"return");
    try dbg_test.stepUntil(&f, &woke, atBreakpoint);
    try f.frame.queue.push("kill_all", .{});
    try dbg_test.stepUntil(&f, &woke, over);

    // known from then on
    try f.frame.queue.push("run", .{});
    try dbg_test.stepUntil(&f, &woke, atBreakpoint);
    try testing.expect(!asks(&f));
    try f.frame.queue.push("kill_all", .{});
    try dbg_test.stepUntil(&f, &woke, over);
    // it is in no file of the project
    const kept = try tmp.dir.readFileAlloc(io, Settings.file_name, a, .limited(1 << 20));
    try testing.expectEqual(null, std.mem.find(u8, kept, buf[0..5]));
}
