//! The processes behind a stub, a program on another Windows machine that
//! debugs there (#766), one connection at a time: `Machines`'s fourth side.
//! It is made by the first launch or attach and closed once nothing is
//! debugged through it.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("../types.zig");
const Access = @import("../Access.zig");
const Conn = @import("Conn.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const demon = riptide.debug.demon;
const Handle = types.Handle;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const Stub = @This();

pub const Address = Conn.Address;
pub const Sink = Conn.Sink;
pub const Refused = Conn.Refused;

gpa: Allocator,
io: Io,
access: Access,
conn: ?*Conn = null,
/// The connections made so far.
count: u32 = 0,

pub fn init(gpa: Allocator, io: Io) Stub {
    return .{ .gpa = gpa, .io = io, .access = .{ .io = io } };
}

pub fn deinit(s: *Stub) void {
    if (s.conn) |c| c.close();
}

/// Whether there is a connection.
pub fn has(s: *const Stub) bool {
    return s.conn != null;
}

/// The connection to `address`, there already or made; null where there is
/// none, with `refused` saying why.
fn connect(s: *Stub, arena: Allocator, address: Address, sink: Sink, refused: *Refused) Allocator.Error!?*Conn {
    if (s.conn) |c| {
        if (c.isAt(address.text)) return c;
        refused.why = try arena.print("programs are debugged through the stub at {s}, one stub at a time", .{c.address});
        return null;
    }
    s.count += 1;
    const c = try Conn.open(s.gpa, s.io, arena, s.count, address, sink, refused) orelse return null;
    s.access.lock.lockUncancelable(s.io);
    defer s.access.lock.unlock(s.io);
    s.conn = c;
    return c;
}

/// Starts a program there, whose output comes to the sink with `id`; its
/// process ID, or null, with `refused` saying why.
pub fn launch(s: *Stub, arena: Allocator, address: Address, sink: Sink, params: demon.link.messages.Launch, id: u64, refused: *Refused) Allocator.Error!?u32 {
    const c = try s.connect(arena, address, sink, refused) orelse return null;
    defer s.closeIfOver();
    return c.launch(arena, params, id, refused);
}

/// Attaches to a process there; whether it did, with `refused` saying why
/// not.
pub fn attach(s: *Stub, arena: Allocator, address: Address, sink: Sink, pid: u32, refused: *Refused) Allocator.Error!bool {
    const c = try s.connect(arena, address, sink, refused) orelse return false;
    defer s.closeIfOver();
    return c.attach(arena, pid, refused);
}

/// The processes that run there, in `arena`; null, with `refused` saying
/// why.
pub fn processes(s: *Stub, arena: Allocator, address: Address, sink: Sink, refused: *Refused) Allocator.Error!?[]const demon.ProcessInfo {
    const c = try s.connect(arena, address, sink, refused) orelse return null;
    defer s.closeIfOver();
    return c.listed(arena, refused);
}

/// Keeps where the image of a program started or attached to may be on this
/// machine; empty for not known.
pub fn addImage(s: *Stub, path: []const u8) Allocator.Error!void {
    if (s.conn) |c| try c.addImage(path);
}

/// Those kept.
pub fn images(s: *const Stub) []const []const u8 {
    return if (s.conn) |c| c.images.items else &.{};
}

fn closeIfOver(s: *Stub) void {
    const c = s.conn orelse return;
    if (!c.isOver()) return;
    {
        s.access.lock.lockUncancelable(s.io);
        defer s.access.lock.unlock(s.io);
        s.conn = null;
    }
    c.close();
}

/// Whether the connection is lost and what was behind it is still to be
/// said gone, which the next runs do.
pub fn isLost(s: *const Stub) bool {
    return if (s.conn) |c| c.isLost() else false;
}

/// The connection of `h`, from the control thread or the lock held.
fn of(s: *const Stub, h: Handle) ?*Conn {
    const c = s.conn orelse return null;
    return if (types.stubConnection(h) == c.number) c else null;
}

pub fn kill(s: *Stub, process: Handle, exit_code: u32) bool {
    const c = s.of(process) orelse return false;
    return c.kill(process, exit_code);
}

pub fn detach(s: *Stub, process: Handle) Allocator.Error!bool {
    const c = s.of(process) orelse return false;
    return c.detach(process);
}

pub fn run(s: *Stub, arena: Allocator, ctrls: demon.RunCtrls) Allocator.Error![]demon.Event {
    const c = s.conn orelse return &.{};
    defer s.closeIfOver();
    return c.run(arena, ctrls);
}

/// Whether what is debugged there is asked to stop.
pub fn halt(s: *Stub) bool {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.conn orelse return false;
    return c.halt();
}

pub fn read(s: *Stub, process: Handle, vaddr: u64, dst: []u8) u64 {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(process) orelse return 0;
    return if (s.access.may()) c.read(process, vaddr, dst) else 0;
}

pub fn write(s: *Stub, process: Handle, vaddr: u64, src: []const u8) bool {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(process) orelse return false;
    return s.access.may() and c.write(process, vaddr, src);
}

pub fn nextReadable(s: *Stub, process: Handle, vaddr: u64) ?demon.Range {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(process) orelse return null;
    return if (s.access.may()) c.nextReadable(process, vaddr) else null;
}

pub fn readRegs(s: *Stub, thread: Handle, dst: *RegBlock) Allocator.Error!bool {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(thread) orelse return false;
    return s.access.may() and try c.readRegs(thread, dst);
}

pub fn writeRegs(s: *Stub, thread: Handle, src: *const RegBlock) Allocator.Error!bool {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(thread) orelse return false;
    return s.access.may() and try c.writeRegs(thread, src);
}

pub fn moduleTlsVaddr(s: *Stub, thread: Handle, module: Handle) ?u64 {
    s.access.lock.lockSharedUncancelable(s.io);
    defer s.access.lock.unlockShared(s.io);
    const c = s.of(thread) orelse return null;
    return if (s.access.may()) c.moduleTlsVaddr(thread, module) else null;
}
