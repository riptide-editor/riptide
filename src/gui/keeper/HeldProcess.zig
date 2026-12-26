//! A process without a terminal as the keeper has it, a build or an agent of
//! the Agent Client Protocol: what it writes is kept, so that a window that
//! comes later can go on where the last one stopped reading.

const std = @import("std");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const Process = @import("../../project/Process.zig");
const process_group = @import("../process_group.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

const HeldProcess = @This();

/// The most kept of what it wrote, of each of its two outputs; past it the
/// oldest goes.
const most_kept = 64 << 20;

const Stream = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// What came before `bytes` and is gone.
    dropped: u64 = 0,
    /// How much the window has, of all there ever was.
    sent: u64 = 0,

    fn trim(self: *Stream) void {
        // seldom, as it moves what stays
        if (self.bytes.items.len < most_kept + (most_kept >> 2)) return;
        const n = self.bytes.items.len - most_kept;
        self.bytes.replaceRangeAssumeCapacity(0, n, &.{});
        self.dropped += n;
    }

    /// What the window has not, which it then has.
    fn rest(self: *Stream) []const u8 {
        const from = @min(self.sent -| self.dropped, self.bytes.items.len);
        self.sent = self.dropped + self.bytes.items.len;
        return self.bytes.items[@intCast(from)..];
    }
};

gpa: Allocator,
io: Io,
/// Of `kept`'s strings.
arena: std.heap.ArenaAllocator,
kept: Keeping.KeptProcess,
/// Seconds since 1970.
since: i64,
wake: Process.Wake,
/// Of all below.
mutex: Io.Mutex = .init,
process: ?*Process = null,
out: Stream = .{},
errors: Stream = .{},
end: ?Process.End = null,
/// Whether the window has it, and knows that it ended.
shown: bool = false,
told: bool = false,

/// Starts `s`; `wake` is told when there is something for the window.
pub fn start(gpa: Allocator, io: Io, number: u32, s: *const wire.Run, wake: Process.Wake) (Allocator.Error || std.Thread.SpawnError)!*HeldProcess {
    const self = try gpa.create(HeldProcess);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .kept = undefined, .since = Io.Timestamp.now(io, .real).toSeconds(), .wake = wake };
    errdefer self.arena.deinit();
    const arena = self.arena.allocator();
    const argv = try arena.alloc([]const u8, s.argv.len);
    for (argv, s.argv) |*to, a| to.* = try arena.dupe(u8, a);
    self.kept = .{
        .number = number,
        .kind = try arena.dupe(u8, s.kind),
        .title = try arena.dupe(u8, s.title),
        .state = try arena.dupe(u8, s.state),
        .argv = argv,
        .cwd = try arena.dupe(u8, s.cwd),
    };
    // its thread may call `took` before it is known here
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    self.process = try .start(gpa, io, argv, .{
        .cwd = s.cwd,
        .env = s.env,
        .input = s.input,
        .split_errors = s.split_errors,
        .group = process_group.group,
        .wake = .{ .ctx = self, .func = took },
    });
    return self;
}

/// Ends it, which takes a moment.
pub fn finish(self: *HeldProcess) void {
    // not with the mutex, which its thread may wait for
    if (self.process) |p| p.finish();
    self.out.bytes.deinit(self.gpa);
    self.errors.bytes.deinit(self.gpa);
    self.arena.deinit();
    self.gpa.destroy(self);
}

/// Told by the process's thread.
fn took(ctx: ?*anyopaque) void {
    const self: *HeldProcess = @ptrCast(@alignCast(ctx orelse return));
    self.mutex.lockUncancelable(self.io);
    // out of memory, what came stays with the process until the next time
    self.takeIn() catch {};
    self.mutex.unlock(self.io);
    self.wake.func(self.wake.ctx);
}

fn takeIn(self: *HeldProcess) Allocator.Error!void {
    const p = self.process orelse return;
    try p.takeErrors(self.gpa, &self.errors.bytes);
    self.end = try p.take(self.gpa, &self.out.bytes);
    self.out.trim();
    self.errors.trim();
}

/// The window has it from now on, and what it wrote but the first `from`
/// and `from_errors` bytes.
pub fn show(self: *HeldProcess, from: wire.From) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.out.sent = from.out;
    self.errors.sent = from.errors;
    self.shown = true;
    self.told = false;
}

pub fn hide(self: *HeldProcess) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.shown = false;
}

pub fn input(self: *HeldProcess, bytes: []const u8) Allocator.Error!void {
    if (self.process) |p| try p.write(bytes);
}

pub fn closeInput(self: *HeldProcess) void {
    if (self.process) |p| p.closeInput();
}

/// Ends the program, whose end is told.
pub fn stop(self: *HeldProcess) void {
    if (self.process) |p| p.stop();
}

/// How it ended, null while it runs.
pub fn ended(self: *HeldProcess) ?Process.End {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.end;
}

pub fn item(self: *HeldProcess, arena: Allocator) Allocator.Error!wire.Item {
    const k = &self.kept;
    return .{
        .number = k.number,
        .kind = try arena.dupe(u8, k.kind),
        .title = try arena.dupe(u8, k.title),
        .command = try std.mem.join(arena, " ", k.argv),
        .folder = try arena.dupe(u8, k.cwd),
        .since = self.since,
        .exit = if (self.ended()) |e| switch (e) {
            .exited => |code| code,
            else => 1,
        } else null,
    };
}

/// Appends to `to` what the window is to have of it now.
pub fn gather(self: *HeldProcess, to: *std.ArrayList(u8)) Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (!self.shown) return;
    try self.takeIn();
    inline for (.{ .{ &self.errors, .errors }, .{ &self.out, .out } }) |x| {
        const bytes = x[0].rest();
        if (bytes.len != 0) try wire.append(self.gpa, to, x[1], self.kept.number, bytes);
    }
    if (self.told) return;
    const e = self.end orelse return;
    try wire.appendValue(self.gpa, to, .finished, self.kept.number, wire.Finished{ .end = e });
    self.told = true;
}
