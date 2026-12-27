//! The window's connection to a keeper (#772; `Keeper.zig`), its processes
//! (`RemoteProcess.zig`), and the terminals it shows of it: each a `Pty` to the interface, whose screen the
//! thread that reads the connection makes follow the keeper's. Another
//! thread writes, so that a keeper that does not read holds up no one. When
//! the keeper goes, what it had has ended.

const std = @import("std");
const rstd = @import("rstd");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const Process = @import("../../project/Process.zig");
const Pty = @import("../../ide/terminal/Pty.zig");
const RemoteProcess = @import("RemoteProcess.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Wake = Process.Wake;
const pipe = rstd.windows.pipe;
const replay = rstd.vt.replay;
const kernel32 = rstd.win32.kernel32;

const Client = @This();

/// How long a project's window waits for an answer, and for that of a resize,
/// which each frame of a window that is dragged larger waits for.
pub const patience_ms = 5000;
const resize_ms = 200;
/// The exit code of a terminal whose keeper went.
const lost_code = 1;

const Remote = struct {
    client: *Client,
    number: u32,
    tab: u64,
    /// The interface's, drawn and written into with `lock` held.
    screen: *rstd.vt.Screen,
    lock: Io.Mutex = .init,
    wake: ?Wake,
    /// Tells of a change once until the interface looks.
    changed: rstd.pty.Shared.Changed = .{ .func = changedOf },
    /// The exit code, once `ended`.
    code: u32 = 0,
    ended: std.atomic.Value(bool) = .init(false),
    /// Set by the keeper's answer to a resize.
    sized: Io.Event = .unset,

    fn changedOf(ctx: ?*anyopaque) void {
        const self = remoteOf(ctx orelse return);
        if (self.wake) |w| w.func(w.ctx);
    }

    fn end(self: *Remote, code: u32) void {
        if (self.ended.load(.acquire)) return;
        self.code = code;
        self.ended.store(true, .release);
        self.sized.set(self.client.io);
        if (self.wake) |w| w.func(w.ctx);
    }
};

const Answer = struct { kind: wire.Kind, number: u32, bytes: [:0]u8 };

gpa: Allocator,
io: Io,
/// The session's file the keeper is of.
path: []const u8,
c: pipe.Connection,
/// The keeper's greeting; `version` is this one's string.
version: []const u8 = "",
protocol: u32 = 0,
/// For how long an answer is waited for.
patience: i64,
pid: u32 = 0,
reader: std.Thread,
writer: std.Thread,

/// Held while the lists are used, and while what came for one is given to it.
list_mutex: Io.Mutex = .init,
remotes: std.ArrayList(*Remote) = .empty,
/// Each freed by its own thread, once its process is finished with.
processes: std.ArrayList(*RemoteProcess) = .empty,

/// Of what follows, up to the next empty line.
mutex: Io.Mutex = .init,
out: std.ArrayList(u8) = .empty,
closing: bool = false,
answer: ?Answer = null,

/// Set when there is something to write, or no more to come.
ready: Io.Event = .unset,
answered: Io.Event = .unset,
/// Set as the writer ends.
written: Io.Event = .unset,
/// Set as the reader ends.
reader_done: std.atomic.Value(bool) = .init(false),
/// Set when the keeper went or was let go.
gone: std.atomic.Value(bool) = .init(false),
/// The number of the last message that asks.
ticket: u32 = 0,
/// Set once the window closes: its terminals are let go of, not ended.
leaving: bool = false,

/// On the connection `c`, which is its own from here on, for the session
/// in `path`; waits for the keeper's greeting. `patience` is for each
/// answer, in milliseconds.
pub fn open(gpa: Allocator, io: Io, path: []const u8, c: pipe.Connection, version: []const u8, patience: i64) (Allocator.Error || error{NoAnswer})!*Client {
    errdefer c.close();
    const self = try gpa.create(Client);
    errdefer gpa.destroy(self);
    const own_path = try gpa.dupe(u8, path);
    errdefer gpa.free(own_path);
    self.* = .{ .gpa = gpa, .io = io, .path = own_path, .c = c, .patience = patience, .reader = undefined, .writer = undefined };
    errdefer self.out.deinit(gpa);
    try wire.appendValue(gpa, &self.out, .greeting, 0, wire.Greeting{ .protocol = wire.protocol, .version = version, .pid = kernel32.GetCurrentProcessId() });
    self.ready.set(io);
    self.writer = std.Thread.spawn(.{}, writeAll, .{self}) catch return error.NoAnswer;
    self.reader = std.Thread.spawn(.{}, readAll, .{self}) catch {
        self.stopWriter();
        return error.NoAnswer;
    };
    errdefer if (self.answer) |a| gpa.free(a.bytes);
    errdefer self.closeThreads();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const greeting = try self.wait(.greeting, 0, wire.Greeting, arena_state.allocator()) orelse return error.NoAnswer;
    self.version = try gpa.dupe(u8, greeting.version);
    self.protocol = greeting.protocol;
    self.pid = greeting.pid;
    return self;
}

/// Lets the keeper go, after what waits to be written.
pub fn close(self: *Client) void {
    const gpa = self.gpa;
    self.closeThreads();
    for (self.remotes.items) |r| gpa.destroy(r);
    self.remotes.deinit(gpa);
    std.debug.assert(self.processes.items.len == 0);
    self.processes.deinit(gpa);
    if (self.answer) |a| gpa.free(a.bytes);
    self.out.deinit(gpa);
    gpa.free(self.version);
    gpa.free(self.path);
    self.c.close();
    gpa.destroy(self);
}

fn closeThreads(self: *Client) void {
    self.stopWriter();
    self.gone.store(true, .release);
    var done = false;
    // again until it ends, as a reader between two reads misses a cancel
    while (!done) {
        self.c.cancel();
        done = if (self.answered.waitTimeout(self.io, after(5))) |_| self.isDone() else |_| self.isDone();
    }
    self.reader.join();
}

fn isDone(self: *const Client) bool {
    return self.reader_done.load(.acquire);
}

/// Lets the writer write what waits, for a while, and ends it.
fn stopWriter(self: *Client) void {
    self.mutex.lockUncancelable(self.io);
    self.closing = true;
    self.mutex.unlock(self.io);
    self.ready.set(self.io);
    self.written.waitTimeout(self.io, after(1000)) catch {};
    while (!self.written.isSet()) {
        self.c.cancel();
        self.written.waitTimeout(self.io, after(5)) catch {};
    }
    self.writer.join();
}

fn after(ms: i64) Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn writeAll(self: *Client) void {
    defer self.written.set(self.io);
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(self.gpa);
    while (true) {
        self.ready.reset();
        self.mutex.lockUncancelable(self.io);
        std.mem.swap(std.ArrayList(u8), &chunk, &self.out);
        const last = self.closing;
        self.mutex.unlock(self.io);
        if (chunk.items.len != 0) {
            self.c.writeAll(chunk.items) catch return;
            chunk.clearRetainingCapacity();
        } else if (last) return else self.ready.waitUncancelable(self.io);
    }
}

fn readAll(self: *Client) void {
    var r: wire.Reader = .{ .gpa = self.gpa, .c = self.c };
    defer r.deinit();
    while (true) {
        const f = r.next() catch break;
        self.takeIn(f) catch break;
    }
    self.gone.store(true, .release);
    {
        self.list_mutex.lockUncancelable(self.io);
        defer self.list_mutex.unlock(self.io);
        if (!self.leaving) for (self.remotes.items) |x| x.end(lost_code);
        for (self.processes.items) |p| p.ended(.killed);
    }
    self.reader_done.store(true, .release);
    self.answered.set(self.io);
}

/// Does what `f` says; an error ends the connection.
fn takeIn(self: *Client, f: wire.Frame) !void {
    switch (f.kind) {
        .screen, .output, .sized, .ended => {},
        .out, .errors, .finished => return self.takeProcess(f),
        else => return self.takeAnswer(f),
    }
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    const r = for (self.remotes.items) |r| {
        if (r.number == f.number) break r;
        // let go of meanwhile
    } else return;
    switch (f.kind) {
        .screen, .output => {
            {
                r.lock.lockUncancelable(self.io);
                defer r.lock.unlock(self.io);
                if (f.kind == .screen) {
                    r.screen.reset();
                    r.screen.history.clear();
                }
                try replay.apply(r.screen, f.bytes);
            }
            r.changed.tell();
        },
        .sized => r.sized.set(self.io),
        .ended => {
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const e = try f.read(wire.Ended, arena_state.allocator()) orelse return error.Closed;
            r.end(e.code);
        },
        else => unreachable,
    }
}

fn takeProcess(self: *Client, f: wire.Frame) !void {
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    const p = for (self.processes.items) |p| {
        if (p.number == f.number) break p;
    } else return;
    if (f.kind != .finished) return p.took(f.bytes, f.kind == .errors);
    // its strings are the process's
    const e = try f.read(wire.Finished, p.process.arena.allocator()) orelse return error.Closed;
    p.ended(e.end);
}

fn takeAnswer(self: *Client, f: wire.Frame) Allocator.Error!void {
    const bytes = try self.gpa.dupeSentinel(u8, f.bytes, 0);
    self.mutex.lockUncancelable(self.io);
    const before = self.answer;
    self.answer = .{ .kind = f.kind, .number = f.number, .bytes = bytes };
    self.mutex.unlock(self.io);
    if (before) |a| self.gpa.free(a.bytes);
    self.answered.set(self.io);
}

/// Waits for the answer to the message `number`, a `T` in `arena`; null
/// where another one comes, or none in time.
fn wait(self: *Client, kind: wire.Kind, number: u32, comptime T: type, arena: Allocator) Allocator.Error!?T {
    const until = after(self.patience).toDeadline(self.io);
    while (true) {
        self.answered.waitTimeout(self.io, until) catch return null;
        self.answered.reset();
        self.mutex.lockUncancelable(self.io);
        const got = self.answer;
        self.answer = null;
        self.mutex.unlock(self.io);
        const a = got orelse if (self.isDone()) return null else continue;
        defer self.gpa.free(a.bytes);
        const f: wire.Frame = .{ .kind = a.kind, .number = a.number, .bytes = a.bytes };
        if (f.number != number) {
            // one that came too late: what it started is not wanted
            if (f.kind == .started) if (try f.read(wire.Started, arena)) |s| try self.push(.close, s.number, "");
            continue;
        }
        return if (f.kind == kind) f.read(T, arena) else null;
    }
}

/// `value` as a message that asks, and its answer.
fn ask(self: *Client, kind: wire.Kind, value: anytype, answer_kind: wire.Kind, comptime T: type, arena: Allocator) Allocator.Error!?T {
    self.ticket += 1;
    try self.pushValue(kind, self.ticket, value);
    return self.wait(answer_kind, self.ticket, T, arena);
}

pub fn push(self: *Client, kind: wire.Kind, number: u32, bytes: []const u8) Allocator.Error!void {
    if (self.gone.load(.acquire)) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try wire.append(self.gpa, &self.out, kind, number, bytes);
    self.ready.set(self.io);
}

fn pushValue(self: *Client, kind: wire.Kind, number: u32, value: anytype) Allocator.Error!void {
    if (self.gone.load(.acquire)) return;
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try wire.appendValue(self.gpa, &self.out, kind, number, value);
    self.ready.set(self.io);
}

/// Whether this window speaks the keeper's protocol.
pub fn speaks(self: *const Client) bool {
    return self.protocol == wire.protocol;
}

/// Becomes the project's window; what is kept, in `arena`, or null where
/// another window is there.
pub fn attach(self: *Client, arena: Allocator) Allocator.Error!?Keeping.Has {
    return self.ask(.attach, .{}, .kept, wire.Kept, arena);
}

/// Starts `p`, which has no thread yet, in the keeper with the variables
/// `env`.
pub fn run(self: *Client, p: *Process, keep: Process.Keep, env: []const Process.Variable) (Allocator.Error || std.Thread.SpawnError)!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const got = try self.ask(.run, wire.Run{
        .kind = keep.kind,
        .title = keep.title,
        .state = keep.state,
        .argv = p.argv,
        .cwd = p.cwd,
        .env = env,
        .input = p.takes_input,
        .split_errors = p.split_errors,
    }, .started, wire.Started, arena_state.allocator()) orelse return error.SystemResources;
    try self.takeOver(p, got.number, .{});
}

