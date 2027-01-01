//! Calling a function of the debuggee on a stopped thread (#870), as gdb and
//! lldb do: the thread's registers are kept, those the calling convention
//! says are set, and it alone runs until the function returns to a trap;
//! then, however that ended, its registers are put back. What the function
//! did to the program's memory stays. RIPTIDE's own; the RAD Debugger calls
//! nothing.
//!
//! The function returns to the program's entry point, which no longer runs.
//! No other breakpoint is set, and no other thread runs, so that one
//! waiting for a lock another has ends at the limit in time.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const exception_codes = @import("exception_codes.zig");
const kernel_wait = @import("kernel_wait.zig");
const leaving = @import("leaving.zig");
const next_event = @import("next_event.zig");
const returned = @import("returned.zig");
const step = @import("step.zig");
const types = @import("types.zig");
const Ctrl = @import("Ctrl.zig");

const Allocator = std.mem.Allocator;
const Arch = riptide.debug.arch.Arch;
const Handle = types.Handle;
const Msg = types.Msg;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const demon = riptide.debug.demon;

/// A number, an enumerator or an address, in the low bytes of `value`.
pub const Arg = struct { value: u64, size: u8, is_float: bool = false };

/// What a `call_function` message asks for, and how it went: the sender's,
/// who keeps it until the control thread is idle.
pub const Call = struct {
    vaddr: u64,
    args: []const Arg,
    /// How the function returns its value, never `.object`; null for none.
    how: ?returned.How,
    size: u32 = 0,
    limit_ms: u64 = 1000,
    /// The value returned, its low `size` bytes.
    value: u64 = 0,
    /// Why there is none; empty where the function returned.
    why: []const u8 = "",
    why_buf: [48]u8 = undefined,
};

/// A thread whose call ended in a wait of Windows', which puts registers
/// back as it ends.
pub const Waiting = struct { thread: Handle, process: Handle, regs: RegBlock, trap: u64 };

/// Left alone below the stack pointer.
const gap = 256;

/// The `call_function` message.
pub fn make(c: *Ctrl, arena: Allocator, m: *const Msg) Allocator.Error!void {
    const call = m.call orelse return;
    call.why = try makeOrWhy(c, arena, m, call) orelse "";
}

fn makeOrWhy(c: *Ctrl, arena: Allocator, m: *const Msg, call: *Call) Allocator.Error!?[]const u8 {
    if (types.isDump(m.entity)) return "nothing runs in a crash dump";
    if (types.isRemote(m.entity)) return "functions are not called through a gdb server";
    if (c.exception != null) return "the program is stopped at an exception, which a call would lose";
    try settle(c, arena, m);
    if (c.waiting != null) return "the function called before still waits in Windows";
    const arch = c.archOf(m.entity);
    if (arch != .x64 and arch != .x86) return "the thread's processor is not known";
    const trap = trapVaddr(c, m.parent) orelse return "the program's entry point is not known";
    var kept: RegBlock = .{};
    if (!try c.readRegs(m.entity, &kept)) return "the thread's registers could not be read";
    if (kept.cetssp != 0) return "the program keeps its return addresses in a shadow stack, which is not changed";
    if (kernel_wait.isIn(c, m.parent, arch, kept.rip)) return "the thread is in a call to Windows, which puts registers back: step out of it first";

    var regs = kept;
    if (!try place(c, arena, m.parent, arch, call, trap, &regs)) return "the thread's stack could not be written";
    if (!try c.threadWriteRegs(m.entity, &regs)) return "the thread's registers could not be written";
    const end = try go(c, arena, m, m.entity, trap, call.limit_ms);
    if (end == .gone) return "the program ended in it";
    var after: RegBlock = .{};
    const got = try c.readRegs(m.entity, &after);
    if (end == .late and got and kernel_wait.isIn(c, m.parent, arch, after.rip)) {
        c.waiting = .{ .thread = m.entity, .process = m.parent, .regs = kept, .trap = trap };
    }
    if (!try c.threadWriteRegs(m.entity, &kept)) return "the thread's registers could not be put back";
    if (end == .exception) try endException(c, arena);
    return switch (end) {
        .returned => blk: {
            if (!got) break :blk "its value could not be read";
            if (call.how) |how| call.value = returned.valueOf(&after, arch, how, call.size) orelse break :blk "its value was not where the function returns one";
            break :blk null;
        },
        .late => "it did not return in time; no other thread runs during a call, so it may wait for one",
        .exception => |code| std.mem.print(&call.why_buf, "it raised the exception 0x{x}", .{code}) catch "it raised an exception",
        .trap => "it stopped at a breakpoint in its own code",
        .halted => "it was halted",
        .gone => unreachable,
    };
}

