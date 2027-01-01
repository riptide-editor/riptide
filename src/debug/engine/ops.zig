//! The control thread's target operations other than running: launch,
//! attach, kill, kill all, detach, and a module's new debug-info path.
//! Ported from the RAD Debugger's `dbg_engine/dbg_engine_ctrl.c`
//! (`d_ctrl_thread__launch`, `__attach`, `__kill`, `__kill_all`,
//! `__detach`, and `D_MsgKind_SetModuleDebugInfoPath` in
//! `d_ctrl_thread__entry_point`) at d33d0a49 (MIT; Epic Games Tools), on
//! this machine or through a stub on another.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("types.zig");
const paths = @import("paths.zig");
const dumps = @import("dumps/open.zig");
const next_event = @import("next_event.zig");
const Ctrl = @import("Ctrl.zig");
const Remote = @import("remote/Remote.zig");
const Start = @import("remote/Start.zig");
const Output = @import("Output.zig");
const Launcher = @import("Launcher.zig");
const Stub = @import("stub/Stub.zig");

const Allocator = std.mem.Allocator;
const demon = riptide.debug.demon;
const kernel32 = rstd.win32.kernel32;

const Msg = types.Msg;
const Handle = types.Handle;
const EventCause = types.EventCause;

/// `d_ctrl_thread__launch`: starts the program; its first events come
/// with the next run. The process ID, with the message's ID and entry
/// points, waits under the root for the process to appear. A program that
/// cannot be started is an error event with the message's ID, saying so as
/// `dmn_ctrl_launch` does. With `capture_output`, its standard output and
/// error go into a pipe that a reader of its own turns into `output` events.
/// With `stdin_path`, it reads that file as its standard input
/// (`ds_ctrl_launch`); one that cannot be opened is an error event. It is
/// in a job of its own, which ends it with the engine (`LaunchJobs.zig`).
/// With `stub` it starts on that one's machine.
pub fn launch(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    if (m.stub.len != 0) return launchThere(c, arena, m);
    if (beside(c, .local)) |why| return c.pushEvents(&.{.{ .kind = .@"error", .msg_id = m.msg_id, .string = try arena.print("There was an error starting the program: {s}", .{why}) }});
    const result = try c.launcher.launch(c.gpa, c.io, arena, &c.machines.local, .{
        .program = .{
            .cmd_line = m.cmd_line,
            .path = m.path,
            .env = m.env,
            .inherit_env = m.env_inherit,
            .debug_subprocesses = m.debug_subprocesses,
            .no_window = m.no_window,
            .new_console = m.new_console,
        },
        .outer_job = m.job,
        .stdin_path = m.stdin_path,
        .capture_output = m.capture_output,
        .output_id = m.msg_id,
    });
    const pid = switch (result) {
        .pid => |p| p,
        .refused => |why| return c.pushEvents(&.{.{ .kind = .@"error", .msg_id = m.msg_id, .string = why }}),
    };
    try started(c, m, pid);
}

/// `launch` through the stub at `m.stub`: the paths of the program, its
/// folder and its standard input are that machine's.
fn launchThere(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    var refused: Stub.Refused = .{ .why = beside(c, .stub) orelse "" };
    const program = if (m.cmd_line.len != 0) m.cmd_line[0] else "";
    const pid = if (refused.why.len != 0) null else try c.machines.stub.launch(arena, stubAddress(m), c.stubSink(), .{
        .cmd_line = m.cmd_line,
        .path = m.path,
        .env = m.env,
        .inherit_env = m.env_inherit,
        .debug_subprocesses = m.debug_subprocesses,
        .no_window = m.no_window,
        .new_console = m.new_console,
        .stdin_path = m.stdin_path,
        .capture_output = m.capture_output,
    }, m.msg_id, &refused);
    const id = pid orelse {
        // the stub's words name the program
        const text = if (refused.there) refused.why else try arena.print("There was an error starting {s} through the stub: {s}", .{ program, refused.why });
        return c.pushEvents(&.{.{ .kind = .@"error", .cause = refused.cause(), .msg_id = m.msg_id, .string = text }});
    };
    for (m.local_images) |p| try c.machines.stub.addImage(p);
    try started(c, m, id);
}

fn stubAddress(m: *const Msg) Stub.Address {
    return .{ .text = m.stub, .secret = m.stub_secret };
}