/// Gives `p` a thread that has the keeper's process `number`, but for what
/// it wrote already up to `from`.
pub fn takeOver(self: *Client, p: *Process, number: u32, from: wire.From) (Allocator.Error || std.Thread.SpawnError)!void {
    const r = try self.gpa.create(RemoteProcess);
    errdefer self.gpa.destroy(r);
    r.* = .{ .client = self, .number = number, .process = p };
    p.number = number;
    p.keeper = @intFromPtr(self);
    p.taken = from.out;
    p.taken_errors = from.errors;
    {
        self.list_mutex.lockUncancelable(self.io);
        defer self.list_mutex.unlock(self.io);
        try self.processes.append(self.gpa, r);
    }
    errdefer self.forgetProcess(r);
    try self.pushValue(.take, number, from);
    if (self.isDone()) r.ended(.killed);
    p.thread = try std.Thread.spawn(.{}, RemoteProcess.run, .{r});
}

pub fn forgetProcess(self: *Client, r: *RemoteProcess) void {
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    if (std.mem.findScalar(*RemoteProcess, self.processes.items, r)) |i| _ = self.processes.swapRemove(i);
}

/// Lets go of `p`, which the keeper goes on with, and frees it, once all it
/// was given is on its way.
fn leaveProcess(self: *Client, p: *Process) void {
    {
        self.list_mutex.lockUncancelable(self.io);
        defer self.list_mutex.unlock(self.io);
        for (self.processes.items) |r| if (r.process == p) r.leave();
    }
    p.finish();
}

