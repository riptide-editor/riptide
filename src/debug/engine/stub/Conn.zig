//! One connection to a stub and what is debugged through it: `riptide.debug.demon.link`'s
//! client with handles that say whose they are, and the processes, threads
//! and modules there are, which a lost connection ends as if they had ended.
//! The control thread's but for what asks about memory and registers.

const std = @import("std");
const build_options = @import("build_options");
const rstd = @import("rstd");
const riptide = @import("riptide");
const types = @import("../types.zig");
const Output = @import("../Output.zig");
const address_text = @import("../remote/address.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const demon = riptide.debug.demon;
const link = demon.link;
const Client = link.Client;
const Handle = types.Handle;
const RegBlock = riptide.debug.arch.x64.RegBlock;
const Conn = @This();

/// Where a stub is reached, `HOST:PORT` of this machine, and its secret,
/// where that is known.
pub const Address = struct { text: []const u8, secret: ?link.handshake.Secret };

/// Why nothing came of a launch or an attach.
pub const Refused = struct {
    /// In the arena.
    why: []const u8 = "",
    /// The stub says so of the program.
    there: bool = false,
    secret: bool = false,

    /// Of the event that says it.
    pub fn cause(r: Refused) types.EventCause {
        return if (r.secret) .wrong_secret else .null;
    }
};

/// Told on the connection's thread.
pub const Sink = struct {
    output: Output.Sink,
    /// The connection is lost.
    lost: *const fn (ctx: *anyopaque) void,
};

const Process = struct { handle: Handle, threads: std.ArrayList(Handle) = .empty, modules: std.ArrayList(Handle) = .empty };

/// Whose output is whose, by process ID.
const Id = struct { pid: u32, id: u64 };

gpa: Allocator,
io: Io,
/// In its handles.
number: u32,
address: []const u8 = "",
sink: Sink,
/// `link.Client`, whose type holds errors, whose numbers are each
/// compilation's own, so that the interface is not to look into it (#785).
client: ?*anyopaque = null,

/// Guards `ids`.
mutex: Io.Mutex = .init,
ids: std.ArrayList(Id) = .empty,

processes: std.ArrayList(Process) = .empty,
/// The IDs of those started or attached to that have not come yet.
pending: std.ArrayList(u32) = .empty,
/// The programs' images on this machine, as far as they are known.
images: std.ArrayList([]const u8) = .empty,

/// Connects, or says in `refused` what kept it from that.
pub fn open(gpa: Allocator, io: Io, arena: Allocator, number: u32, address: Address, sink: Sink, refused: *Refused) Allocator.Error!?*Conn {
    const at = address_text.parse(address.text) orelse {
        refused.why = try arena.print("\"{s}\" is no address, as 127.0.0.1:7274 is", .{address.text});
        return null;
    };
    // what goes over the connection is not encrypted
    if (!address_text.isLoopback(at)) {
        refused.why = try arena.print("{s} is not on this machine, and a stub is reached elsewhere only through a tunnel, such as SSH's", .{address.text});
        return null;
    }
    const secret = address.secret orelse {
        refused.* = .{ .why = try arena.print("the secret of the stub at {s} is not known", .{address.text}), .secret = true };
        return null;
    };
    const c = try gpa.create(Conn);
    c.* = .{ .gpa = gpa, .io = io, .number = types.stubNumber(number), .sink = sink };
    errdefer c.free();
    c.address = try gpa.dupe(u8, address.text);
    var about: link.handshake.About = .{};
    c.client = Client.open(gpa, io, at, &secret, build_options.version, .{ .ctx = c, .output = putOutput, .lost = lost }, .{}, &about) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        refused.* = .{ .why = try whyNot(arena, address.text, err, &about), .secret = err == error.WrongSecret };
        c.free();
        return null;
    };
    return c;
}

fn whyNot(arena: Allocator, at: []const u8, err: Client.OpenError, about: *const link.handshake.About) Allocator.Error![]const u8 {
    return switch (err) {
        error.ConnectionRefused => arena.print("nothing listens at {s}", .{at}),
        error.NoStub => arena.print("what answers at {s} is no stub of RIPTIDE's, or, at the end of a tunnel, no stub runs there", .{at}),
        error.NoAnswer => arena.print("{s} takes connections but says nothing", .{at}),
        error.OtherProtocol => arena.print("the stub at {s} is of RIPTIDE {s} and speaks protocol {d}, and this RIPTIDE, {s}, protocol {d}; take the {s} from this RIPTIDE's folder to that machine", .{ at, about.versionText(), about.protocol, build_options.version, link.handshake.protocol, "riptide-stub.exe" }),
        error.OtherMachine => arena.print("the stub at {s} is not on an x64 Windows machine", .{at}),
        error.Busy => arena.print("another debugger is connected to the stub at {s}", .{at}),
        error.WrongSecret => arena.print("the stub at {s} did not take the secret; it makes a new one at each start", .{at}),
        error.Impostor => arena.print("what answers at {s} does not know the secret itself, so it is not your stub; nothing was sent to it", .{at}),
        else => arena.print("{s} could not be reached ({t})", .{ at, err }),
    };
}

