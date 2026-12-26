//! Tests: messages through a pipe, long ones and many at once.

const std = @import("std");
const sysinfo = @import("builtin");
const rstd = @import("rstd");
const wire = @import("../wire.zig");

const testing = std.testing;
const gpa = testing.allocator;

test "keeper wire: messages come as they were sent" {
    if (sysinfo.target.os.tag != .windows) return error.SkipZigTest;
    const pipe = rstd.windows.pipe;
    var random: [8]u8 = undefined;
    testing.io.random(&random);
    const name = "riptide-test-wire-".* ++ std.fmt.bytesToHex(random, .lower);
    const server = try pipe.Server.create(gpa, &name);
    defer server.destroy(gpa);
    const c = try pipe.connect(gpa, &name);
    defer c.close();
    const s = (try server.accept()) orelse return error.TestUnexpectedResult;
    defer s.close();

    const long = try gpa.alloc(u8, 100_000);
    defer gpa.free(long);
    @memset(long, 'x');
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try wire.append(gpa, &out, .input, 3, "ab\x00c");
    try wire.appendValue(gpa, &out, .resize, 4, wire.Size{ .columns = 7 });
    try wire.append(gpa, &out, .left, 5, "");
    try wire.append(gpa, &out, .output, 6, long);
    try wire.append(gpa, &out, .kill, 7, "");
    const writer = try std.Thread.spawn(.{}, struct {
        fn write(to: pipe.Connection, bytes: []const u8) void {
            to.writeAll(bytes) catch {};
        }
    }.write, .{ c, out.items });
    defer writer.join();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var r: wire.Reader = .{ .gpa = gpa, .c = s };
    defer r.deinit();
    var f = try r.next();
    try testing.expectEqual(wire.Kind.input, f.kind);
    try testing.expectEqual(3, f.number);
    try testing.expectEqualStrings("ab\x00c", f.bytes);
    f = try r.next();
    // what is not said is at its default
    try testing.expectEqual(wire.Size{ .columns = 7, .rows = 24 }, try f.read(wire.Size, arena_state.allocator()));
    f = try r.next();
    try testing.expectEqual(0, f.bytes.len);
    try testing.expectEqual(null, try f.read(wire.Size, arena_state.allocator()));
    f = try r.next();
    try testing.expectEqualStrings(long, f.bytes);
    f = try r.next();
    try testing.expectEqual(wire.Kind.kill, f.kind);
    try testing.expectEqual(7, f.number);
}
