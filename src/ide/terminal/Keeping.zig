//! The terminals and processes that go on when the window closes (#772; `docs/design.md`,
//! "What runs: the keeper"), as the interface sees them: the window has the
//! connections to their keepers (`gui/keeper/`), and a kept terminal is a
//! `Pty`, a kept process a `Process`, as any other. Tabs are named by their numbers.

const std = @import("std");
const vt = @import("rstd").vt;
const Profiles = @import("Profiles.zig");
const Pty = @import("Pty.zig");
const Process = @import("../../project/Process.zig");
const Wake = Process.Wake;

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

/// A process a keeper has that this window does not.
pub const KeptProcess = struct {
    number: u32 = 0,
    kind: []const u8 = "",
    title: []const u8 = "",
    state: []const u8 = "",
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "",
};

/// What a keeper has for a window that comes.
pub const Has = struct {
    terminals: []const Kept = &.{},
    processes: []const KeptProcess = &.{},
    /// What the window before left for this one; none after a crash.
    note: []const u8 = "",
};

/// What a window that closes leaves to the next one, in one keeper.
pub const Note = struct {
    /// `Process.keeper`.
    keeper: usize = 0,
    text: []const u8 = "",
    processes: []const *Process = &.{},
};

/// One thing kept, for people.
pub const Item = struct {
    number: u32 = 0,
    /// `terminal`, `build` or `agent`; others may come.
    kind: []const u8 = "",
    title: []const u8 = "",
    command: []const u8 = "",
    folder: []const u8 = "",
    /// Seconds since 1970.
    since: i64 = 0,
    /// The exit code of a program that ended.
    exit: ?u32 = null,
};

/// A keeper of any project, and what it has.
pub const Going = struct {
    /// The name of its file in the sessions' folder.
    file: []const u8 = "",
    /// The project's folder.
    root: []const u8 = "",
    pid: u32 = 0,
    version: []const u8 = "",
    answers: bool = false,
    items: []const Item = &.{},
};

/// Whether a keeper took what it was told.
pub const Heard = enum(u8) { no, yes, out_of_memory };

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
    use: *const fn (ctx: *anyopaque, arena: Allocator, path: []const u8, root: []const u8, out: *Has) Found,
    /// From now on nothing more is kept; what is stays so.
    stop: *const fn (ctx: *anyopaque) void,
    /// Shows the terminal `number` of the last `use` in `tab`, on `screen`,
    /// as `Pty.Starter.start` a new one.
    take: *const fn (ctx: *anyopaque, gpa: Allocator, number: u32, tab: u64, screen: *vt.Screen, wake: ?Wake) Pty.Started,
    /// The process `number` of the last `use`, but for the first `out` and
    /// `errors` bytes it wrote; null where it cannot be had. It is ended
    /// with `finish`, as any other.
    take_process: *const fn (ctx: *anyopaque, gpa: Allocator, number: u32, out: u64, errors: u64, wake: ?Wake) ?*Process,
    /// Ends the process `number`, which no one took.
    drop: *const fn (ctx: *anyopaque, number: u32) void,
    /// The tabs whose terminals stay when the window closes, in `arena`.
    staying: *const fn (ctx: *anyopaque, arena: Allocator, out: *[]const u64) bool,
    /// The window closes: what is in `tabs` may end, and the rest stays, as
    /// do the processes of `notes`, which are no longer the caller's.
    leave: *const fn (ctx: *anyopaque, tabs: []const u64, notes: []const Note) void,
    /// The keepers that have a file in `folder`, in `arena`.
    everything: *const fn (ctx: *anyopaque, arena: Allocator, folder: []const u8, out: *[]const Going) bool,
    /// Ends `number`, or all for 0, in the keeper of the file `file` in
    /// `folder`.
    end: *const fn (ctx: *anyopaque, folder: []const u8, file: []const u8, number: u32) Heard,
    /// What went wrong since the last call, for the status bar; empty for
    /// nothing. It stays until the next.
    trouble: *const fn (ctx: *anyopaque) []const u8,
};

ctx: *anyopaque,
vtable: *const VTable,

pub fn use(self: Keeping, arena: Allocator, path: []const u8, root: []const u8, out: *Has) Allocator.Error!Found {
    const found = self.vtable.use(self.ctx, arena, path, root, out);
    return if (found == .out_of_memory) error.OutOfMemory else found;
}

pub fn stop(self: Keeping) void {
    self.vtable.stop(self.ctx);
}

pub fn take(self: Keeping, gpa: Allocator, number: u32, tab: u64, screen: *vt.Screen, wake: ?Wake) Pty.StartError!Pty {
    return self.vtable.take(self.ctx, gpa, number, tab, screen, wake).get();
}

pub fn takeProcess(self: Keeping, gpa: Allocator, number: u32, out: u64, errors: u64, wake: ?Wake) ?*Process {
    return self.vtable.take_process(self.ctx, gpa, number, out, errors, wake);
}

pub fn drop(self: Keeping, number: u32) void {
    self.vtable.drop(self.ctx, number);
}

pub fn staying(self: Keeping, arena: Allocator) Allocator.Error![]const u64 {
    var out: []const u64 = &.{};
    return if (self.vtable.staying(self.ctx, arena, &out)) out else error.OutOfMemory;
}

pub fn leave(self: Keeping, tabs: []const u64, notes: []const Note) void {
    self.vtable.leave(self.ctx, tabs, notes);
}

pub fn everything(self: Keeping, arena: Allocator, folder: []const u8) Allocator.Error![]const Going {
    var out: []const Going = &.{};
    return if (self.vtable.everything(self.ctx, arena, folder, &out)) out else error.OutOfMemory;
}

pub fn end(self: Keeping, folder: []const u8, file: []const u8, number: u32) Allocator.Error!bool {
    return switch (self.vtable.end(self.ctx, folder, file, number)) {
        .yes => true,
        .no => false,
        .out_of_memory => error.OutOfMemory,
    };
}

pub fn trouble(self: Keeping) []const u8 {
    return self.vtable.trouble(self.ctx);
}