fn free(c: *Conn) void {
    c.gpa.free(c.address);
    c.ids.deinit(c.gpa);
    c.pending.deinit(c.gpa);
    for (c.processes.items) |*p| freeProcess(c.gpa, p);
    c.processes.deinit(c.gpa);
    for (c.images.items) |p| c.gpa.free(p);
    c.images.deinit(c.gpa);
    c.gpa.destroy(c);
}

fn freeProcess(gpa: Allocator, p: *Process) void {
    p.threads.deinit(gpa);
    p.modules.deinit(gpa);
}

/// Closes the connection, at which the stub ends what it started and lets go
/// what it attached to.
pub fn close(c: *Conn) void {
    c.stub().close();
    c.free();
}

fn stub(c: *const Conn) *Client {
    return @ptrCast(@alignCast(c.client));
}

pub fn isAt(c: *const Conn, address: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, c.address, " \t"), std.mem.trim(u8, address, " \t"));
}

pub fn isLost(c: *const Conn) bool {
    return c.stub().isLost();
}

/// Whether nothing is debugged through it, and nothing left to be said.
pub fn isOver(c: *const Conn) bool {
    return c.processes.items.len == 0 and c.pending.items.len == 0;
}

fn putOutput(ctx: *anyopaque, pid: u32, bytes: []const u8) void {
    const c: *Conn = @ptrCast(@alignCast(ctx));
    const id = blk: {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.ids.items) |x| if (x.pid == pid) break :blk x.id;
        return;
    };
    _ = c.sink.output.put(c.sink.output.ctx, id, bytes);
}

fn lost(ctx: *anyopaque) void {
    const c: *Conn = @ptrCast(@alignCast(ctx));
    c.sink.lost(c.sink.output.ctx);
}

/// Keeps where a program's image may be.
pub fn addImage(c: *Conn, path: []const u8) Allocator.Error!void {
    if (path.len == 0) return;
    for (c.images.items) |p| if (std.mem.eql(u8, p, path)) return;
    try c.images.ensureUnusedCapacity(c.gpa, 1);
    c.images.appendAssumeCapacity(try c.gpa.dupe(u8, path));
}

const gone = "the connection to the stub was lost";

pub fn launch(c: *Conn, arena: Allocator, params: link.messages.Launch, id: u64, refused: *Refused) Allocator.Error!?u32 {
    try c.pending.ensureUnusedCapacity(c.gpa, 1);
    {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        try c.ids.ensureUnusedCapacity(c.gpa, 1);
    }
    const result = c.stub().launch(arena, params) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        refused.why = gone;
        return null;
    };
    switch (result) {
        .refused => |why| {
            refused.* = .{ .why = why, .there = true };
            return null;
        },
        .pid => |pid| {
            c.pending.appendAssumeCapacity(pid);
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            for (c.ids.items) |*x| if (x.pid == pid) {
                x.id = id;
                return pid;
            };
            c.ids.appendAssumeCapacity(.{ .pid = pid, .id = id });
            return pid;
        },
    }
}

pub fn attach(c: *Conn, arena: Allocator, pid: u32, refused: *Refused) Allocator.Error!bool {
    try c.pending.ensureUnusedCapacity(c.gpa, 1);
    const why = c.stub().attach(arena, pid) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else gone;
    if (why) |text| {
        refused.why = text;
        return false;
    }
    c.pending.appendAssumeCapacity(pid);
    return true;
}

pub fn listed(c: *Conn, arena: Allocator, refused: *Refused) Allocator.Error!?[]const demon.ProcessInfo {
    return c.stub().processes(arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        refused.why = gone;
        return null;
    };
}

pub fn kill(c: *Conn, process: Handle, exit_code: u32) bool {
    return c.stub().kill(types.fromStub(process), exit_code) catch false;
}

pub fn detach(c: *Conn, process: Handle) Allocator.Error!bool {
    return c.stub().detach(types.fromStub(process)) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else false;
}

pub fn halt(c: *Conn) bool {
    return c.stub().halt();
}

