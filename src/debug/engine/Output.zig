//! RIPTIDE's, not the reference's (#329): a launched program's standard
//! output and error through a pipe, read on a thread of their own until
//! the program and what it started close it, each read given to a `Sink`: the engine's,
//! which makes it an `output` event with the launch message's ID, or a
//! stub's, which sends it to the debugger (#766). What the program wrote
//! before it stopped goes before what the stop says (`settle`; #427).

const std = @import("std");
const rstd = @import("rstd");

const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const HANDLE = rstd.win32.foundation.HANDLE;
const OVERLAPPED = rstd.win32.system.io.OVERLAPPED;
const kernel32 = rstd.win32.kernel32;
const Output = @This();
const infinite = std.math.maxInt(u32);

/// A pipe whose write end a launched program inherits.
pub const Pipe = struct {
    /// Overlapped.
    read: HANDLE,
    write: HANDLE,

    /// A new pipe; null where Windows cannot make one.
    pub fn make(io: std.Io) ?Pipe {
        const ends = rstd.windows.process.onePipe(io) catch return null;
        if (kernel32.SetHandleInformation(ends.write, 1, .{ .INHERIT = 1 }) == 0) {
            _ = kernel32.CloseHandle(ends.read);
            _ = kernel32.CloseHandle(ends.write);
            return null;
        }
        return .{ .read = ends.read, .write = ends.write };
    }
};

/// Takes what a program wrote, on a reader's thread; false where it takes no
/// more, which ends the reader.
pub const Sink = struct {
    ctx: *anyopaque,
    put: *const fn (ctx: *anyopaque, id: u64, bytes: []const u8) bool,
};

/// A pipe's read end and the thread reading it.
const Reader = struct {
    thread: std.Thread,
    state: *State,
};

/// What a reader's thread shares.
const State = struct {
    read: HANDLE,
    /// Signaled when a read is done.
    read_event: HANDLE,
    /// Signaled by `settle` and `stopAll`.
    asked_event: HANDLE,
    /// Signaled by the thread when it has answered `settle`, and as it ends.
    answered_event: HANDLE,
    stopping: Atomic(bool) = .init(false),
    /// Set by the thread as it ends.
    done: Atomic(bool) = .init(false),

    fn destroy(s: *State, gpa: Allocator) void {
        for ([_]HANDLE{ s.read_event, s.asked_event, s.answered_event }) |h| _ = kernel32.CloseHandle(h);
        gpa.destroy(s);
    }
};

/// Those of the programs launched, for the thread that launches them.
readers: std.ArrayList(Reader) = .empty,
sink: Sink,

/// Reads `read` on a thread of its own, which `stopAll` ends; `read` is
/// the reader's from then on. The sink gets `id` with what is read.
pub fn start(o: *Output, gpa: Allocator, read: HANDLE, id: u64) (Allocator.Error || std.Thread.SpawnError)!void {
    try o.readers.ensureUnusedCapacity(gpa, 1);
    var events: [3]HANDLE = undefined;
    var made: usize = 0;
    errdefer for (events[0..made]) |h| {
        _ = kernel32.CloseHandle(h);
    };
    for (&events) |*h| {
        // reset by the wait that sees them
        h.* = kernel32.CreateEventW(null, 0, 0, null) orelse return error.SystemResources;
        made += 1;
    }
    const state = try gpa.create(State);
    errdefer gpa.destroy(state);
    state.* = .{ .read = read, .read_event = events[0], .asked_event = events[1], .answered_event = events[2] };
    const thread = try std.Thread.spawn(.{}, readAll, .{ o.sink, state, id });
    o.readers.appendAssumeCapacity(.{ .thread = thread, .state = state });
}

/// Reads until the pipe's end. A read that waits is one of an empty pipe,
/// which is what `settle` wants to know.
fn readAll(sink: Sink, s: *State, id: u64) void {
    defer {
        s.done.store(true, .release);
        _ = kernel32.SetEvent(s.answered_event);
    }
    var buf: [4096]u8 = undefined;
    // what is left to read, at the most, of what was written when `settle`
    // asked: a program that is not debugged may write on and on
    var owed: ?usize = null;
    const most = rstd.windows.process.pipe_size + buf.len;
    while (true) {
        if (isSet(s.asked_event)) owed = most;
        if (s.stopping.load(.acquire)) return;
        var ov = std.mem.zeroes(OVERLAPPED);
        ov.hEvent = s.read_event;
        if (kernel32.ReadFile(s.read, &buf, buf.len, null, &ov) == 0 and kernel32.GetLastError() != .ERROR_IO_PENDING) return;
        while (!isSet(s.read_event)) {
            if (owed != null) {
                owed = null;
                _ = kernel32.SetEvent(s.answered_event);
            }
            const both = [2]?HANDLE{ s.read_event, s.asked_event };
            if (kernel32.WaitForMultipleObjects(2, &both, 0, infinite) == .NO_ERROR) break;
            if (s.stopping.load(.acquire)) {
                _ = kernel32.CancelIoEx(s.read, &ov);
                var n: u32 = 0;
                _ = kernel32.GetOverlappedResult(s.read, &ov, &n, 1);
                return;
            }
            owed = most;
        }
        var n: u32 = 0;
        if (kernel32.GetOverlappedResult(s.read, &ov, &n, 0) == 0) return;
        if (n != 0 and !sink.put(sink.ctx, id, buf[0..n])) return;
        if (owed) |left| {
            owed = left - @min(left, n);
            if (owed == 0) {
                owed = null;
                _ = kernel32.SetEvent(s.answered_event);
            }
        }
    }
}

/// Whether `event` is signaled, which resets it.
fn isSet(event: HANDLE) bool {
    return kernel32.WaitForSingleObject(event, 0) == .NO_ERROR;
}

/// Whether a reader reads on.
pub fn reading(o: *const Output) bool {
    for (o.readers.items) |r| if (!r.state.done.load(.acquire)) return true;
    return false;
}

/// Has the readers push what the programs, stopped now, wrote.
pub fn settle(o: *Output) void {
    for (o.readers.items) |r| {
        if (r.state.done.load(.acquire)) continue;
        _ = kernel32.SetEvent(r.state.asked_event);
        _ = kernel32.WaitForSingleObject(r.state.answered_event, infinite);
    }
}

/// Ends the readers, once the programs are killed, though a program's
/// children may still have the pipe.
pub fn stopAll(o: *Output, gpa: Allocator) void {
    for (o.readers.items) |r| {
        r.state.stopping.store(true, .release);
        _ = kernel32.SetEvent(r.state.asked_event);
        r.thread.join();
        _ = kernel32.CloseHandle(r.state.read);
        r.state.destroy(gpa);
    }
    o.readers.deinit(gpa);
}
