//! What goes on without its window, in any project (#772; `docs/design.md`,
//! "What runs: the keeper"), for the Sessions view (`ide/going_rows.zig`) to
//! show and end: read when that is asked, as the sessions are.

const std = @import("std");
const Keeping = @import("../terminal/Keeping.zig");

const Allocator = std.mem.Allocator;

const Going = @This();

/// What is asked about, before it is ended: `number`, or all for 0.
pub const Asked = struct { file: []const u8, number: u32, detail: []const u8 };

/// A row: a keeper, or one thing it has.
pub const Row = struct { keeper: *const Keeping.Going, item: ?*const Keeping.Item };

arena: std.heap.ArenaAllocator,
list: []const Keeping.Going = &.{},
/// Whether the keepers are to be asked again.
stale: bool = true,
asked: ?Asked = null,
asked_arena: std.heap.ArenaAllocator,

pub fn init(gpa: Allocator) Going {
    return .{ .arena = .init(gpa), .asked_arena = .init(gpa) };
}

pub fn deinit(self: *Going) void {
    self.arena.deinit();
    self.asked_arena.deinit();
}

pub fn read(self: *Going, link: Keeping, folder: []const u8) Allocator.Error!void {
    self.stale = false;
    self.list = &.{};
    _ = self.arena.reset(.retain_capacity);
    self.list = try link.everything(self.arena.allocator(), folder);
}

/// How many things go on.
pub fn count(self: *const Going) usize {
    var n: usize = 0;
    for (self.list) |k| n += k.items.len;
    return n;
}

pub fn rows(self: *const Going) usize {
    return self.list.len + self.count();
}

pub fn row(self: *const Going, index: usize) ?Row {
    var n = index;
    for (self.list) |*k| {
        if (n == 0) return .{ .keeper = k, .item = null };
        n -= 1;
        if (n < k.items.len) return .{ .keeper = k, .item = &k.items[n] };
        n -= k.items.len;
    }
    return null;
}

/// The row of `number` in the keeper of `file`; that keeper's own for 0.
pub fn find(self: *const Going, file: []const u8, number: u32) ?Row {
    for (self.list) |*k| {
        if (!std.mem.eql(u8, k.file, file)) continue;
        if (number == 0) return .{ .keeper = k, .item = null };
        for (k.items) |*i| if (i.number == number) return .{ .keeper = k, .item = i };
    }
    return null;
}

pub fn ask(self: *Going, a: Asked) Allocator.Error!void {
    self.asked = null;
    _ = self.asked_arena.reset(.free_all);
    const arena = self.asked_arena.allocator();
    self.asked = .{ .file = try arena.dupe(u8, a.file), .number = a.number, .detail = try arena.dupe(u8, a.detail) };
}
