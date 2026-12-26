//! The functions of the debuggee that expressions call (#870). The
//! evaluator calls none: a call whose value is in the table has it, and one
//! that is not says so. Where the table takes orders, for an expression
//! that was typed to be run, the first call with no value is left as the
//! one wanted; its maker calls it, puts the value in and evaluates again.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// A number, an enumerator or an address, in the low bytes of `value`.
pub const Arg = struct { value: u64, size: u8, is_float: bool = false };

pub const Call = struct {
    /// Of the call as written and the frame it is evaluated in: what it did
    /// may have changed what its arguments are now.
    id: u64,
    vaddr: u64,
    args: []const Arg,
};

const Made = struct { call: Call, value: u64, order: u64 };

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    made: std.ArrayList(Made) = .empty,
    /// The number of the expression being run, from 1; 0 while none is: only
    /// the values of its own calls are had by it.
    order: u64 = 0,
    orders: u64 = 0,
    wanted: ?Call = null,

    pub fn init(gpa: Allocator) Table {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(t: *Table) void {
        t.arena.deinit();
    }

    /// Forgets the values, as the program goes on.
    pub fn clear(t: *Table) void {
        t.made = .empty;
        t.wanted = null;
        _ = t.arena.reset(.free_all);
    }

    pub fn begin(t: *Table) void {
        t.orders += 1;
        t.order = t.orders;
        t.wanted = null;
    }

    pub fn end(t: *Table) void {
        t.order = 0;
        t.wanted = null;
    }

    /// The value of `call`; null leaves it as the one wanted, if any is.
    pub fn valueOf(t: *Table, call: Call) Allocator.Error!?u64 {
        for (t.made.items) |m| {
            if ((t.order == 0 or m.order == t.order) and m.call.id == call.id) return m.value;
        }
        if (t.order != 0 and t.wanted == null) t.wanted = .{ .id = call.id, .vaddr = call.vaddr, .args = try t.arena.allocator().dupe(Arg, call.args) };
        return null;
    }

    /// The value of the call that was wanted, in place of an earlier one.
    pub fn put(t: *Table, value: u64) Allocator.Error!void {
        const call = t.wanted orelse return;
        t.wanted = null;
        const new: Made = .{ .call = call, .value = value, .order = t.order };
        for (t.made.items) |*m| {
            if (m.call.id != call.id) continue;
            m.* = new;
            return;
        }
        try t.made.append(t.arena.allocator(), new);
    }
};

test "a call's value is had once it is made, and made again for a new order" {
    var t: Table = .init(std.testing.allocator);
    defer t.deinit();
    const call: Call = .{ .id = 1, .vaddr = 16, .args = &.{.{ .value = 3, .size = 4 }} };
    try std.testing.expectEqual(null, try t.valueOf(call));
    try std.testing.expectEqual(null, t.wanted);
    t.begin();
    try std.testing.expectEqual(null, try t.valueOf(call));
    try t.put(9);
    try std.testing.expectEqual(9, try t.valueOf(call));
    t.begin();
    try std.testing.expectEqual(null, try t.valueOf(call));
    try t.put(10);
    t.end();
    try std.testing.expectEqual(10, try t.valueOf(call));
    try std.testing.expectEqual(1, t.made.items.len);
    try std.testing.expectEqual(null, try t.valueOf(.{ .id = 2, .vaddr = 16, .args = &.{} }));
    t.clear();
    try std.testing.expectEqual(null, try t.valueOf(call));
}