/// Ends the process `number`, which no one here has.
pub fn drop(self: *Client, number: u32) Allocator.Error!void {
    try self.push(.close, number, "");
}

/// Starts `s` on `on.screen`.
pub fn start(self: *Client, s: *const wire.Start, screen: *rstd.vt.Screen, wake: ?Wake) Pty.StartError!Pty {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const got = try self.ask(.start, s.*, .started, wire.Started, arena_state.allocator()) orelse return error.CannotStart;
    return self.follow(got.number, s.keep.tab, screen, wake);
}

/// Shows the terminal `number` in `tab` on `screen`.
pub fn follow(self: *Client, number: u32, tab: u64, screen: *rstd.vt.Screen, wake: ?Wake) Allocator.Error!Pty {
    const r = try self.gpa.create(Remote);
    errdefer self.gpa.destroy(r);
    r.* = .{ .client = self, .number = number, .tab = tab, .screen = screen, .wake = wake };
    r.changed.ctx = r;
    {
        self.list_mutex.lockUncancelable(self.io);
        defer self.list_mutex.unlock(self.io);
        try self.remotes.append(self.gpa, r);
    }
    errdefer self.forget(r);
    try self.pushValue(.follow, number, wire.Follow{ .tab = tab });
    if (self.isDone()) r.end(lost_code);
    return .{ .ctx = r, .vtable = &vtable, .lock = .{ .io = self.io, .mutex = &r.lock } };
}