/// Runs until something is to be said; the events, in `arena`. Of a lost
/// connection they say that all is gone.
pub fn run(c: *Conn, arena: Allocator, ctrls: demon.RunCtrls) Allocator.Error![]demon.Event {
    var there = ctrls;
    there.priority_thread = types.fromStub(ctrls.priority_thread);
    there.single_step_thread = types.fromStub(ctrls.single_step_thread);
    var entities: std.ArrayList(Handle) = .empty;
    for (ctrls.run_entities) |h| if (types.stubConnection(h) == c.number) try entities.append(arena, types.fromStub(h));
    there.run_entities = entities.items;
    var traps: std.ArrayList(demon.Trap) = .empty;
    for (ctrls.traps) |t| if (types.stubConnection(t.process) == c.number) {
        var x = t;
        x.process = types.fromStub(t.process);
        try traps.append(arena, x);
    };
    there.traps = traps.items;
    const events = c.stub().run(arena, there) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return c.departure(arena);
    };
    for (events) |*e| {
        for ([_]*Handle{ &e.process, &e.thread, &e.module }) |h| {
            if (h.isZero()) continue;
            h.* = types.toStub(h.*, c.number) orelse {
                c.stub().cut();
                return c.departure(arena);
            };
        }
        try c.follow(e);
    }
    return events;
}

fn processOf(c: *Conn, h: Handle) ?*Process {
    for (c.processes.items) |*p| if (p.handle.eql(h)) return p;
    return null;
}

fn remove(list: *std.ArrayList(Handle), h: Handle) void {
    for (list.items, 0..) |x, i| if (x.eql(h)) {
        _ = list.swapRemove(i);
        return;
    };
}

/// Keeps what there is.
fn follow(c: *Conn, e: *const demon.Event) Allocator.Error!void {
    switch (e.kind) {
        .create_process => {
            try c.processes.append(c.gpa, .{ .handle = e.process });
            for (c.pending.items, 0..) |pid, i| if (pid == e.code) {
                _ = c.pending.swapRemove(i);
                break;
            };
        },
        .exit_process => for (c.processes.items, 0..) |*p, i| if (p.handle.eql(e.process)) {
            freeProcess(c.gpa, p);
            _ = c.processes.swapRemove(i);
            break;
        },
        .create_thread => if (c.processOf(e.process)) |p| try p.threads.append(c.gpa, e.thread),
        .exit_thread => if (c.processOf(e.process)) |p| remove(&p.threads, e.thread),
        .load_module => if (c.processOf(e.process)) |p| try p.modules.append(c.gpa, e.module),
        .unload_module => if (c.processOf(e.process)) |p| remove(&p.modules, e.module),
        else => {},
    }
}

/// What a lost connection had, as if it had ended; what had not come yet
/// comes first.
fn departure(c: *Conn, arena: Allocator) Allocator.Error![]demon.Event {
    var out: std.ArrayList(demon.Event) = .empty;
    const text = "The connection to the stub was lost: there, what it started ends and what it attached to runs on";
    for (c.pending.items, 0..) |pid, i| {
        const h = types.toStub(.{ .index = types.stub_handles - 1 - @as(u32, @intCast(i)), .gen = std.math.maxInt(u32) }, c.number) orelse continue;
        try out.append(arena, .{ .kind = .create_process, .process = h, .arch = .x64, .code = pid });
        try out.append(arena, .{ .kind = .exit_process, .process = h, .arch = .x64, .string = text });
    }
    for (c.processes.items) |p| {
        for (p.threads.items) |t| try out.append(arena, .{ .kind = .exit_thread, .process = p.handle, .thread = t, .arch = .x64 });
        for (p.modules.items) |m| try out.append(arena, .{ .kind = .unload_module, .process = p.handle, .module = m, .arch = .x64 });
        try out.append(arena, .{ .kind = .exit_process, .process = p.handle, .arch = .x64, .string = text });
    }
    for (c.processes.items) |*p| freeProcess(c.gpa, p);
    c.processes.clearRetainingCapacity();
    c.pending.clearRetainingCapacity();
    return out.items;
}

pub fn read(c: *Conn, process: Handle, vaddr: u64, dst: []u8) u64 {
    return c.stub().read(types.fromStub(process), vaddr, dst) catch 0;
}

pub fn write(c: *Conn, process: Handle, vaddr: u64, src: []const u8) bool {
    return c.stub().write(types.fromStub(process), vaddr, src) catch false;
}

pub fn nextReadable(c: *Conn, process: Handle, vaddr: u64) ?demon.Range {
    return c.stub().nextReadable(types.fromStub(process), vaddr) catch null;
}

pub fn readRegs(c: *Conn, thread: Handle, dst: *RegBlock) Allocator.Error!bool {
    return c.stub().readRegs(types.fromStub(thread), dst) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else false;
}

pub fn writeRegs(c: *Conn, thread: Handle, src: *const RegBlock) Allocator.Error!bool {
    return c.stub().writeRegs(types.fromStub(thread), src) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else false;
}

pub fn moduleTlsVaddr(c: *Conn, thread: Handle, module: Handle) ?u64 {
    return c.stub().moduleTlsVaddr(types.fromStub(thread), types.fromStub(module)) catch null;
}
