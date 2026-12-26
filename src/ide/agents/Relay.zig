//! What the relay `riptide mcp` says while the window that its agent's tab
//! is of goes and another comes (#772): an agent that a keeper goes on with
//! keeps its relay. The agent sees one server that lasts: requests not
//! answered when the window went, and those made until the next one is
//! there, are answered with an error, and the next window is given the
//! handshake again, its answer to which the agent already has.

const std = @import("std");
const rstd = @import("rstd");
const jsonrpc = rstd.lsp.jsonrpc;

const Allocator = std.mem.Allocator;
const Relay = @This();

/// A window that is not there: JSON-RPC leaves this range to servers.
const no_window = -32000;
pub const no_window_text = "RIPTIDE's window is closed. Its tools answer again once the project is open in RIPTIDE.";

gpa: Allocator,
/// Whether a window is there.
here: bool = true,
/// The agent's `initialize`, and the notification after its answer, in `gpa`.
hello: []u8 = "",
hello_done: []u8 = "",
/// The ID of the handshake given again, whose answer the agent does not want.
again: ?Kept = null,
/// The agent's requests not answered.
asked: std.ArrayList(Kept) = .empty,

/// An ID whose string is in `gpa`.
const Kept = struct {
    id: jsonrpc.Id,

    fn of(gpa: Allocator, id: jsonrpc.Id) Allocator.Error!Kept {
        return .{ .id = switch (id) {
            .number => id,
            .string => |s| .{ .string = try gpa.dupe(u8, s) },
        } };
    }

    fn deinit(self: Kept, gpa: Allocator) void {
        switch (self.id) {
            .number => {},
            .string => |s| gpa.free(s),
        }
    }
};

pub fn deinit(self: *Relay) void {
    self.gpa.free(self.hello);
    self.gpa.free(self.hello_done);
    if (self.again) |k| k.deinit(self.gpa);
    for (self.asked.items) |k| k.deinit(self.gpa);
    self.asked.deinit(self.gpa);
}

fn read(arena: Allocator, line: []const u8) Allocator.Error!?jsonrpc.Message {
    return jsonrpc.parse(arena, line) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// What becomes of a line.
pub const To = union(enum) { window, nowhere, agent: []const u8 };

/// A line of the agent's.
pub fn fromAgent(self: *Relay, arena: Allocator, line: []const u8) Allocator.Error!To {
    // what it cannot read is the window's to refuse
    const m = try read(arena, line) orelse return if (self.here) .window else .nowhere;
    switch (m) {
        .request => |r| {
            if (std.mem.eql(u8, r.method, "initialize")) try self.set(&self.hello, line);
            if (!self.here) return .{ .agent = try jsonrpc.errorResponse(arena, r.id, no_window, no_window_text) };
            const k: Kept = try .of(self.gpa, r.id);
            errdefer k.deinit(self.gpa);
            try self.asked.append(self.gpa, k);
        },
        .notification => |n| if (std.mem.eql(u8, n.method, "notifications/initialized")) try self.set(&self.hello_done, line),
        .response => {},
    }
    return if (self.here) .window else .nowhere;
}

fn set(self: *Relay, to: *[]u8, line: []const u8) Allocator.Error!void {
    const copy = try self.gpa.dupe(u8, line);
    self.gpa.free(to.*);
    to.* = copy;
}

/// A line of the window's; whether the agent is to have it.
pub fn fromWindow(self: *Relay, arena: Allocator, line: []const u8) Allocator.Error!bool {
    const m = try read(arena, line) orelse return true;
    const id = switch (m) {
        .response => |r| r.id orelse return true,
        else => return true,
    };
    if (self.again) |k| if (k.id.eql(id)) {
        k.deinit(self.gpa);
        self.again = null;
        return false;
    };
    for (self.asked.items, 0..) |k, i| if (k.id.eql(id)) {
        self.asked.swapRemove(i).deinit(self.gpa);
        break;
    };
    return true;
}

/// The window went: what the agent is told of what it asked, in `arena`.
pub fn gone(self: *Relay, arena: Allocator) Allocator.Error![]const []const u8 {
    self.here = false;
    if (self.again) |k| k.deinit(self.gpa);
    self.again = null;
    const out = try arena.alloc([]const u8, self.asked.items.len);
    for (out, self.asked.items) |*to, k| to.* = try jsonrpc.errorResponse(arena, k.id, no_window, no_window_text);
    for (self.asked.items) |k| k.deinit(self.gpa);
    self.asked.clearRetainingCapacity();
    return out;
}

/// Another window is there: the handshake it is to be given, in `arena`.
pub fn back(self: *Relay, arena: Allocator) Allocator.Error![]const []const u8 {
    self.here = true;
    if (self.hello.len == 0) return &.{};
    const m = try read(arena, self.hello) orelse return &.{};
    switch (m) {
        .request => |r| self.again = try .of(self.gpa, r.id),
        else => return &.{},
    }
    if (self.hello_done.len == 0) return arena.dupe([]const u8, &.{self.hello});
    return arena.dupe([]const u8, &.{ self.hello, self.hello_done });
}

/// Whether the programs `a` and `b` are one, which may have been renamed
/// for a newer one to take its place (`build/move_aside.zig`).
pub fn isSame(a: []const u8, b: []const u8) bool {
    return a.len != 0 and std.ascii.eqlIgnoreCase(placeOf(a), placeOf(b));
}

fn placeOf(path: []const u8) []const u8 {
    const mark = ".old-";
    const at = std.mem.findLast(u8, path, mark) orelse return path;
    const digits = path[at + mark.len ..];
    if (digits.len == 0) return path;
    for (digits) |c| if (!std.ascii.isDigit(c)) return path;
    return path[0..at];
}

test {
    _ = @import("_test/Relay.zig");
}