fn forget(self: *Client, r: *Remote) void {
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    if (std.mem.findScalar(*Remote, self.remotes.items, r)) |i| _ = self.remotes.swapRemove(i);
}

/// Whether the terminal `number` is shown here.
pub fn shows(self: *Client, number: u32) bool {
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    for (self.remotes.items) |r| if (r.number == number) return true;
    return false;
}

/// Appends to `out` the tabs whose terminals stay when the window closes;
/// all of them where the keeper does not say.
pub fn staying(self: *Client, arena: Allocator, out: *std.ArrayList(u64)) Allocator.Error!void {
    if (self.isDone()) return;
    const ending = if (try self.ask(.ending, .{}, .tabs, wire.Tabs, arena)) |t| t.list else &.{};
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    for (self.remotes.items) |r| {
        if (r.ended.load(.acquire) or std.mem.findScalar(u64, ending, r.tab) != null) continue;
        try out.append(arena, r.tab);
    }
}

/// The window closes: what is in `tabs` may end, and `processes` are the
/// next window's, for which `note` is. From here on the terminals are let go
/// of as they are closed.
pub fn leave(self: *Client, tabs: []const u64, note: []const u8, processes: []const *Process) void {
    for (processes) |p| self.leaveProcess(p);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    // without an answer all stays
    _ = self.ask(.leave, wire.Leave{ .tabs = tabs, .note = note }, .left, wire.Tabs, arena_state.allocator()) catch {};
    self.list_mutex.lockUncancelable(self.io);
    defer self.list_mutex.unlock(self.io);
    self.leaving = true;
}

