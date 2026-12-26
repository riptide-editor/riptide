//! The terminals that go on when the window closes (#772; `docs/design.md`,
//! "What runs: the keeper"), as the interface sees them: the window has the
//! connections to their keepers (`gui/keeper/`), and a kept terminal is a
//! `Pty` as any other. Tabs are named by their numbers.

const std = @import("std");
const vt = @import("rstd").vt;
const Profiles = @import("Profiles.zig");
const Pty = @import("Pty.zig");
const Wake = @import("../../project/Process.zig").Wake;

const Allocator = std.mem.Allocator;
const Keeping = @This();

pub const Var = Pty.Var;

/// What a terminal is started with to be kept: what its tab is made of again.
pub const Keep = struct {
    tab: u64 = 0,
    /// The tab's expression.
    expr: []const u8 = "",
    title: []const u8 = "",
    agent: ?Profiles.Agent = null,
    rerun: bool = true,
    /// The lines kept above the screen.
    lines: usize = 0,
};

/// A terminal a keeper has that no tab of the window shows.
pub const Kept = struct {
    number: u32 = 0,
    keep: Keep = .{},
    command: []const u8 = "",
    cwd: []const u8 = "",
    env: []const Var = &.{},
};

/// What `use` found.
pub const Found = enum(u8) {
    /// Nothing is kept yet; the first terminal starts a keeper.
    none,
    kept,
    /// The keeper has another window.
    in_use,
    /// It is of another version, which this one does not speak.
    other_version,
    /// It is there and does not answer.
    no_answer,
    out_of_memory,
};

/// No function here returns an error: its number is another one in a program
/// compiled apart, as the window's may be. A `bool` is false when out of memory.
pub const VTable = struct {
    /// From now on what is started to be kept goes to the keeper of the
    /// session in the file `path`, of the project in `root`. What it has
    /// is given in `arena`.
    use: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8, root: []const u8, out: *[]const Kept) Found,
    /// From now on nothing more is kept; what is stays so.
    stop: *const fn (ctx: *anyopaque) void,
    /// Shows the terminal `number` of the last `use` in `tab`, on `screen`,
    /// as `Pty.Starter.start` a new one.
    take: *const fn (ctx: *anyopaque, gpa: Allocator, number: u32, tab: u64, screen: *vt.Screen, wake: ?Wake) Pty.Started,
    /// The tabs whose terminals stay when the window closes, in `arena`.
    staying: *const fn (ctx: *anyopaque, arena: Allocator, out: *[]const u64) bool,
    /// The window closes: what is in `tabs` may end, and the rest stays.
    leave: *const fn (ctx: *anyopaque, tabs: []const u64) void,
    /// What went wrong since the last call, for the status bar; empty for
    /// nothing. It stays until the next.
    trouble: *const fn (ctx: *anyopaque) []const u8,
};

ctx: *anyopaque,
vtable: *const VTable,

pub fn use(self: Keeping, arena: Allocator, path: []const u8, root: []const u8, out: *[]const Kept) Allocator.Error!Found {
    const found = self.vtable.use(self.ctx, arena, path, root, out);
    return if (found == .out_of_memory) error.OutOfMemory else found;
}

pub fn stop(self: Keeping) void {
    self.vtable.stop(self.ctx);
}

pub fn take(self: Keeping, gpa: Allocator, number: u32, tab: u64, screen: *vt.Screen, wake: ?Wake) Pty.StartError!Pty {
    return self.vtable.take(self.ctx, gpa, number, tab, screen, wake).get();
}

pub fn staying(self: Keeping, arena: Allocator) Allocator.Error![]const u64 {
    var out: []const u64 = &.{};
    return if (self.vtable.staying(self.ctx, arena, &out)) out else error.OutOfMemory;
}

pub fn leave(self: Keeping, tabs: []const u64) void {
    self.vtable.leave(self.ctx, tabs);
}

pub fn trouble(self: Keeping) []const u8 {
    return self.vtable.trouble(self.ctx);
}
