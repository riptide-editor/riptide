//! `riptide keep FILE FOLDER` (#772; `docs/design.md`, "What runs: the
//! keeper"): the process that has a project's terminals, builds and agents, so
//! that they go on when its window closes. It takes connections on a pipe of its user's
//! alone, one of which is the project's window (`attach`); the others ask
//! what is kept, and end it. It ends by itself once it has nothing and no
//! window.
//!
//! Each connection has a thread that reads it and answers. The window's has
//! another that writes, since what terminals write comes unasked: it
//! gathers that (`gather`) only when all before it was taken.

const std = @import("std");
const rstd = @import("rstd");
const Held = @import("Held.zig");
const HeldProcess = @import("HeldProcess.zig");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const place = @import("place.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const console = rstd.win32.system.console;
const kernel32 = rstd.win32.kernel32;
const pipe = rstd.windows.pipe;

const Keeper = @This();

/// How long it waits for the window that started it.
const first_wait_s = 60;

const Conn = struct {
    owner: *Keeper,
    c: pipe.Connection,
    thread: std.Thread = undefined,
    /// Set as its thread ends; under the owner's `mutex`.
    done: bool = false,
};

gpa: Allocator,
io: Io,
version: []const u8,
/// The project's folder.
root: []const u8,
server: *pipe.Server,
mutex: Io.Mutex = .init,
/// All below but `bell` and `over` is under `mutex`.
conns: std.ArrayList(*Conn) = .empty,
window: ?*Conn = null,
/// Whether the window's writer is to go on.
writing: bool = false,
held: std.ArrayList(*Held) = .empty,
processes: std.ArrayList(*HeldProcess) = .empty,
/// What the last window left for the next.
note: []const u8 = "",
next: u32 = 1,
/// What waits to be written to the window.
out: std.ArrayList(u8) = .empty,
/// Rung when there may be something for the window, and as it goes.
bell: Io.Event = .unset,
/// Set when there is nothing left to be here for.
over: Io.Event = .unset,

/// Runs one until it is over; returns the program's exit code.
pub fn run(gpa: Allocator, io: Io, path: []const u8, root: []const u8, version: []const u8) !u8 {
    // a parent that ignores Ctrl+C hands that on, and so would this
    _ = kernel32.SetConsoleCtrlHandler(null, 0);
    var random: [16]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    const name = "riptide-keep-".* ++ hex;
    const server = try pipe.Server.create(gpa, &name);
    const pid = kernel32.GetCurrentProcessId();
    var self: Keeper = .{ .gpa = gpa, .io = io, .version = version, .root = root, .server = server };
    place.write(gpa, io, path, .{ .pipe = &name, .pid = pid, .version = version, .folder = root }) catch |err| {
        server.destroy(gpa);
        return err;
    };
    const acceptor = std.Thread.spawn(.{}, acceptAll, .{&self}) catch |err| {
        place.remove(gpa, io, path, pid);
        server.destroy(gpa);
        return err;
    };
    self.over.waitTimeout(io, .{ .duration = .{ .raw = .fromSeconds(first_wait_s), .clock = .awake } }) catch {};
    while (!self.isOver()) self.over.waitUncancelable(io);
    // before the pipe goes, so that no one finds a file without one
    place.remove(gpa, io, path, pid);
    server.stop();
    acceptor.join();
    self.endAll();
    server.destroy(gpa);
    return 0;
}

/// Whether nothing is kept and no one is here; `over` is reset if not.
fn isOver(self: *Keeper) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.over.reset();
    return self.isEmpty();
}

fn isEmpty(self: *const Keeper) bool {
    if (self.held.items.len != 0 or self.processes.items.len != 0 or self.window != null) return false;
    for (self.conns.items) |c| if (!c.done) return false;
    return true;
}

fn endAll(self: *Keeper) void {
    // no one changes the list now
    for (self.conns.items) |c| endConn(c);
    self.conns.deinit(self.gpa);
    for (self.held.items) |h| h.end();
    self.held.deinit(self.gpa);
    for (self.processes.items) |p| p.finish();
    self.processes.deinit(self.gpa);
    self.gpa.free(self.note);
    self.out.deinit(self.gpa);
}

fn acceptAll(self: *Keeper) void {
    while (true) {
        const c = (self.server.accept() catch return) orelse return;
        self.add(c) catch c.close();
        self.reap();
    }
}

