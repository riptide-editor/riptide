//! A crash dump of a program on a stub's machine (#955): written on this
//! one from what the engine knows of the program and its memory as the
//! connection reads it, since Windows's own writer would leave the file
//! over there.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("../types.zig");
const Ctrl = @import("../Ctrl.zig");
const Entity = @import("../entities.zig").Entity;

const Allocator = std.mem.Allocator;
const Writer = riptide.debug.minidump.Writer;
const Handle = types.Handle;

pub const Options = struct {
    /// The exception's thread and what it was; the thread selected and a
    /// breakpoint where there was none.
    thread: Handle,
    exception: riptide.debug.demon.Demon.DumpException,
    full_memory: bool,
};

/// Writes the dump of `process` to `file`; why it is not one, or null.
pub fn write(c: *Ctrl, arena: Allocator, file: std.Io.File, process: Handle, options: Options) Allocator.Error!?[]const u8 {
    const entity = c.store.fromHandle(process) orelse return "the program is gone";
    if (entity.arch != .x64) return "through a stub only 64-bit programs are written";
    var reader: Reader = .{ .c = c, .process = process };
    const thread_id = if (c.store.fromHandle(options.thread)) |t| id32(t) else 0;
    const what: Writer.Process = .{
        .id = id32(entity),
        .time = std.math.cast(u32, std.Io.Clock.real.now(c.io).toSeconds()) orelse 0,
        .threads = try threadsOf(c, arena, entity),
        .modules = try modulesOf(c, arena, entity),
        .exception = .{ .thread_id = thread_id, .code = options.exception.code, .address = options.exception.address, .parameters = options.exception.parameters },
    };
    var buf: [64 << 10]u8 = undefined;
    var out = file.writerStreaming(c.io, &buf);
    Writer.write(c.gpa, &out.interface, .{ .ctx = &reader, .read = Reader.read, .nextReadable = Reader.nextReadable }, what, options.full_memory) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MemoryTooLarge => return "its modules' variables and stacks are more than a small crash dump holds; full_memory_crash_dumps writes them",
        error.SourceGone => return lost,
        error.WriteFailed => return "the file could not be written",
    };
    out.interface.flush() catch return "the file could not be written";
    return if (c.machines.stub.isLost()) lost else null;
}

const lost = "the connection to the stub was lost";

const Reader = struct {
    c: *Ctrl,
    process: Handle,

    fn read(ctx: *anyopaque, vaddr: u64, dst: []u8) error{SourceGone}!u64 {
        const r: *Reader = @ptrCast(@alignCast(ctx));
        const n = r.c.read(r.process, vaddr, dst);
        return if (n < dst.len and r.c.machines.stub.isLost()) error.SourceGone else n;
    }

    fn nextReadable(ctx: *anyopaque, vaddr: u64) ?rstd.bytes.Range {
        const r: *Reader = @ptrCast(@alignCast(ctx));
        return if (r.c.nextReadable(r.process, vaddr)) |x| .{ .min = x.min, .max = x.max } else null;
    }
};

fn id32(e: *const Entity) u32 {
    return @truncate(e.os_id);
}

fn threadsOf(c: *Ctrl, arena: Allocator, process: *const Entity) Allocator.Error![]const Writer.Thread {
    var out: std.ArrayList(Writer.Thread) = .empty;
    for (try process.children(arena, .thread)) |t| {
        var regs: riptide.debug.arch.x64.RegBlock = .{};
        if (!try c.readRegs(t.handle, &regs)) continue;
        try out.append(arena, .{ .id = id32(t), .name = t.string, .teb = t.tls_root_vaddr -| tls_root_in_teb, .regs = regs });
    }
    return out.items;
}

/// `ThreadLocalStoragePointer`'s place in an x64 thread's information block.
const tls_root_in_teb = 0x58;

fn modulesOf(c: *Ctrl, arena: Allocator, process: *const Entity) Allocator.Error![]const Writer.Module {
    var out: std.ArrayList(Writer.Module) = .empty;
    for (try process.children(arena, .module)) |m| {
        const info = try c.modules.get(arena, m.handle);
        try out.append(arena, .{ .range = .{ .min = m.vaddr_range.min, .max = m.vaddr_range.max }, .path = m.string, .pdb_name = info.dbg_name, .pdb_guid = info.dbg_guid, .pdb_age = @truncate(info.dbg_age) });
    }
    return out.items;
}
