//! The program's functions called from Watch (#870) through the window's
//! frame, on `call.c`: with every kind of argument and result, those that
//! crash, stop or do not return, and the program going on as before them.

const std = @import("std");
const build_options = @import("build_options");
const Program = @import("../../../debug/engine/_test/harness.zig").Program;
const frame_test = @import("../../_test/frame.zig");
const call_function = @import("../call_function.zig");
const Session = @import("Session.zig");

const testing = std.testing;
const src = build_options.call_src;

/// The stop the frame waits for comes after this message.
var after_msg: @import("../../../debug/engine/__root__.zig").MsgId = 0;

fn stackThere(f: *frame_test.Fixture) bool {
    const d = &f.frame.debugger;
    return d.stack.done and !d.place_pending and d.stopped != null;
}

fn stepped(f: *frame_test.Fixture) bool {
    const d = &f.frame.debugger;
    const ls = d.last_stop orelse return false;
    return !d.running and ls.msg_id > after_msg and stackThere(f);
}

fn send(s: *Session, command: []const u8) !void {
    after_msg = s.f.frame.debugger.next_msg_id - 1;
    try s.f.frame.queue.push(command, .{});
    try s.stepUntil(stepped);
}

/// Return pressed on the watch `text`; what the status bar says.
fn press(s: *Session, text: []const u8) ![]const u8 {
    s.f.frame.setStatus("");
    try call_function.run(&s.f.frame, s.arena.allocator(), text);
    return s.arena.allocator().dupe(u8, s.f.frame.status);
}

fn expectValue(s: *Session, expr: []const u8, value: []const u8) !void {
    const found = try s.rows(0, "query:watches", &.{expr}, &.{.{ expr, value }});
    try testing.expectEqualStrings(value, try Session.valueOf(found, expr));
}

fn expectCall(s: *Session, expr: []const u8, value: []const u8) !void {
    try testing.expectEqualStrings("", try press(s, expr));
    try expectValue(s, expr, value);
}

fn expectRefused(s: *Session, expr: []const u8, part: []const u8) !void {
    const said = try press(s, expr);
    if (std.mem.find(u8, said, part) == null) try testing.expectEqualStrings(part, said);
}

/// Where the thread is, all of its registers.
fn regsOf(s: *Session) !@import("riptide").debug.arch.x64.RegBlock {
    const d = &s.f.frame.debugger;
    const at = d.stopped orelse return error.NotStopped;
    const e = &(d.engine orelse return error.NoEngine);
    return e.ctrl.regBlock(at.thread);
}

fn expectCalls(program: Program) !void {
    var s: Session = undefined;
    try s.init(program, "call_stop");
    defer s.deinit();
    try s.stepUntil(stackThere);
    const before = try regsOf(&s);
    // no redraw calls one
    const not_called = "Not called: press Return on it in Watch.";
    try expectValue(&s, "cl_next()", not_called);
    try expectValue(&s, "cl_count", "0");
    try expectCall(&s, "cl_next()", "10");
    try expectValue(&s, "cl_count", "10");
    // and again for another press alone
    try expectValue(&s, "cl_next()", "10");
    try expectCall(&s, "cl_next()", "20");
    try expectCall(&s, "cl_pointer() + 1", "31");
    // what it changed is not what it was given
    try expectCall(&s, "cl_add_to(cl_count)", "60");
    try expectCall(&s, "cl_sum(1, 2.5, cl_text, 0.5, 4, 0.25, 6)", "4131");
    try expectCall(&s, "cl_half(cl_half(3))", "0.75");
    try expectCall(&s, "cl_third(4.5)", "1.5");
    try expectCall(&s, "cl_minus(kept)", "-1");
    try expectCall(&s, "cl_after(cl_text, 2)[0] == 'v'", "true");
    // only the breakpoint's own, not set while it runs
    try expectCall(&s, "cl_stop(7)", "7");
    try testing.expectEqualStrings("", try press(&s, "cl_set(&cl_count, -40)"));
    try expectValue(&s, "cl_count", "-40");

    try expectRefused(&s, "cl_crash(1)", "Calling cl_crash: it raised the exception 0xc0000005");
    try expectRefused(&s, "cl_breaks()", "Calling cl_breaks: it stopped at a breakpoint");
    try testing.expectEqualStrings("", try press(&s, "cl_set(&cl_count, 5)"));
    try expectRefused(&s, "cl_spins()", "Calling cl_spins: it did not return in time");
    try expectValue(&s, "cl_point(1)", "Functions that return a structure are not called.");
    try expectValue(&s, "cl_minus()", "The function takes more arguments.");
    try expectValue(&s, "cl_next(1)", "The function takes fewer arguments.");
    // where it may not be needed
    _ = try press(&s, "cl_count == 0 && cl_next()");
    try expectValue(&s, "cl_count", "5");
    const after = try regsOf(&s);
    try testing.expectEqualSlices(u8, before.constBytes(), after.constBytes());

    // the exception ended with the call
    try expectRefused(&s, "cl_crash(1)", "Calling cl_crash: it raised the exception 0xc0000005");
    try send(&s, "step_over_inst");
    try testing.expectEqual(.finished, (s.f.frame.debugger.last_stop orelse return error.NotStopped).cause);

    try send(&s, "run");
    // the values are of the stop before
    try expectValue(&s, "cl_next()", not_called);
    // Windows puts registers back as its wait ends
    try expectRefused(&s, "cl_waits()", "Calling cl_waits: it did not return in time");
    try send(&s, "step_out");
    try expectValue(&s, "total", "2");
    try send(&s, "run");
    try expectValue(&s, "kept", "3");
    try s.kill();
}

test "ide debugger: a watch calls the program's functions, which is then as it was" {
    try expectCalls(.{ .exe = build_options.call_exe, .src = src });
    try expectCalls(.{ .exe = build_options.call_dwarf_exe, .src = src });
}

test "ide debugger: a watch calls a 32-bit program's functions" {
    try expectCalls(.{ .exe = build_options.call_x86_exe, .src = src });
}
