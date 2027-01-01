//! The target behind a gdb server (#820), one at a time: `Machines`'s third
//! side. As with the local ones, only the control thread reads and writes it
//! while it handles messages.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("../types.zig");
const Access = @import("../Access.zig");
const Conn = @import("Conn.zig");
const Start = @import("Start.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const demon = riptide.debug.demon;
const Handle = types.Handle;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const Remote = @This();

pub const Params = Conn.Params;
pub const pid = Conn.pid;

const page_size = 4096;

gpa: Allocator,
io: Io,
access: Access,
conn: ?*Conn = null,
/// The command that started its server, if one did; the control thread's.
start: ?Start = null,
/// The connections made so far.
count: u32 = 0,
halt_asked: std.atomic.Value(bool) = .init(false),

pub fn init(gpa: Allocator, io: Io) Remote {
    return .{ .gpa = gpa, .io = io, .access = .{ .io = io } };
}

pub fn deinit(r: *Remote) void {
    if (r.conn) |c| c.close();
    r.endStart();
}

/// The command ends with what it started.
fn endStart(r: *Remote) void {
    if (r.start) |s| s.end();
    r.start = null;
}

pub fn accessBegin(r: *Remote) void {
    r.access.begin();
}

pub fn accessEnd(r: *Remote) void {
    r.access.end();
    r.halt_asked.store(false, .release);
}

/// Whether there is a target.
pub fn has(r: *const Remote) bool {
    return r.conn != null;
}

/// The process of a new connection; null where there is none, `why` saying
/// what for, in `arena`. `p.start` is its own from then on.
pub fn connect(r: *Remote, arena: Allocator, p: Params, why: *[]const u8) Allocator.Error!?Handle {
    if (r.conn != null) {
        why.* = "another gdb target is debugged";
        if (p.start) |s| s.end();
        return null;
    }
    r.count += 1;
    r.start = p.start;
    errdefer r.endStart();
    const c = try Conn.open(r.gpa, r.io, arena, r.count, p, why) orelse {
        r.endStart();
        return null;
    };
    r.access.lock.lockUncancelable(r.io);
    defer r.access.lock.unlock(r.io);
    r.conn = c;
    return c.processHandle();
}

/// The target of `h`, from the control thread.
fn of(r: *Remote, h: Handle) ?*Conn {
    const c = r.conn orelse return null;
    return if (c.gen == h.gen) c else null;
}

pub fn kill(r: *Remote, process: Handle) bool {
    const c = r.of(process) orelse return false;
    c.kill();
    return true;
}

pub fn detach(r: *Remote, process: Handle) bool {
    const c = r.of(process) orelse return false;
    c.detach();
    if (r.start) |s| s.letGo();
    r.start = null;
    return true;
}

pub fn run(r: *Remote, arena: Allocator, ctrls: demon.RunCtrls) Allocator.Error![]demon.Event {
    const c = r.conn orelse return &.{};
    const evs = try c.run(arena, ctrls, &r.halt_asked);
    for (evs) |e| if (e.kind == .halt) r.halt_asked.store(false, .release);
    if (c.isOver()) {
        r.access.lock.lockUncancelable(r.io);
        defer r.access.lock.unlock(r.io);
        r.conn = null;
        c.close();
        r.endStart();
    }
    return evs;
}

/// Whether the target is asked to stop; one between two runs of a message
/// stops with the next.
pub fn halt(r: *Remote) bool {
    if (!r.access.isTaken()) return false;
    r.halt_asked.store(true, .release);
    return true;
}

/// Whether a halt was asked for, which is then answered.
pub fn takeHalt(r: *Remote) bool {
    return r.halt_asked.swap(false, .acq_rel);
}

pub fn read(r: *Remote, process: Handle, vaddr: u64, dst: []u8) u64 {
    r.access.lock.lockSharedUncancelable(r.io);
    defer r.access.lock.unlockShared(r.io);
    const c = r.of(process) orelse return 0;
    return if (r.access.may()) c.read(vaddr, dst) else 0;
}

/// Not shared, since it takes the traps out of where it writes.
pub fn write(r: *Remote, process: Handle, vaddr: u64, src: []const u8) bool {
    r.access.lock.lockUncancelable(r.io);
    defer r.access.lock.unlock(r.io);
    const c = r.of(process) orelse return false;
    return r.access.may() and c.write(vaddr, src);
}

/// The page of `vaddr` where it reads, else the image where that comes
/// after: the protocol does not say what memory there is.
pub fn nextReadable(r: *Remote, process: Handle, vaddr: u64) ?demon.Range {
    r.access.lock.lockSharedUncancelable(r.io);
    defer r.access.lock.unlockShared(r.io);
    const c = r.of(process) orelse return null;
    if (!r.access.may()) return null;
    var byte: [1]u8 = undefined;
    const end = std.mem.alignBackward(u64, vaddr, page_size) +| page_size;
    if (vaddr < end and c.read(vaddr, &byte) == 1) return .{ .min = vaddr, .max = end };
    return if (vaddr < c.range.min) c.range else null;
}

pub fn readRegs(r: *Remote, thread: Handle, dst: *RegBlock) Allocator.Error!bool {
    r.access.lock.lockSharedUncancelable(r.io);
    defer r.access.lock.unlockShared(r.io);
    const c = r.of(thread) orelse return false;
    return r.access.may() and try c.readRegs(thread, dst);
}

pub fn writeRegs(r: *Remote, thread: Handle, src: *const RegBlock) Allocator.Error!bool {
    r.access.lock.lockSharedUncancelable(r.io);
    defer r.access.lock.unlockShared(r.io);
    const c = r.of(thread) orelse return false;
    return r.access.may() and try c.writeRegs(thread, src);
}
