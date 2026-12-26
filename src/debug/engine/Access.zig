//! Who may ask another machine now (`remote/Remote.zig`, `stub/Stub.zig`):
//! while the control thread handles messages it alone, as the local demon
//! has it (`exclusiveAccessBegin`); otherwise every thread, at once.

const std = @import("std");

const Io = std.Io;
const Access = @This();

io: Io,
/// The control thread changes the connection, exclusively; others use it
/// shared.
lock: Io.RwLock = .init,
/// The control thread, while it alone may ask; 0 otherwise.
alone: std.atomic.Value(std.Thread.Id) = .init(0),

pub fn begin(a: *Access) void {
    a.lock.lockUncancelable(a.io);
    defer a.lock.unlock(a.io);
    a.alone.store(std.Thread.getCurrentId(), .release);
}

pub fn end(a: *Access) void {
    a.lock.lockUncancelable(a.io);
    defer a.lock.unlock(a.io);
    a.alone.store(0, .release);
}

/// Whether messages are handled now.
pub fn isTaken(a: *const Access) bool {
    return a.alone.load(.acquire) != 0;
}

/// Whether the calling thread may ask now, the lock held.
pub fn may(a: *const Access) bool {
    const id = a.alone.load(.acquire);
    return id == 0 or id == std.Thread.getCurrentId();
}