fn add(self: *Keeper, c: pipe.Connection) (Allocator.Error || std.Thread.SpawnError)!void {
    const conn = try self.gpa.create(Conn);
    errdefer self.gpa.destroy(conn);
    conn.* = .{ .owner = self, .c = c };
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    try self.conns.ensureUnusedCapacity(self.gpa, 1);
    conn.thread = try std.Thread.spawn(.{}, serve, .{conn});
    self.conns.appendAssumeCapacity(conn);
}

/// Frees the connections that ended.
fn reap(self: *Keeper) void {
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const conn = for (self.conns.items, 0..) |c, i| {
            if (c.done) break self.conns.swapRemove(i);
        } else null;
        self.mutex.unlock(self.io);
        endConn(conn orelse return);
    }
}

/// Ends `conn`'s thread and frees it, once it is out of the list or no one
/// uses that.
fn endConn(conn: *Conn) void {
    const self = conn.owner;
    // again until it ends, as a thread between two reads misses a cancel
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const done = conn.done;
        if (!done) conn.c.cancel();
        self.mutex.unlock(self.io);
        if (done) break;
        self.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    conn.thread.join();
    self.gpa.destroy(conn);
}

fn serve(conn: *Conn) void {
    const self = conn.owner;
    var reader: wire.Reader = .{ .gpa = self.gpa, .c = conn.c };
    defer reader.deinit();
    self.talk(conn, &reader) catch {};
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    conn.c.close();
    conn.done = true;
    if (self.isEmpty()) self.over.set(self.io);
}

const TalkError = wire.Reader.Error;

/// Answers what comes until the other end goes.
fn talk(self: *Keeper, conn: *Conn, reader: *wire.Reader) TalkError!void {
    try self.sendValue(conn, .greeting, 0, wire.Greeting{ .protocol = wire.protocol, .version = self.version, .pid = kernel32.GetCurrentProcessId() });
    while (true) {
        const f = try reader.next();
        switch (f.kind) {
            .greeting => {},
            .list => try self.sendList(conn, f.number),
            .end => {
                self.endKept(f.number);
                try self.sendList(conn, 0);
            },
            .attach => return self.serveWindow(conn, reader, f.number),
            else => return,
        }
    }
}

fn send(self: *Keeper, conn: *Conn, kind: wire.Kind, number: u32, bytes: []const u8) TalkError!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.gpa);
    try wire.append(self.gpa, &out, kind, number, bytes);
    conn.c.writeAll(out.items) catch return error.Closed;
}

fn sendValue(self: *Keeper, conn: *Conn, kind: wire.Kind, number: u32, value: anytype) TalkError!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.gpa);
    try wire.appendValue(self.gpa, &out, kind, number, value);
    conn.c.writeAll(out.items) catch return error.Closed;
}

fn sendList(self: *Keeper, conn: *Conn, number: u32) TalkError!void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    try self.sendValue(conn, .list, number, try self.listed(arena_state.allocator()));
}

fn listed(self: *Keeper, arena: Allocator) Allocator.Error!wire.Listed {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const out = try arena.alloc(wire.Item, self.held.items.len + self.processes.items.len);
    for (out[0..self.held.items.len], self.held.items) |*to, h| {
        to.* = h.item();
        // it may go meanwhile
        inline for (.{ "title", "command", "folder" }) |field| @field(to, field) = try arena.dupe(u8, @field(to, field));
    }
    for (out[self.held.items.len..], self.processes.items) |*to, p| to.* = try p.item(arena);
    return .{ .list = out };
}

/// Ends what the window lets go of, and forgets it.
fn close(self: *Keeper, number: u32) void {
    if (self.remove(&self.held, number)) |h| h.end();
    if (self.remove(&self.processes, number)) |p| p.finish();
}

/// Takes `number` out of `list`; null for none.
fn remove(self: *Keeper, list: anytype, number: u32) ?@typeInfo(@TypeOf(list.items)).pointer.child {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (list.items, 0..) |x, i| if (x.kept.number == number) return list.orderedRemove(i);
    return null;
}

/// Ends the terminal or process `number`, or all for 0. One that the window
/// shows ends there as if by itself.
fn endKept(self: *Keeper, number: u32) void {
    self.endProcesses(number);
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const gone = for (self.held.items, 0..) |h, i| {
            if (number != 0 and h.kept.number != number) continue;
            if (!h.shown) break self.held.orderedRemove(i);
            h.pty.kill();
        } else null;
        self.mutex.unlock(self.io);
        const h = gone orelse return;
        h.end();
    }
}