const vtable: Pty.VTable = .{ .take = take, .write = write, .resize = resize, .exitCode = exitCode, .kill = kill, .close = closeRemote, .setColors = setColors };

fn remoteOf(ctx: *anyopaque) *Remote {
    return @ptrCast(@alignCast(ctx));
}

fn take(ctx: *anyopaque, _: Allocator, _: *std.ArrayList(u8)) bool {
    _ = remoteOf(ctx).changed.take();
    return true;
}

fn write(ctx: *anyopaque, bytes: []const u8) bool {
    const r = remoteOf(ctx);
    r.client.push(.input, r.number, bytes) catch return false;
    return true;
}

fn resize(ctx: *anyopaque, size: Pty.Size) void {
    const r = remoteOf(ctx);
    const self = r.client;
    if (r.ended.load(.acquire)) return;
    r.sized.reset();
    self.pushValue(.resize, r.number, wire.Size{ .columns = size.columns, .rows = size.rows }) catch return;
    if (r.sized.waitTimeout(self.io, after(resize_ms))) |_| return else |_| {}
    // the screen gets its size before what was written for the old one is
    // here, so it is to be sent anew
    self.pushValue(.follow, r.number, wire.Follow{ .tab = r.tab }) catch {};
}

fn exitCode(ctx: *anyopaque) ?u32 {
    const r = remoteOf(ctx);
    return if (r.ended.load(.acquire)) r.code else null;
}

fn kill(ctx: *anyopaque) void {
    const r = remoteOf(ctx);
    r.client.push(.kill, r.number, "") catch {};
}

fn closeRemote(ctx: *anyopaque) void {
    const r = remoteOf(ctx);
    const self = r.client;
    self.forget(r);
    if (!self.leaving) self.push(.close, r.number, "") catch {};
    self.gpa.destroy(r);
}

fn setColors(ctx: *anyopaque, colors: *const rstd.vt.Screen.Colors) bool {
    const r = remoteOf(ctx);
    r.client.pushValue(.colors, r.number, colors.*) catch return false;
    return true;
}

// What any window can ask of any keeper.

/// What is kept, in `arena`; null where the keeper does not say.
pub fn list(self: *Client, arena: Allocator) Allocator.Error!?[]const wire.Item {
    const got = try self.ask(.list, .{}, .list, wire.Listed, arena) orelse return null;
    return got.list;
}

/// Ends the terminal or process `number`, or all for 0, and waits until it
/// has; whether that was answered.
pub fn end(self: *Client, number: u32) Allocator.Error!bool {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    try self.push(.end, number, "");
    return try self.wait(.list, 0, wire.Listed, arena_state.allocator()) != null;
}
