//! Where the debugged processes are, behind one set of operations: this
//! machine's, through `riptide.debug.demon`, the crash dumps, whose processes stand
//! still, a target behind a gdb server (`remote`) and those behind a stub on
//! another machine (`stub`). But for the dumps, one of them is debugged at a
//! time. A handle says whose it is (`types.sideOf`), so nothing
//! above looks into one. The RAD Debugger's `dbg_engine/dbg_engine_ctrl.c`
//! at d33d0a49 (MIT; Epic Games Tools) decides the same by the handle's
//! server and kind, in each operation (`d_process_read` and the like).

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("types.zig");
const Dumps = @import("dumps/Store.zig");
const Remote = @import("remote/Remote.zig");
const Stub = @import("stub/Stub.zig");

const Allocator = std.mem.Allocator;
const demon = riptide.debug.demon;
const Demon = demon.Demon;
const Handle = types.Handle;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const Machines = @This();

local: Demon,
dumps: Dumps,
remote: Remote,
stub: Stub,

pub fn init(gpa: Allocator, io: std.Io) Allocator.Error!Machines {
    return .{ .local = try .init(gpa), .dumps = .init(gpa, io), .remote = .init(gpa, io), .stub = .init(gpa, io) };
}

pub fn deinit(m: *Machines) void {
    m.local.deinit();
    m.dumps.deinit();
    m.remote.deinit();
    m.stub.deinit();
}

/// Called first on the control thread, which alone starts, attaches to,
/// lets go and runs processes.
pub fn controlBegin(m: *Machines) void {
    m.local.ctrlBegin();
}

/// From here to `accessEnd` only the control thread reads and writes the
/// processes.
pub fn accessBegin(m: *Machines) void {
    m.local.exclusiveAccessBegin();
    m.remote.accessBegin();
    m.stub.access.begin();
}

pub fn accessEnd(m: *Machines) void {
    m.stub.access.end();
    m.remote.accessEnd();
    m.local.exclusiveAccessEnd();
}

pub fn attach(m: *Machines, pid: u32) Demon.AttachError!void {
    return m.local.attach(pid);
}

/// Connects to the target behind a gdb server; its process, or null, `why`
/// saying what for, in `arena`.
pub fn connect(m: *Machines, arena: Allocator, params: Remote.Params, why: *[]const u8) Allocator.Error!?Handle {
    return m.remote.connect(arena, params, why);
}

/// Whether the process is to end, which it does with the next runs.
pub fn kill(m: *Machines, process: Handle, exit_code: u32) bool {
    return switch (types.sideOf(process)) {
        .local => m.local.kill(process, exit_code),
        .remote => m.remote.kill(process),
        .stub => m.stub.kill(process, exit_code),
        .dump => false,
    };
}

/// Whether the process is let go, whose end the next runs say.
pub fn detach(m: *Machines, process: Handle) Allocator.Error!bool {
    return switch (types.sideOf(process)) {
        .local => m.local.detach(process),
        .remote => m.remote.detach(process),
        .stub => m.stub.detach(process),
        .dump => false,
    };
}

/// Runs what `ctrls` lets run until something is to be said; the events,
/// in `arena`.
pub fn run(m: *Machines, arena: Allocator, ctrls: demon.RunCtrls) Allocator.Error![]demon.Event {
    if (m.stub.has()) return m.stub.run(arena, ctrls);
    return if (m.remote.has()) m.remote.run(arena, ctrls) else m.local.run(arena, ctrls);
}

/// Asks what runs to stop, from any thread; false where nothing does.
pub fn halt(m: *Machines) bool {
    const local = m.local.halt(0, 0);
    const stub = m.stub.halt();
    return m.remote.halt() or stub or local;
}

/// The bytes from `vaddr` on, stopping at the first that does not read;
/// the count read.
pub fn read(m: *Machines, process: Handle, vaddr: u64, dst: []u8) u64 {
    return switch (types.sideOf(process)) {
        .local => m.local.read(process, vaddr, dst),
        .remote => m.remote.read(process, vaddr, dst),
        .stub => m.stub.read(process, vaddr, dst),
        .dump => m.dumps.read(process, vaddr, dst),
    };
}

/// The first memory at or past `vaddr` that can be read, or its part from
/// there on; null past the last, and while the process runs.
pub fn nextReadable(m: *Machines, process: Handle, vaddr: u64) ?demon.Range {
    return switch (types.sideOf(process)) {
        .local => m.local.nextReadable(process, vaddr),
        .remote => m.remote.nextReadable(process, vaddr),
        .stub => m.stub.nextReadable(process, vaddr),
        .dump => m.dumps.nextReadable(process, vaddr),
    };
}

/// Whether the kernel's half of the address space may read.
pub fn hasKernel(m: *Machines, process: Handle) bool {
    return switch (types.sideOf(process)) {
        .local, .stub => false,
        .remote => true,
        .dump => m.dumps.isKernel(process),
    };
}

/// Whether all of `src` was written.
pub fn write(m: *Machines, process: Handle, vaddr: u64, src: []const u8) bool {
    return switch (types.sideOf(process)) {
        .local => m.local.write(process, vaddr, src),
        .remote => m.remote.write(process, vaddr, src),
        .stub => m.stub.write(process, vaddr, src),
        .dump => false,
    };
}

/// False where they cannot be read now.
pub fn readRegs(m: *Machines, thread: Handle, dst: *RegBlock) Allocator.Error!bool {
    return switch (types.sideOf(thread)) {
        .local => m.local.readRegs(thread, dst),
        .remote => m.remote.readRegs(thread, dst),
        .stub => m.stub.readRegs(thread, dst),
        .dump => m.dumps.readRegs(thread, dst),
    };
}

pub fn writeRegs(m: *Machines, thread: Handle, src: *const RegBlock) Allocator.Error!bool {
    return switch (types.sideOf(thread)) {
        .local => m.local.writeRegs(thread, src),
        .remote => m.remote.writeRegs(thread, src),
        .stub => m.stub.writeRegs(thread, src),
        .dump => false,
    };
}

/// Where a module's thread-local storage is for a thread; null where that
/// cannot be read now.
pub fn moduleTlsVaddr(m: *Machines, thread: Handle, module: Handle) ?u64 {
    return switch (types.sideOf(thread)) {
        .local => m.local.moduleTlsVaddr(thread, module),
        .remote => null,
        .stub => m.stub.moduleTlsVaddr(thread, module),
        .dump => m.dumps.moduleTlsVaddr(thread, module),
    };
}

/// Writes a crash dump of a process to `file`.
pub fn writeDump(m: *Machines, process: Handle, file: *anyopaque, options: Demon.DumpOptions) Demon.DumpError!void {
    return switch (types.sideOf(process)) {
        .local => m.local.writeDump(process, file, options),
        .dump, .remote, .stub => error.DumpFailed,
    };
}
