//! Tests: when the window tries Vulkan again after it failed.

const std = @import("std");
const Retry = @import("../gpu_retry.zig");

const testing = std.testing;

test "gpu retry: a failure that may pass waits a second, then twice as long, up to half a minute" {
    var r: Retry = .{};
    var now: u64 = 5000;
    for ([_]u32{ 1000, 2000, 4000, 8000, 16000, 30000, 30000 }) |want| {
        const d = r.failed(true) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(want, d);
        try testing.expect(r.waiting);
        now += d;
        r.tried(now);
        try testing.expect(!r.waiting);
    }
}

test "gpu retry: a failure that cannot pass is final" {
    var r: Retry = .{};
    _ = r.failed(true);
    try testing.expectEqual(@as(?u32, null), r.failed(false));
    try testing.expect(r.given_up and !r.waiting);
    try testing.expectEqual(@as(?u32, null), r.failed(true));
    try testing.expect(!r.nudged(100_000));
}

test "gpu retry: an event tries at once while waiting, but not within a second of the last try" {
    var r: Retry = .{};
    try testing.expect(!r.nudged(0));
    _ = r.failed(true);
    try testing.expect(r.nudged(0));
    r.tried(10_000);
    _ = r.failed(true);
    try testing.expect(!r.nudged(10_500));
    try testing.expect(r.nudged(11_000));
}

test "gpu retry: the wait starts over only after the GPU drew for half a minute since the last try" {
    var r: Retry = .{};
    _ = r.failed(true);
    r.tried(1000);
    _ = r.failed(true);
    r.tried(3000);
    // drew a frame, then failed again soon: the wait keeps growing
    r.worked(3100);
    try testing.expectEqual(@as(?u32, 4000), r.failed(true));
    r.tried(7000);
    r.worked(7000 + Retry.max_ms);
    try testing.expectEqual(@as(?u32, Retry.first_ms), r.failed(true));
}
