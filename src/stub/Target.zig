//! What a stub debugs for the debugger connected to it: `riptide.debug.demon` on this
//! machine, new for each connection, with the programs started in jobs of
//! their own. When the connection ends, those attached to are let go and
//! those started are ended, as the engine does when RIPTIDE closes.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const Console = @import("Console.zig");
const Launcher = @import("../debug/engine/Launcher.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const demon = riptide.debug.demon;
const link = demon.link;
const Demon = demon.Demon;
const Handle = demon.Handle;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const Server = link.Server;
const Target = @This();

const Process = struct { handle: Handle, pid: u32, attached: bool, asked: bool = false };

/// What there is during a connection; the control thread's.
const Live = struct {
    demon: Demon,
    launcher: Launcher,
    processes: std.ArrayList(Process) = .empty,
    /// Started or attached to, and not come with a run yet.
    pending: std.ArrayList(struct { pid: u32, attached: bool }) = .empty,
};

gpa: Allocator,
io: Io,
console: *Console,
/// A job around those of the programs, which the tests end them with.
outer_job: ?*anyopaque = null,
/// Guards `halting`: the demon a halt may go to.
mutex: Io.Mutex = .init,
halting: ?*Demon = null,
live: ?Live = null,

pub fn functions(t: *Target) Server.Target {
    return .{
        .ctx = t,
        .begin = begin,
        .end = end,
        .launch = launch,
        .attach = attach,
        .kill = kill,
        .detach = detach,
        .run = run,
        .halt = halt,
        .read = read,
        .write = write,
        .nextReadable = nextReadable,
        .readRegs = readRegs,
        .writeRegs = writeRegs,
        .moduleTlsVaddr = moduleTlsVaddr,
        .processes = processes,
    };
}

fn of(ctx: *anyopaque) *Target {
    return @ptrCast(@alignCast(ctx));
}

fn demonOf(ctx: *anyopaque) ?*Demon {
    return if (of(ctx).live) |*l| &l.demon else null;
}

fn setHalting(t: *Target, d: ?*Demon) void {
    t.mutex.lockUncancelable(t.io);
    defer t.mutex.unlock(t.io);
    t.halting = d;
}

fn putOutput(ctx: *anyopaque, pid: u64, bytes: []const u8) bool {
    const server: *Server = @ptrCast(@alignCast(ctx));
    server.output(@intCast(pid), bytes);
    return true;
}

fn begin(ctx: *anyopaque, server: *Server) void {
    const t = of(ctx);
    // without memory for it nothing can be started
    const d = Demon.init(t.gpa) catch return;
    t.live = .{ .demon = d, .launcher = .{ .output = .{ .sink = .{ .ctx = server, .put = putOutput } } } };
    if (t.live) |*l| {
        l.demon.ctrlBegin();
        t.setHalting(&l.demon);
    }
}

fn end(ctx: *anyopaque) void {
    const t = of(ctx);
    t.setHalting(null);
    if (t.live) |*l| {
        t.endAll(l) catch {};
        l.launcher.deinit(t.gpa);
        l.processes.deinit(t.gpa);
        l.pending.deinit(t.gpa);
        l.demon.deinit();
    }
    t.live = null;
}

/// Lets go what was attached to and ends the rest, those still to come
/// among them.
fn endAll(t: *Target, l: *Live) Allocator.Error!void {
    var state: std.heap.ArenaAllocator = .init(t.gpa);
    defer state.deinit();
    while (l.processes.items.len != 0 or l.pending.items.len != 0) {
        for (l.processes.items) |*p| {
            if (p.asked) continue;
            p.asked = true;
            if (!p.attached or !try l.demon.detach(p.handle)) _ = l.demon.kill(p.handle, 0);
        }
        _ = state.reset(.retain_capacity);
        const events = try l.demon.run(state.allocator(), .{ .ignore_previous_exception = true });
        // nothing is there any more
        if (events.len == 0 or events[0].kind == .@"error") return;
        try t.follow(l, events);
    }
}

fn follow(t: *Target, l: *Live, events: []const demon.Event) Allocator.Error!void {
    for (events) |e| switch (e.kind) {
        .create_process => {
            var attached = false;
            for (l.pending.items, 0..) |p, i| if (p.pid == e.code) {
                attached = p.attached;
                _ = l.pending.swapRemove(i);
                break;
            };
            try l.processes.append(t.gpa, .{ .handle = e.process, .pid = e.code, .attached = attached });
        },
        .exit_process => for (l.processes.items, 0..) |p, i| if (p.handle.eql(e.process)) {
            if (p.attached and p.asked) t.console.line("Let go of process {d}", .{p.pid}) else t.console.line("Process {d} ended with code {d}", .{ p.pid, e.code });
            _ = l.processes.swapRemove(i);
            break;
        },
        else => {},
    };
}

fn launch(ctx: *anyopaque, arena: Allocator, params: link.messages.Launch) Allocator.Error!Server.Launched {
    const t = of(ctx);
    const l = if (t.live) |*x| x else return .{ .refused = "The stub is out of memory" };
    if (params.cmd_line.len == 0) return .{ .refused = "There was an error starting the program: none is named" };
    try l.pending.ensureUnusedCapacity(t.gpa, 1);
    const result = l.launcher.launch(t.gpa, t.io, arena, &l.demon, .{
        .program = .{
            .cmd_line = params.cmd_line,
            .path = params.path,
            .env = params.env,
            .inherit_env = params.inherit_env,
            .debug_subprocesses = params.debug_subprocesses,
            .no_window = params.no_window,
            // never the stub's own
            .new_console = params.new_console or !params.no_window,
        },
        .outer_job = t.outer_job,
        .stdin_path = params.stdin_path,
        .capture_output = params.capture_output,
    }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .refused = "There was an error starting the program: its output could not be read" };
    switch (result) {
        .pid => |pid| {
            l.pending.appendAssumeCapacity(.{ .pid = pid, .attached = false });
            t.console.line("Started {f} as process {d}", .{ Console.text(params.cmd_line[0]), pid });
            return .{ .pid = pid };
        },
        .refused => |why| {
            t.console.line("{f}", .{Console.text(why)});
            return .{ .refused = why };
        },
    }
}

fn attach(ctx: *anyopaque, arena: Allocator, pid: u32) Allocator.Error!?[]const u8 {
    _ = arena;
    const t = of(ctx);
    const l = if (t.live) |*x| x else return "the stub is out of memory";
    try l.pending.ensureUnusedCapacity(t.gpa, 1);
    l.demon.attach(pid) catch |err| {
        const why = Launcher.whyNotAttached(err);
        t.console.line("Could not attach to process {d}: {s}", .{ pid, why });
        return why;
    };
    l.pending.appendAssumeCapacity(.{ .pid = pid, .attached = true });
    t.console.line("Attached to process {d}", .{pid});
    return null;
}

fn kill(ctx: *anyopaque, process: Handle, exit_code: u32) bool {
    const d = demonOf(ctx) orelse return false;
    return d.kill(process, exit_code);
}

fn detach(ctx: *anyopaque, process: Handle) Allocator.Error!bool {
    const t = of(ctx);
    const l = if (t.live) |*x| x else return false;
    for (l.processes.items) |*p| if (p.handle.eql(process)) {
        // before it runs on, and may start another
        l.launcher.jobs.letGo(t.gpa, p.pid) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
        if (!try l.demon.detach(process)) return false;
        p.attached = true;
        p.asked = true;
        return true;
    };
    return false;
}

fn run(ctx: *anyopaque, arena: Allocator, ctrls: demon.RunCtrls) Allocator.Error![]demon.Event {
    const t = of(ctx);
    const l = if (t.live) |*x| x else return &.{};
    var c = ctrls;
    // each in its place among what the program writes to its pipe
    c.debug_strings_apart = l.launcher.output.reading();
    const events = try l.demon.run(arena, c);
    l.launcher.output.settle();
    try t.follow(l, events);
    return events;
}

fn halt(ctx: *anyopaque) void {
    const t = of(ctx);
    t.mutex.lockUncancelable(t.io);
    defer t.mutex.unlock(t.io);
    if (t.halting) |d| _ = d.halt(0, 0);
}

fn read(ctx: *anyopaque, process: Handle, vaddr: u64, dst: []u8) u64 {
    const d = demonOf(ctx) orelse return 0;
    return d.read(process, vaddr, dst);
}

fn write(ctx: *anyopaque, process: Handle, vaddr: u64, src: []const u8) bool {
    const d = demonOf(ctx) orelse return false;
    return d.write(process, vaddr, src);
}

fn nextReadable(ctx: *anyopaque, process: Handle, vaddr: u64) ?demon.Range {
    const d = demonOf(ctx) orelse return null;
    return d.nextReadable(process, vaddr);
}

fn readRegs(ctx: *anyopaque, thread: Handle, dst: *RegBlock) Allocator.Error!bool {
    const d = demonOf(ctx) orelse return false;
    return d.readRegs(thread, dst);
}

fn writeRegs(ctx: *anyopaque, thread: Handle, src: *const RegBlock) Allocator.Error!bool {
    const d = demonOf(ctx) orelse return false;
    return d.writeRegs(thread, src);
}

fn moduleTlsVaddr(ctx: *anyopaque, thread: Handle, module: Handle) ?u64 {
    const d = demonOf(ctx) orelse return null;
    return d.moduleTlsVaddr(thread, module);
}

fn processes(_: *anyopaque, arena: Allocator) Allocator.Error![]const demon.ProcessInfo {
    var it: Demon.ProcessIter = .init();
    defer it.deinit();
    var list: std.ArrayList(demon.ProcessInfo) = .empty;
    while (try it.next(arena)) |p| try list.append(arena, p);
    return list.items;
}
