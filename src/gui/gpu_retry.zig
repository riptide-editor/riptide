//! When the window tries Vulkan again after it failed (#992). A failure
//! that may pass (a surface the display cannot give while a screen saver or
//! the lock screen holds it, a lost device) is tried again later: after a
//! second at first, then twice as long after each try that fails, up to
//! half a minute. A display change, an unlock or the window's activation
//! tries at once, but not within a second of the last try. A failure that
//! cannot pass (no loader, no device) is final. Times in milliseconds.

const Retry = @This();

pub const first_ms: u32 = 1000;
pub const max_ms: u32 = 30_000;
/// The least time between two tries that an event asks for.
pub const gap_ms: u32 = 1000;

/// How long the next failure waits.
delay_ms: u32 = first_ms,
/// The frames are drawn in software and a try is to come.
waiting: bool = false,
/// A failure that cannot pass came: no try is to come.
given_up: bool = false,
last_ms: ?u64 = null,

/// After a failure: how long to wait before the next try, or null where
/// none is to come.
pub fn failed(r: *Retry, may_pass: bool) ?u32 {
    if (!may_pass or r.given_up) {
        r.given_up = true;
        r.waiting = false;
        return null;
    }
    r.waiting = true;
    const d = r.delay_ms;
    r.delay_ms = @min(d * 2, max_ms);
    return d;
}

/// A try starts at `now`.
pub fn tried(r: *Retry, now: u64) void {
    r.waiting = false;
    r.last_ms = now;
}

/// Whether an event at `now` (a display change, an unlock, an activation)
/// tries at once.
pub fn nudged(r: *const Retry, now: u64) bool {
    if (!r.waiting) return false;
    const last = r.last_ms orelse return true;
    return now -| last >= gap_ms;
}

/// A frame was presented at `now`; once the GPU has drawn for as long as
/// the longest wait since the last try, the next failure waits the least
/// again, while one that keeps failing soon after each try waits longer.
pub fn worked(r: *Retry, now: u64) void {
    const last = r.last_ms orelse return;
    if (now -| last >= max_ms) r.delay_ms = first_ms;
}

test {
    _ = @import("_test/gpu_retry.zig");
}