fn endProcesses(self: *Keeper, number: u32) void {
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const gone = for (self.processes.items, 0..) |p, i| {
            if (number != 0 and p.kept.number != number) continue;
            if (!p.shown) break self.processes.orderedRemove(i);
            p.stop();
        } else null;
        self.mutex.unlock(self.io);
        const p = gone orelse return;
        p.finish();
    }
}

// The project's window.

/// From `attach` on; `number` is that message's.
fn serveWindow(self: *Keeper, conn: *Conn, reader: *wire.Reader, number: u32) TalkError!void {
    if (!self.isFree(conn)) return self.send(conn, .refused, number, "");
    defer self.detach();
    var done: Io.Event = .unset;
    const writer = std.Thread.spawn(.{}, writeAll, .{ self, conn, &done }) catch return;
    defer {
        self.stopWriter();
        // again until it ends, as one between two writes misses a cancel
        while (!done.isSet()) {
            conn.c.cancel();
            done.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } }) catch {};
        }
        writer.join();
    }
    try self.answerKept(number);
    while (true) {
        const f = try reader.next();
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        try self.command(f, arena_state.allocator());
    }
}

/// Takes `conn` as the window, unless there is one.
fn isFree(self: *Keeper, conn: *Conn) bool {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.window != null) return false;
    self.window = conn;
    self.writing = true;
    self.out.clearRetainingCapacity();
    return true;
}

fn stopWriter(self: *Keeper) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.writing = false;
    self.bell.set(self.io);
}

/// The window is gone: what it had goes on unseen.
fn detach(self: *Keeper) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    self.window = null;
    for (self.held.items) |h| h.hide();
    for (self.processes.items) |p| p.hide();
}

fn answerKept(self: *Keeper, number: u32) Allocator.Error!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try arena.alloc(Keeping.Kept, self.held.items.len);
    for (list, self.held.items) |*to, h| to.* = h.kept;
    const processes = try arena.alloc(Keeping.KeptProcess, self.processes.items.len);
    for (processes, self.processes.items) |*to, p| to.* = p.kept;
    try wire.appendValue(self.gpa, &self.out, .kept, number, wire.Kept{ .terminals = list, .processes = processes, .note = self.note });
    // after a crash of this window it would be wrong
    self.gpa.free(self.note);
    self.note = "";
    self.bell.set(self.io);
}

fn command(self: *Keeper, f: wire.Frame, arena: Allocator) TalkError!void {
    switch (f.kind) {
        .start => {
            const s = try f.read(wire.Start, arena) orelse return error.Closed;
            return self.start(f.number, &s);
        },
        .run => {
            const r = try f.read(wire.Run, arena) orelse return error.Closed;
            return self.startProcess(f.number, &r);
        },
        .close => return self.close(f.number),
        .ending => {
            const tabs = try self.ending(arena);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            try wire.appendValue(self.gpa, &self.out, .tabs, f.number, wire.Tabs{ .list = tabs });
            return self.bell.set(self.io);
        },
        .leave => {
            const l = try f.read(wire.Leave, arena) orelse return error.Closed;
            try self.leave(l.tabs);
            const note = try self.gpa.dupe(u8, l.note);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.gpa.free(self.note);
            self.note = note;
            try wire.append(self.gpa, &self.out, .left, f.number, "");
            return self.bell.set(self.io);
        },
        else => {},
    }
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    for (self.processes.items) |p| if (p.kept.number == f.number) return self.commandProcess(p, f, arena);
    const h = for (self.held.items) |h| {
        if (h.kept.number == f.number) break h;
    } else return;
    switch (f.kind) {
        .follow => {
            const to = try f.read(wire.Follow, arena) orelse return error.Closed;
            h.show(to.tab);
        },
        .input => try h.input(f.bytes),
        .resize => {
            const size = try f.read(wire.Size, arena) orelse return error.Closed;
            h.pty.resize(.{ .columns = std.math.clamp(size.columns, 1, 1000), .rows = std.math.clamp(size.rows, 1, 1000) });
            h.sized = true;
        },
        .colors => {
            const colors = try f.read(rstd.vt.Screen.Colors, arena) orelse return error.Closed;
            h.setColors(colors);
        },
        .kill => h.pty.kill(),
        else => {},
    }
    self.bell.set(self.io);
}

