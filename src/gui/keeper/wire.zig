//! What the window and its keeper say to each other (#772; `docs/design.md`,
//! "The protocol"): messages of a length, a kind, a number and their
//! content, which is ZON of a plain struct or bytes as they are.

const std = @import("std");
const rstd = @import("rstd");
const Process = @import("../../project/Process.zig");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const written = @import("../../ide/saved/written.zig");

const Allocator = std.mem.Allocator;
const Connection = rstd.windows.pipe.Connection;

/// Of all kinds but those that never change.
pub const protocol = 2;

pub const Kind = enum(u8) {
    // What never changes, so that any window can deal with any keeper.

    /// The first message of each side: `Greeting`.
    greeting = 1,
    /// Asks what is kept, and the answer: `Listed`.
    list = 2,
    /// Ends the one of its number, or all for 0; answered by `list`.
    end = 3,

    // From the window. One that asks has a number of its own, which the
    // answer has too; the others have the number of a terminal or process.

    /// This is the project's window: answered by `kept`, or `refused`.
    attach = 16,
    /// `Start`; answered by `started`, or `refused`.
    start = 17,
    /// `Follow`: the terminal is shown, and its `screen` is to come, and
    /// what follows on it.
    follow = 18,
    /// Bytes for the program.
    input = 19,
    /// `Size`; answered by `sized` after the output it made.
    resize = 20,
    /// `Colors`, for what the program asks.
    colors = 21,
    /// Ends the program, whose end is told.
    kill = 22,
    /// Ends the program and forgets it.
    close = 23,
    /// Asks for the terminals that would end now if the window closed.
    ending = 24,
    /// `Leave`: the window closes; answered by `left`.
    leave = 25,
    /// `Run`; answered by `started`, or `refused`.
    run = 26,
    /// No more is to come for the process.
    close_input = 27,
    /// `From`: the window has the process, and what it wrote is to come.
    take = 28,

    // From the keeper.

    /// `Kept`.
    kept = 64,
    /// `Started`.
    started = 65,
    refused = 66,
    /// The screen anew, and what was done to it since, as `rstd.vt.replay` has it.
    screen = 67,
    output = 68,
    sized = 69,
    /// `Ended`; its last output came before.
    ended = 70,
    /// `Tabs`, for `ending`.
    tabs = 71,
    left = 72,
    /// What a process wrote, and on its error output where that is apart.
    out = 73,
    errors = 74,
    /// `Finished`; its last output came before.
    finished = 75,
    _,
};

pub const Greeting = struct { protocol: u32 = 0, version: []const u8 = "", pid: u32 = 0 };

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
pub const Listed = struct { list: []const Item = &.{} };

pub const Size = struct { columns: u16 = 80, rows: u16 = 24 };

pub const Start = struct {
    keep: Keeping.Keep = .{},
    command: []const u8 = "",
    cwd: []const u8 = "",
    /// What the tab adds to the environment.
    env: []const Keeping.Var = &.{},
    /// The window's own environment.
    base: []const Keeping.Var = &.{},
    size: Size = .{},
    /// What is on the screen already (`rstd.vt.replay`).
    screen: []const u8 = "",
};

pub const Follow = struct { tab: u64 = 0 };
pub const Started = struct { number: u32 = 0 };
pub const Ended = struct { code: u32 = 0 };
pub const Tabs = struct { list: []const u64 = &.{} };
pub const Kept = Keeping.Has;

/// A process without a terminal, as `Process.start` has it.
pub const Run = struct {
    kind: []const u8 = "",
    title: []const u8 = "",
    state: []const u8 = "",
    argv: []const []const u8 = &.{},
    cwd: []const u8 = "",
    env: []const Process.Variable = &.{},
    input: bool = false,
    split_errors: bool = false,
};
/// What the window has already of what a process wrote.
pub const From = struct { out: u64 = 0, errors: u64 = 0 };
pub const Finished = struct { end: Process.End = .killed };
pub const Leave = struct {
    /// The tabs whose terminals may end if still nothing runs in them.
    tabs: []const u64 = &.{},
    /// For the next window (`Keeping.Has.note`).
    note: []const u8 = "",
};

pub const Frame = struct {
    kind: Kind,
    number: u32,
    /// In the `Reader`'s memory, until its next frame, with a 0 after it.
    bytes: [:0]const u8,

    /// The struct it is the text of, in `arena`; null where it cannot be read.
    pub fn read(self: Frame, comptime T: type, arena: Allocator) Allocator.Error!?T {
        return written.read(T, arena, self.bytes) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unreadable => null,
        };
    }
};

const head = 9;
/// The most a message has: a long history's screen is far less.
const max_len = 1 << 28;

pub fn append(gpa: Allocator, out: *std.ArrayList(u8), kind: Kind, number: u32, bytes: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, head + bytes.len);
    var h: [head]u8 = undefined;
    std.mem.writeInt(u32, h[0..4], @intCast(bytes.len), .little);
    h[4] = @backingInt(kind);
    std.mem.writeInt(u32, h[5..9], number, .little);
    out.appendSliceAssumeCapacity(&h);
    out.appendSliceAssumeCapacity(bytes);
}

/// `append` with `value`'s text.
pub fn appendValue(gpa: Allocator, out: *std.ArrayList(u8), kind: Kind, number: u32, value: anytype) Allocator.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try append(gpa, out, kind, number, try written.write(arena_state.allocator(), value));
}

/// Reads the messages of a connection, on one thread.
pub const Reader = struct {
    gpa: Allocator,
    c: Connection,
    buf: std.ArrayList(u8) = .empty,
    /// Of `buf`: where the next message begins.
    at: usize = 0,

    pub const Error = Allocator.Error || error{
        /// The connection ended, or what came is no message.
        Closed,
    };

    pub fn deinit(self: *Reader) void {
        self.buf.deinit(self.gpa);
    }

    /// Waits for the next message.
    pub fn next(self: *Reader) Error!Frame {
        self.buf.replaceRangeAssumeCapacity(0, self.at, &.{});
        self.at = 0;
        // one long message does not keep its memory
        if (self.buf.items.len == 0 and self.buf.capacity > 1 << 20) self.buf.clearAndFree(self.gpa);
        try self.fill(head);
        const len = std.mem.readInt(u32, self.buf.items[0..4], .little);
        if (len > max_len) return error.Closed;
        const kind: Kind = @fromBackingInt(self.buf.items[4]);
        const number = std.mem.readInt(u32, self.buf.items[5..9], .little);
        const end = head + @as(usize, len);
        try self.fill(end);
        // the 0 after it is put where the next message has its first byte
        self.at = end;
        try self.buf.ensureUnusedCapacity(self.gpa, 1);
        if (self.buf.items.len > end) {
            self.buf.insertAssumeCapacity(end, 0);
            self.at = end + 1;
        } else self.buf.allocatedSlice()[end] = 0;
        return .{ .kind = kind, .number = number, .bytes = self.buf.allocatedSlice()[head..end :0] };
    }

    fn fill(self: *Reader, n: usize) Error!void {
        while (self.buf.items.len < n) {
            try self.buf.ensureTotalCapacity(self.gpa, @max(n + 1, self.buf.items.len + 8192));
            const got = self.c.read(self.buf.unusedCapacitySlice()) catch return error.Closed;
            self.buf.items.len += got;
        }
    }
};

test {
    _ = @import("_test/wire.zig");
}