/// What waits under the root for the process `pid` to appear.
fn started(c: *Ctrl, m: *const Msg, pid: u64) Allocator.Error!void {
    startCounts(c);
    c.launch_or_attach_counter += 1;
    const store = c.storeWriteBegin();
    defer c.storeWriteEnd();
    for (m.entry_points) |name| {
        const entry = try store.alloc(store.root, .entry_point, .null, .zero, pid);
        try store.equipString(entry, name);
    }
    // the reference makes this one for each entry point, so none without
    const id = try store.alloc(store.root, .launch_msg_id, .null, .zero, pid);
    id.src_msg_id = m.msg_id;
}

/// RIPTIDE's (#820): connects to the gdb server at `m.gdb`, whose target runs
/// the image `m.cmd_line` names; it comes with the next run, as a launched
/// program does. One that cannot be connected to is an error event with the
/// message's ID. The command `m.start` is run first, if there is one, and
/// its server waited for (#919).
pub fn connect(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    const image = if (m.cmd_line.len != 0) m.cmd_line[0] else "";
    var why: []const u8 = beside(c, .remote) orelse "";
    try c.attached.ensureUnusedCapacity(c.gpa, 1);
    const process = if (why.len != 0) null else if (c.machines.remote.has()) blk: {
        why = "another gdb target is debugged";
        break :blk null;
    } else blk: {
        const start = if (m.start.len == 0) null else startCommand(c, arena, m) catch |err| switch (err) {
            error.CannotStart => {
                why = "Windows could not run the start command";
                break :blk null;
            },
            else => |e| return e,
        };
        break :blk try c.machines.connect(arena, .{
            .address = m.gdb,
            .image = image,
            .load_offset = m.load_offset,
            .elsewhere = m.elsewhere,
            .start = start,
            .away = .{ .ctx = c, .call = calledAway },
        }, &why);
    };
    if (process == null) return c.pushEvents(&.{.{ .kind = .@"error", .msg_id = m.msg_id, .string = try arena.print("There was an error connecting to {s}: {s}", .{ m.gdb, why }) }});
    // one RIPTIDE did not start is let go at its end
    if (process) |p| if (m.start.len == 0) c.attached.appendAssumeCapacity(p);
    try started(c, m, Remote.pid);
}

/// The command of `m`, its output as a launched program's.
fn startCommand(c: *Ctrl, arena: Allocator, m: *const Msg) !Start {
    const pipe: ?Output.Pipe = if (m.capture_output) Output.Pipe.make(c.io) else null;
    defer if (pipe) |p| {
        _ = kernel32.CloseHandle(p.write);
    };
    errdefer if (pipe) |p| {
        _ = kernel32.CloseHandle(p.read);
    };
    const start = try Start.begin(arena, .{
        .command = m.start,
        .folder = m.path,
        .no_window = m.no_window,
        .new_console = m.new_console,
        .output = if (pipe) |p| p.write else null,
        .outer_job = m.job,
    });
    errdefer start.end();
    if (pipe) |p| try c.launcher.output.start(c.gpa, p.read, m.msg_id);
    return start;
}

/// Whether a server is waited for no longer: Halt, or a message that ends or
/// starts something.
fn calledAway(ctx: *anyopaque) bool {
    const c: *Ctrl = @ptrCast(@alignCast(ctx));
    if (c.machines.remote.takeHalt()) return true;
    c.msg_mutex.lockUncancelable(c.io);
    defer c.msg_mutex.unlock(c.io);
    for (c.msgs.items) |m| switch (m.kind) {
        .launch, .connect, .attach, .kill, .kill_all, .detach, .end => return true,
        else => {},
    };
    return false;
}

/// Whether a program on this machine is debugged or was just started.
fn debugsLocal(c: *Ctrl) bool {
    if (c.launch_or_attach_counter != 0) return !c.machines.remote.has() and !c.machines.stub.has();
    var it = c.store.root.first;
    while (it) |e| : (it = e.next) if (e.kind == .process and types.sideOf(e.handle) == .local) return true;
    return false;
}

/// Why nothing of `side` is debugged now, as something of another is; null
/// where nothing is in the way.
fn beside(c: *Ctrl, side: types.Side) ?[]const u8 {
    if (side != .remote and c.machines.remote.has()) return "a target behind a gdb server is debugged, which is debugged alone";
    if (side != .stub and c.machines.stub.has()) return "programs are debugged through a stub, and none beside them";
    if (side != .local and debugsLocal(c)) return "programs on this machine are debugged, and none beside them";
    return null;
}

