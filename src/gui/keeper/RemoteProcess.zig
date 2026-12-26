//! A process that a keeper has, as the window's interface has any other
//! (`Process`): this is its thread, which hands what is given for it to the
//! keeper, and says that it ended once the keeper has. What it writes comes
//! by the thread that reads the connection (`Client.zig`).

const std = @import("std");
const Client = @import("Client.zig");
const Process = @import("../../project/Process.zig");

const RemoteProcess = @This();

/// How long a keeper may take to end one.
const patience_ms = 5000;

client: *Client,
number: u32,
process: *Process,
/// What follows is under the process's `mutex`, whose `input_ready` tells
/// of a change: how it ended, once the keeper says so.
end: ?Process.End = null,
/// Set as the window closes and leaves it to the next one.
leaving: bool = false,

/// Appends what the program wrote.
pub fn took(self: *RemoteProcess, bytes: []const u8, errors: bool) std.mem.Allocator.Error!void {
    const p = self.process;
    {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        try (if (errors) &p.errors else &p.output).appendSlice(p.gpa, bytes);
    }
    p.callWake();
}

/// It ended as `end` says, or its keeper did.
pub fn ended(self: *RemoteProcess, end: Process.End) void {
    const p = self.process;
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    if (self.end == null) self.end = end;
    p.input_ready.broadcast(p.io);
}

/// The window leaves it: its thread ends once all that was given for it is
/// handed on.
pub fn leave(self: *RemoteProcess) void {
    const p = self.process;
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    self.leaving = true;
}

/// The process's thread, until it is finished with. Frees `self`.
pub fn run(self: *RemoteProcess) void {
    const p = self.process;
    const c = self.client;
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(p.gpa);
    var state: State = .{};
    while (true) switch (self.next(&chunk, &state)) {
        .input => {
            c.push(.input, self.number, chunk.items) catch {};
            chunk.clearRetainingCapacity();
        },
        .close_input => c.push(.close_input, self.number, "") catch {},
        .stop => c.push(.kill, self.number, "") catch {},
        .ended => p.callWake(),
        .leave => break,
        .close => {
            c.push(.close, self.number, "") catch {};
            break;
        },
    };
    c.forgetProcess(self);
    c.gpa.destroy(self);
}

const State = struct { input_closed: bool = false, stopped: ?std.Io.Timeout = null };
const Step = enum { input, close_input, stop, ended, leave, close };

/// Waits for something to do.
fn next(self: *RemoteProcess, chunk: *std.ArrayList(u8), state: *State) Step {
    const p = self.process;
    p.mutex.lockUncancelable(p.io);
    defer p.mutex.unlock(p.io);
    while (true) {
        if (p.end == null) {
            if (self.end) |e| {
                p.end = if (state.stopped != null and e != .failed) .stopped else e;
                p.input_closed = true;
                return .ended;
            }
            const stopping = p.stop_asked.load(.acquire) and !self.leaving;
            if (p.input.items.len != 0 and !stopping) {
                std.mem.swap(std.ArrayList(u8), chunk, &p.input);
                return .input;
            }
            if (p.input_closed and !state.input_closed) {
                state.input_closed = true;
                return .close_input;
            }
            if (stopping and state.stopped == null) {
                const wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(patience_ms), .clock = .awake } };
                state.stopped = wait.toDeadline(p.io);
                return .stop;
            }
            if (self.leaving and p.stop_asked.load(.acquire)) return .leave;
        } else if (p.stop_asked.load(.acquire)) return if (self.leaving) .leave else .close;
        if (state.stopped) |until| {
            if (p.end == null) {
                p.input_ready.waitTimeout(p.io, &p.mutex, until) catch {
                    if (self.end == null) self.end = .stopped;
                };
                continue;
            }
        }
        p.input_ready.waitUncancelable(p.io, &p.mutex);
    }
}