/// Has the exception a call ended with done with, no thread running: the
/// program's next step, or letting it go, would give it to the program.
fn endException(c: *Ctrl, arena: Allocator) Allocator.Error!void {
    const evs = try c.machines.run(arena, .{ .run_entities_are_unfrozen = true, .ignore_previous_exception = true, .time_limit_ms = 0 });
    for (evs) |e| if (e.kind != .@"error") try c.dmn_events.append(c.gpa, try e.clone(c.dmn_arena.allocator()));
    c.bumpGens();
}

/// The entry point of the program's own image.
fn trapVaddr(c: *Ctrl, process: Handle) ?u64 {
    const p = c.store.fromHandle(process) orelse return null;
    const module = p.childFromKind(.module) orelse return null;
    const voff = c.modules.entryPointVoff(module.handle);
    return if (voff == 0) null else module.vaddr_range.min + voff;
}

/// Makes `regs` those the function begins with, its stack written.
fn place(c: *Ctrl, arena: Allocator, process: Handle, arch: Arch, call: *const Call, trap: u64, regs: *RegBlock) Allocator.Error!bool {
    leaving.clean(regs, arch);
    const trap_flag = 1 << 8;
    regs.rflags &= ~@as(u64, trap_flag);
    var on_stack: std.ArrayList(u8) = .empty;
    const word: usize = if (arch == .x64) 8 else 4;
    try on_stack.appendSlice(arena, std.mem.asBytes(&trap)[0..word]);
    for (call.args, 0..) |x, i| {
        const len = if (arch == .x64) 8 else std.mem.alignForward(usize, x.size, 4);
        try on_stack.appendSlice(arena, std.mem.asBytes(&x.value)[0..len]);
        if (arch != .x64 or i >= 4) continue;
        // where a function with no prototype looks for either
        regs.zmm[i].u64[0] = x.value;
        regs.zmm[i].u64[1] = 0;
        switch (i) {
            0 => regs.rcx = x.value,
            1 => regs.rdx = x.value,
            2 => regs.r8 = x.value,
            else => regs.r9 = x.value,
        }
    }
    // the first four have their places on an x64 stack; past them zeros,
    // where a search for an exception's handler ends
    const least: usize = if (arch == .x64) 5 * 8 else 0;
    if (on_stack.items.len < least) try on_stack.appendNTimes(arena, 0, least - on_stack.items.len);
    try on_stack.appendNTimes(arena, 0, gap / 2);
    // aligned as after a call from an aligned stack
    const sp = ((regs.rsp -% gap -% on_stack.items.len) & ~@as(u64, 15)) -% word;
    regs.rsp = sp;
    regs.rip = call.vaddr;
    return c.processWrite(process, sp, on_stack.items);
}

const End = union(enum) { returned, late, exception: u32, trap, halted, gone };

