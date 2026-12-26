//! Tests: the command line's attach (#876): a program that crashed waits
//! on an event, which is signaled once it is attached to, and the stop is
//! at its exception; and the event is signaled where nothing could be
//! attached to.

const std = @import("std");
const build_options = @import("build_options");
const rstd = @import("rstd");
const dbg_test = @import("debugger.zig");
const frame_test = @import("../../_test/frame.zig");
const Engine = @import("../Engine.zig");

const kernel32 = rstd.win32.kernel32;
const testing = std.testing;
const threading = rstd.win32.system.threading;
const HANDLE = rstd.win32.foundation.HANDLE;
const Fixture = frame_test.Fixture;
const Io = std.Io;
const Job = rstd.windows.job.Job;

const Event = struct {
    /// The test's, and the one RIPTIDE is given, which it closes.
    mine: HANDLE,
    given: usize,

    fn make() !Event {
        var security: rstd.win32.security.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(rstd.win32.security.SECURITY_ATTRIBUTES), .lpSecurityDescriptor = null, .bInheritHandle = 1 };
        const mine = kernel32.CreateEventW(&security, 1, 0, null) orelse return error.NoEvent;
        errdefer _ = kernel32.CloseHandle(mine);
        const self = kernel32.GetCurrentProcess();
        var given: ?HANDLE = null;
        if (kernel32.DuplicateHandle(self, mine, self, &given, 0, 0, .{ .SAME_ACCESS = 1 }) == 0) return error.NoEvent;
        return .{ .mine = mine, .given = @intFromPtr(given orelse return error.NoEvent) };
    }

    fn signaled(self: Event) bool {
        return kernel32.WaitForSingleObject(self.mine, 0) == .NO_ERROR;
    }

    fn close(self: Event) void {
        _ = kernel32.CloseHandle(self.mine);
    }
};

/// Starts the program that crashes in `job`, waiting on `event`; its
/// process ID, once it has crashed.
fn startCrash(a: std.mem.Allocator, job: Job, event: Event) !u32 {
    const crashed: Event = try .make();
    defer crashed.close();
    defer _ = kernel32.CloseHandle(@ptrFromInt(crashed.given));
    const cmd = try std.unicode.utf8ToUtf16LeAllocZ(a, try a.print("\"{s}\" {d} {d}", .{ build_options.crash_exe, @intFromPtr(crashed.mine), @intFromPtr(event.mine) }));
    var startup = std.mem.zeroes(threading.STARTUPINFOW);
    startup.cb = @sizeOf(threading.STARTUPINFOW);
    var info = std.mem.zeroes(threading.PROCESS_INFORMATION);
    if (kernel32.CreateProcessW(null, cmd.ptr, null, null, 1, .{ .CREATE_NO_WINDOW = 1, .CREATE_SUSPENDED = 1 }, null, null, &startup, &info) == 0) return error.CannotStart;
    const process = info.hProcess orelse return error.CannotStart;
    defer _ = kernel32.CloseHandle(process);
    const thread = info.hThread orelse return error.CannotStart;
    defer _ = kernel32.CloseHandle(thread);
    job.assign(process) catch |err| {
        _ = kernel32.TerminateProcess(process, 1);
        return err;
    };
    rstd.windows.job.resumeThread(thread);
    if (kernel32.WaitForSingleObject(crashed.mine, 60_000) != .NO_ERROR) return error.DidNotCrash;
    return info.dwProcessId;
}

fn atCrash(f: *Fixture) bool {
    const d = &f.frame.debugger;
    const ls = d.last_stop orelse return false;
    const s = d.stopped orelse return false;
    return ls.cause == .interrupted_by_exception and s.place != null and !d.place_new;
}

fn ended(f: *Fixture) bool {
    return !f.frame.debugger.active();
}

fn done(f: *Fixture) bool {
    return f.frame.debugger.crash == null and std.mem.startsWith(u8, f.frame.status, "There was an error attaching to ");
}

test "ide debugger: a crash that waits for the debugger is attached to and stopped at" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const job: Job = try .create();
    defer job.close();
    var dog: dbg_test.Watchdog = .{ .job = job };
    dog.thread = try std.Thread.spawn(.{}, dbg_test.Watchdog.watch, .{&dog});
    defer dog.end();
    var woke: Io.Event = .unset;

    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const fr = &f.frame;
    fr.io = testing.io;
    fr.debugger.engine = try Engine.start(testing.allocator, testing.io, .{
        .converter = &.{build_options.converter_exe},
        .rdis_dir = try a.print(".zig-cache/tmp/{s}/rdis", .{tmp.sub_path}),
        .job = job.handle,
        .launch_job = job.handle,
        .wake = dbg_test.wakeTest,
        .wake_ctx = &woke,
    });

    // no process, and what waits is not left waiting
    const lost: Event = try .make();
    defer lost.close();
    fr.debugger.crash = .{ .pid = 0xfffffffc, .event = lost.given };
    try dbg_test.stepUntil(&f, &woke, done);
    try testing.expect(lost.signaled() and !fr.debugger.active());

    const event: Event = try .make();
    defer event.close();
    fr.debugger.crash = .{ .pid = try startCrash(a, job, event), .event = event.given };
    try dbg_test.stepUntil(&f, &woke, atCrash);
    try testing.expect(event.signaled() and fr.debugger.crash == null);
    const ls = fr.debugger.last_stop orelse return error.TestUnexpectedResult;
    try testing.expect(ls.exception_code == 0xc0000005 and ls.exception_repeated);
    const s = fr.debugger.stopped orelse return error.TestUnexpectedResult;
    const place = s.place orelse return error.TestUnexpectedResult;
    try testing.expect(std.ascii.endsWithIgnoreCase(place.file, "crash.c"));
    try testing.expect(std.mem.endsWith(u8, fr.status, "the program did not handle it, and Run ends it"));

    try fr.queue.push("run", .{});
    try dbg_test.stepUntil(&f, &woke, ended);
    try testing.expectEqualStrings("The program exited with code 3221225477", fr.status);
}
