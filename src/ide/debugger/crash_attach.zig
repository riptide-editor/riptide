//! `riptide attach PID --event HANDLE` (#876): the command line Windows
//! starts a debugger with for a program that crashed, once its `AeDebug`
//! registry key names RIPTIDE. The crashed program waits until the event is
//! signaled, then goes on to its exception a second time, which the engine
//! stops at. Without an event the process is attached to and stays stopped.
//! It is always RIPTIDE's engine that attaches, whatever the project names.

const std = @import("std");
const rstd = @import("rstd");
const attach = @import("attach.zig");
const Frame = @import("../Frame.zig");

const kernel32 = rstd.win32.kernel32;

const Allocator = std.mem.Allocator;

pub const Request = struct {
    pid: u32,
    /// An event's handle, inherited from who started RIPTIDE; 0 for none.
    event: usize = 0,
    asked: bool = false,

    /// Lets the program that waits go on.
    fn signal(self: Request) void {
        if (self.event == 0) return;
        const event: rstd.win32.foundation.HANDLE = @ptrFromInt(self.event);
        _ = kernel32.SetEvent(event);
        _ = kernel32.CloseHandle(event);
    }
};

/// Goes on with the command line's attach: asked of the engine in the first
/// frame, then the event signaled, also where the process could not be
/// attached to, and the program run to its exception.
pub fn poll(fr: *Frame, arena: Allocator) Allocator.Error!void {
    const d = &fr.debugger;
    const r = &(d.crash orelse return);
    if (!r.asked and d.engine != null) {
        if (d.waiting()) return;
        r.asked = true;
        return attach.withEngine(fr, arena, r.pid);
    }
    if (d.attaching) return;
    const waited = r.event != 0;
    r.signal();
    d.crash = null;
    if (waited and d.live() != 0) try d.push(.@"continue");
}