/// Runs `thread` alone until it is at `trap`, or something else ends it.
fn go(c: *Ctrl, arena: Allocator, m: *const Msg, thread: Handle, trap: u64, limit_ms: u64) Allocator.Error!End {
    // what the last run left goes first in the next one, not here
    var queue: @TypeOf(c.dmn_events) = .empty;
    std.mem.swap(@TypeOf(queue), &queue, &c.dmn_events);
    const head = c.dmn_head;
    var queue_arena: std.heap.ArenaAllocator = .init(c.gpa);
    std.mem.swap(std.heap.ArenaAllocator, &queue_arena, &c.dmn_arena);
    c.dmn_head = 0;
    defer {
        std.mem.swap(@TypeOf(queue), &queue, &c.dmn_events);
        std.mem.swap(std.heap.ArenaAllocator, &queue_arena, &c.dmn_arena);
        c.dmn_head = head;
        queue.deinit(c.gpa);
        queue_arena.deinit();
    }

    const arch = c.archOf(thread);
    var msg = m.*;
    // a 32-bit program's handlers are found from the thread, not from its
    // stack: one of a caller's would take the exception
    if (arch == .x86) msg.exception_filters = .full;
    var ctrls: demon.RunCtrls = .{
        .run_entities = &.{thread},
        .run_entities_are_unfrozen = true,
        .traps = &.{.{ .process = m.parent, .vaddr = trap }},
        // the one the call before ended with
        .ignore_previous_exception = true,
    };
    const begin = c.cache.nowUs();
    var extra: u64 = 0;
    var is_gone = false;
    const end: End = while (true) {
        // with the process's end, where that is why
        if (is_gone and c.dmn_head >= c.dmn_events.items.len) {
            try step.pushStopped(c, m, .{ .kind = .@"error" }, .@"error", .{});
            break .gone;
        }
        const past_ms = (c.cache.nowUs() -| begin) / 1000;
        ctrls.time_limit_ms = (limit_ms + extra) -| past_ms;
        const ev = try next_event.next(c, arena, &msg, &ctrls);
        const own = ev.thread.eql(thread);
        switch (ev.kind) {
            .breakpoint => if (own) break .returned else try keep(c, &queue, &queue_arena, ev),
            .exception => if (own) break .{ .exception = ev.code } else try keep(c, &queue, &queue_arena, ev),
            .trap => if (own) break .trap else try keep(c, &queue, &queue_arena, ev),
            .single_step => {},
            .halt => break .halted,
            .exit_process, .exit_thread => if (own or ev.process.eql(m.parent) and ev.kind == .exit_process) {
                is_gone = true;
            },
            .@"error" => {
                if (c.process_counter == 0) break .gone;
                if ((c.cache.nowUs() -| begin) / 1000 < limit_ms + extra) continue;
                // it has just returned, and Windows has yet to say so
                const ip = c.ipFromThread(thread);
                if ((ip == trap or ip == trap + 1) and extra == 0) {
                    extra = 200 + (c.cache.nowUs() -| begin) / 1000 -| limit_ms;
                    continue;
                }
                break .late;
            },
            else => {},
        }
    };
    // and what came with the last
    for (c.dmn_events.items[c.dmn_head..]) |e| try keep(c, &queue, &queue_arena, e);
    return end;
}

fn keep(c: *Ctrl, queue: *std.ArrayList(demon.Event), arena: *std.heap.ArenaAllocator, e: demon.Event) Allocator.Error!void {
    try queue.append(c.gpa, try e.clone(arena.allocator()));
}

/// Before the program goes on: a thread left in a wait of Windows' ends it
/// alone, for a second at most, and then has its registers again. One that
/// waits for longer loses those a call may change, which the output says.
pub fn settle(c: *Ctrl, arena: Allocator, m: *const Msg) Allocator.Error!void {
    const w = c.waiting orelse return;
    c.waiting = null;
    if (c.store.fromHandle(w.thread) == null) return;
    var now: RegBlock = .{};
    if (!try c.readRegs(w.thread, &now)) return;
    // moved or changed since, it stays so
    const back = if (now.rip == w.regs.rip and now.rsp == w.regs.rsp) w.regs else now;
    var parked = back;
    parked.rip = w.trap;
    if (!try c.threadWriteRegs(w.thread, &parked)) return;
    var msg = m.*;
    msg.parent = w.process;
    const end = try go(c, arena, &msg, w.thread, w.trap, 1000);
    if (end == .gone) return;
    _ = try c.threadWriteRegs(w.thread, &back);
    if (end != .late) return;
    if (m.kind == .call_function) c.waiting = .{ .thread = w.thread, .process = w.process, .regs = back, .trap = w.trap };
    if (m.kind != .call_function) try c.pushEvents(&.{.{
        .kind = .debug_string,
        .msg_id = m.msg_id,
        .entity = w.thread,
        .parent = w.process,
        .string = "RIPTIDE: a function called from Watch still waits in Windows; its thread may lose registers as that ends.\n",
    }});
}