/// Starts a terminal, which the window is told of before it is shown.
fn start(self: *Keeper, ticket: u32, s: *const wire.Start) Allocator.Error!void {
    // only this thread counts
    const number = self.next;
    const h: ?*Held = Held.start(self.gpa, self.io, number, s, .{ .ctx = self, .func = wake }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotStart, error.BadStart => null,
    };
    errdefer if (h) |x| x.end();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    defer self.bell.set(self.io);
    const new = h orelse return wire.append(self.gpa, &self.out, .refused, ticket, "");
    try self.held.ensureUnusedCapacity(self.gpa, 1);
    try wire.appendValue(self.gpa, &self.out, .started, ticket, wire.Started{ .number = number });
    self.next += 1;
    new.show(s.keep.tab);
    self.held.appendAssumeCapacity(new);
}

/// `f` for `p`, with `mutex` held.
fn commandProcess(self: *Keeper, p: *HeldProcess, f: wire.Frame, arena: Allocator) TalkError!void {
    switch (f.kind) {
        .take => p.show(try f.read(wire.From, arena) orelse return error.Closed),
        .input => try p.input(f.bytes),
        .close_input => p.closeInput(),
        .kill => p.stop(),
        else => {},
    }
    self.bell.set(self.io);
}

fn startProcess(self: *Keeper, ticket: u32, r: *const wire.Run) Allocator.Error!void {
    const number = self.next;
    const p: ?*HeldProcess = HeldProcess.start(self.gpa, self.io, number, r, .{ .ctx = self, .func = wake }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    errdefer if (p) |x| x.finish();
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    defer self.bell.set(self.io);
    const new = p orelse return wire.append(self.gpa, &self.out, .refused, ticket, "");
    try self.processes.ensureUnusedCapacity(self.gpa, 1);
    try wire.appendValue(self.gpa, &self.out, .started, ticket, wire.Started{ .number = number });
    self.next += 1;
    self.processes.appendAssumeCapacity(new);
}

/// The tabs whose terminals have nothing running in them, in `arena`.
fn ending(self: *Keeper, arena: Allocator) Allocator.Error![]const u64 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    var out: std.ArrayList(u64) = .empty;
    for (self.held.items) |h| if (h.shown and try h.isIdle()) try out.append(arena, h.kept.keep.tab);
    return out.items;
}

/// Ends the terminals in `tabs` in which still nothing runs.
fn leave(self: *Keeper, tabs: []const u64) Allocator.Error!void {
    while (true) {
        self.mutex.lockUncancelable(self.io);
        const gone = for (self.held.items, 0..) |h, i| {
            if (!h.shown or std.mem.findScalar(u64, tabs, h.kept.keep.tab) == null) continue;
            if (h.isIdle() catch false) break self.held.orderedRemove(i);
        } else null;
        self.mutex.unlock(self.io);
        const h = gone orelse return;
        h.end();
    }
}

/// Appends to `chunk` what the window is to have, with `mutex` held;
/// whether to ask again soon.
fn gather(self: *Keeper, chunk: *std.ArrayList(u8)) Allocator.Error!bool {
    var again = false;
    for (self.held.items) |h| if (try h.gather(chunk)) {
        again = true;
    };
    for (self.processes.items) |p| try p.gather(chunk);
    return again;
}

/// Told by the threads of a terminal or process.
fn wake(ctx: ?*anyopaque) void {
    const self: *Keeper = @ptrCast(@alignCast(ctx orelse return));
    self.bell.set(self.io);
}

/// Writes to the window until it goes.
fn writeAll(self: *Keeper, conn: *Conn, done: *Io.Event) void {
    defer done.set(self.io);
    var chunk: std.ArrayList(u8) = .empty;
    defer chunk.deinit(self.gpa);
    while (true) {
        self.bell.reset();
        self.mutex.lockUncancelable(self.io);
        if (!self.writing) return self.mutex.unlock(self.io);
        std.mem.swap(std.ArrayList(u8), &chunk, &self.out);
        var again = false;
        var failed = false;
        if (self.gather(&chunk)) |more| again = more else |_| failed = true;
        self.mutex.unlock(self.io);
        // its reader ends with it, and the window sees the pipe close
        if (failed) return conn.c.cancel();
        if (chunk.items.len != 0) {
            conn.c.writeAll(chunk.items) catch return;
            if (chunk.capacity > most_kept) chunk.clearAndFree(self.gpa) else chunk.clearRetainingCapacity();
            continue;
        }
        if (again) {
            self.bell.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
        } else self.bell.waitUncancelable(self.io);
    }
}

/// The most memory that stays with the writer between two messages.
const most_kept = 1 << 20;

test {
    _ = @import("idle.zig");
    _ = @import("wire.zig");
}
