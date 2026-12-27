//! Tests: what an agent's relay says while its window goes and comes back.

const std = @import("std");
const Relay = @import("../Relay.zig");

const testing = std.testing;

const hello = "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"initialize\",\"params\":{}}";
const hello_done = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}";

test "agent relay: the next window gets the handshake, and the agent an answer to all it asked" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Relay = .{ .gpa = testing.allocator };
    defer r.deinit();
    try testing.expectEqual(.window, try r.fromAgent(arena, hello));
    try testing.expect(try r.fromWindow(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}"));
    try testing.expectEqual(.window, try r.fromAgent(arena, hello_done));
    try testing.expectEqual(.window, try r.fromAgent(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}"));
    try testing.expect(try r.fromWindow(arena, "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}"));
    try testing.expectEqual(.window, try r.fromAgent(arena, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\"}"));

    const told = try r.gone(arena);
    try testing.expectEqual(1, told.len);
    try testing.expect(std.mem.find(u8, told[0], "\"id\":3") != null);
    try testing.expect(std.mem.find(u8, told[0], "\"error\"") != null);
    // asked meanwhile
    const answer = try r.fromAgent(arena, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\"}");
    try testing.expect(std.mem.find(u8, answer.agent, "\"id\":4") != null);
    try testing.expectEqual(.nowhere, try r.fromAgent(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}"));

    const again = try r.back(arena);
    try testing.expectEqual(2, again.len);
    try testing.expectEqualStrings(hello, again[0]);
    try testing.expectEqualStrings(hello_done, again[1]);
    // the agent has that answer already
    try testing.expect(!try r.fromWindow(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"result\":{}}"));
    try testing.expectEqual(.window, try r.fromAgent(arena, "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\"}"));
    try testing.expect(try r.fromWindow(arena, "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{}}"));
    try testing.expectEqual(0, (try r.gone(arena)).len);
}

test "agent relay: a program renamed for a newer one is the same" {
    try testing.expect(Relay.isSame("C:\\R\\riptide.exe", "c:\\r\\RIPTIDE.exe"));
    try testing.expect(Relay.isSame("C:\\R\\riptide.exe.old-12", "C:\\R\\riptide.exe"));
    try testing.expect(!Relay.isSame("C:\\R\\riptide.exe.old-", "C:\\R\\riptide.exe"));
    try testing.expect(!Relay.isSame("C:\\Q\\riptide.exe", "C:\\R\\riptide.exe"));
    try testing.expect(!Relay.isSame("", ""));
}