/// The breakpoints' hits are counted anew where nothing is debugged yet.
fn startCounts(c: *Ctrl) void {
    var it = c.store.root.first;
    while (it) |e| : (it = e.next) if (e.kind == .process and !types.isDump(e.handle)) return;
    c.hit_counts.map.clearRetainingCapacity();
    c.refused.clearRetainingCapacity();
}

/// `d_ctrl_thread__attach`: attaches and runs to the handshake, then stops
/// with no thread named. A process that cannot be attached to is an error
/// event after that, which the reference does not say.
pub fn attach(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    const there = m.stub.len != 0;
    var refused: Stub.Refused = .{ .why = beside(c, if (there) .stub else .local) orelse "" };
    if (refused.why.len == 0) {
        if (there) {
            if (try c.machines.stub.attach(arena, stubAddress(m), c.stubSink(), m.os_id, &refused)) for (m.local_images) |p| try c.machines.stub.addImage(p);
        } else if (c.machines.attach(m.os_id)) {} else |err| refused.why = Launcher.whyNotAttached(err);
    }
    const good = refused.why.len == 0;
    if (good) {
        try c.attached.ensureUnusedCapacity(c.gpa, 1);
        startCounts(c);
        c.launch_or_attach_counter += 1;
        var unfrozen: [1]Handle = .{.zero};
        var ctrls: demon.RunCtrls = .{ .run_entities_are_processes = true, .run_entities_are_unfrozen = true };
        while (true) {
            const ev = try next_event.next(c, arena, m, &ctrls);
            switch (ev.kind) {
                .create_process => {
                    unfrozen[0] = ev.process;
                    ctrls.run_entities = &unfrozen;
                    c.attached.appendAssumeCapacity(ev.process);
                },
                .exit_process => if (ev.process.eql(unfrozen[0])) break,
                .halt, .exception, .@"error", .handshake_complete => break,
                else => {},
            }
        }
        // it has come, or never will
        c.launch_or_attach_counter -|= 1;
    }
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = .finished, .msg_id = m.msg_id, .os_id = if (good) m.os_id else 0 }});
    if (!good) try c.pushEvents(&.{.{ .kind = .@"error", .cause = refused.cause(), .msg_id = m.msg_id, .string = try arena.print("There was an error attaching to {s}: {s}", .{ if (m.path.len != 0) m.path else try arena.print("process {d}", .{m.os_id}), refused.why }) }});
}

/// Says the processes that run behind the stub at `m.stub`, over a
/// connection of its own where nothing is debugged through it.
pub fn listProcesses(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    var refused: Stub.Refused = .{ .why = beside(c, .stub) orelse "" };
    const list = if (refused.why.len != 0) null else try c.machines.stub.processes(arena, stubAddress(m), c.stubSink(), &refused);
    const got = list orelse {
        const text = try arena.print("The processes there could not be listed: {s}", .{refused.why});
        return c.pushEvents(&.{.{ .kind = .@"error", .cause = refused.cause(), .msg_id = m.msg_id, .string = text }});
    };
    var text: std.ArrayList(u8) = .empty;
    for (got) |p| if (std.mem.findAny(u8, p.name, "\t\n") == null) try text.print(arena, "{d}\t{s}\n", .{ p.pid, p.name });
    try c.pushEvents(&.{.{ .kind = .processes_listed, .msg_id = m.msg_id, .string = text.items }});
}

/// The connection to the stub is lost while nothing runs: what was behind it
/// is said gone. A run finds that itself.
pub fn stubLost(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    if (!c.machines.stub.isLost()) return;
    var ctrls: demon.RunCtrls = .{};
    while (c.machines.stub.has() or c.dmn_head < c.dmn_events.items.len) {
        const ev = try next_event.next(c, arena, m, &ctrls);
        if (ev.kind == .@"error") break;
    }
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = .finished, .msg_id = m.msg_id }});
}

/// Runs the process `p` alone until it ends, an error, or a halt; the
/// cause of the stop.
fn waitForExit(c: *Ctrl, arena: Allocator, m: *const Msg, p: Handle) !EventCause {
    const only = [1]Handle{p};
    var ctrls: demon.RunCtrls = .{ .run_entities = &only, .run_entities_are_processes = true, .run_entities_are_unfrozen = true };
    while (true) {
        const ev = try next_event.next(c, arena, m, &ctrls);
        switch (ev.kind) {
            .exit_process => if (ev.process.eql(p)) return .finished,
            .@"error" => return .@"error",
            .halt => if (!c.ending) return .interrupted_by_halt,
            else => {},
        }
    }
}

/// A crash dump closed, as Kill and Detach of its process do.
fn closeDump(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    try dumps.close(c, arena, m, m.entity);
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = .finished, .msg_id = m.msg_id }});
}

/// `d_ctrl_thread__kill`.
pub fn kill(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    if (types.isDump(m.entity)) return closeDump(c, arena, m);
    var cause: EventCause = .finished;
    const worked = c.machines.kill(m.entity, m.exit_code);
    if (worked) cause = try waitForExit(c, arena, m, m.entity);
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = cause, .msg_id = m.msg_id, .entity = if (worked) m.entity else .zero }});
}

/// `d_ctrl_thread__kill_all`.
pub fn killAll(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    try dumps.closeAll(c, arena, m);
    var tasks: std.ArrayList(Handle) = .empty;
    for (try c.store.ofKind(arena, .process)) |p| try tasks.append(arena, p.handle);
    var cause: EventCause = .finished;
    var ctrls: demon.RunCtrls = .{};
    if (tasks.items.len != 0) while (true) {
        var i: usize = 0;
        while (i < tasks.items.len) {
            if (c.machines.kill(tasks.items[i], m.exit_code)) {
                _ = tasks.swapRemove(i);
            } else i += 1;
        }
        const ev = try next_event.next(c, arena, m, &ctrls);
        switch (ev.kind) {
            .create_process => try tasks.append(arena, ev.process),
            .@"error" => {
                cause = .@"error";
                break;
            },
            .halt => if (!c.ending) {
                cause = .interrupted_by_halt;
                break;
            },
            else => {},
        }
        if (c.store.count(.process) == 0) break;
    };
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = cause, .msg_id = m.msg_id }});
}

/// `d_ctrl_thread__detach`; a process that cannot be let go stays, where
/// the reference runs it on until it ends. One that was launched, or started
/// by one that was, outlives the engine from then on.
pub fn detach(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    if (types.isDump(m.entity)) return closeDump(c, arena, m);
    const pid = if (c.store.fromHandle(m.entity)) |p| p.os_id else 0;
    // before it runs on, and may start another
    const free = if (types.sideOf(m.entity) != .local) true else if (c.launcher.jobs.letGo(c.gpa, pid)) true else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotLetGo => false,
    };
    const worked = try c.machines.detach(m.entity);
    const cause: EventCause = if (worked) try waitForExit(c, arena, m, m.entity) else .finished;
    try c.pushEvents(&.{.{ .kind = .stopped, .cause = cause, .msg_id = m.msg_id, .entity = if (worked) m.entity else .zero }});
    if (!worked) try c.pushEvents(&.{.{ .kind = .@"error", .msg_id = m.msg_id, .string = "The process could not be detached from" }});
    if (worked and !free) try c.pushEvents(&.{.{ .kind = .@"error", .msg_id = m.msg_id, .string = "The process was detached from, but it ends when RIPTIDE closes" }});
}

/// The engine ends: the processes attached to are let go, the others
/// killed. The reference asks before it closes, then ends them all.
pub fn end(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    c.ending = true;
    for (c.attached.items) |p| {
        if (try c.machines.detach(p)) _ = try waitForExit(c, arena, m, p);
    }
    try killAll(c, arena, m);
}

/// `D_MsgKind_SetModuleDebugInfoPath`: closes the old debug info, opens
/// the new.
pub fn setModuleDebugInfoPath(c: *Ctrl, arena: Allocator, m: *const Msg) !void {
    const module = c.store.fromHandle(m.entity) orelse return;
    const old = try c.dbgiKeyFromModule(module);
    if (!old.isZero()) c.di.close(old, false);
    const path = try paths.normalized(arena, m.path);
    const timestamp = paths.props(c.io, path).modified;
    if (path.len != 0) try c.di.open(try c.di.keyFromPathTimestamp(path, timestamp));
    try c.pushEvents(&.{.{ .kind = .module_debug_info_path_change, .msg_id = m.msg_id, .entity = m.entity, .string = path, .timestamp = timestamp }});
}
