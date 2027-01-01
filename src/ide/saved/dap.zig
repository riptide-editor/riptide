//! The sessions of a debug adapter as data (#842): the adapters go over as
//! they are (`running.zig`), with what of the protocol was agreed, what was
//! asked and not answered, and the stop as it was told, so that a program
//! goes on in the next interface. The debuggee's memory is asked for again.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const debug = @import("../../debug/__root__.zig");
const own = @import("own.zig").own;
const running = @import("running.zig");
const dap_group = @import("../debugger/dap_group.zig");
const Process = @import("../../project/Process.zig");

const Allocator = std.mem.Allocator;
const Client = riptide.dap.Client;
const Link = dap_group.Link;
const Session = debug.dap.Session;
const Memory = @FieldType(Session, "memory");
const Sent = @FieldType(Session, "bps");
const Values = @FieldType(Session, "values");

/// Of a list's items.
fn Item(comptime T: type, comptime field: []const u8) type {
    return std.meta.Child(@FieldType(@FieldType(T, field), "items"));
}

/// `Values`, but for its arena.
pub const Shown = struct {
    gen: u32 = 0,
    entries: []const Values.Entry = &.{},
    locals: ?[]const Values.Id = null,
    registers: ?[]const Values.Id = null,
    watches: []const Values.Watch = &.{},
    scopes: []const Values.Scope = &.{},
    hovers: []const Values.Watch = &.{},
    set_variable: bool = false,
    set_expression: bool = false,
    wanted: []const Values.Id = &.{},

    const lists = [_][]const u8{ "entries", "watches", "scopes", "hovers", "wanted" };
    const plain = [_][]const u8{ "gen", "set_variable", "set_expression" };

    fn take(v: *const Values) Shown {
        var out: Shown = .{ .locals = v.locals, .registers = v.registers };
        inline for (lists) |name| @field(out, name) = @field(v, name).items;
        inline for (plain) |name| @field(out, name) = @field(v, name);
        return out;
    }

    fn put(self: *const Shown, v: *Values) running.Error!void {
        const n = self.entries.len;
        for (self.entries) |e| try check(e.children orelse &.{}, n);
        for ([_][]const Values.Id{ self.locals orelse &.{}, self.registers orelse &.{}, self.wanted }) |ids| try check(ids, n);
        const a = v.allocator();
        inline for (lists) |name| try @field(v, name).appendSlice(a, try own(a, @field(self, name)));
        inline for (plain) |name| @field(v, name) = @field(self, name);
        v.locals = try own(a, self.locals);
        v.registers = try own(a, self.registers);
    }

    fn check(ids: []const Values.Id, n: usize) running.Error!void {
        for (ids) |id| if (id >= n) return error.BadSaved;
    }
};

/// `breakpoints.Sent`.
pub const Breakpoints = struct {
    list: []const Session.Breakpoint = &.{},
    files: []const []const u8 = &.{},
    functions_sent: bool = false,
    addresses_sent: bool = false,
    ids: []const Item(Sent, "ids") = &.{},
};

/// A member of the group: its `Session`, with its `Adapter`.
pub const One = struct {
    held: bool = false,
    unseen: bool = false,

    process: usize = 0,
    /// What came of a message whose rest is still to come.
    unread: []const u8 = "",
    next_seq: i64 = 1,
    pending: []const Item(Client, "pending") = &.{},
    log: []const u8 = "",
    heard: bool = false,
    end: ?Process.End = null,
    broken: ?[]const u8 = null,

    number: u32 = 1,
    state: Session.State = .starting,
    caps: @FieldType(Session, "caps") = .{},
    names: @FieldType(Session, "names") = debug.dap.adapters.default,
    program: []const u8 = "",
    /// As JSON.
    arguments: []const u8 = "null",
    attached: bool = false,
    dump: bool = false,
    process_id: u32 = 0,
    arch: riptide.debug.arch.Arch = .x64,
    killed: bool = false,
    let_go: bool = false,
    asked: []const Item(Session, "asked") = &.{},
    events: []const debug.engine.Event = &.{},
    configured: bool = false,
    launched: bool = false,
    configuration_done: bool = false,
    begun: bool = false,
    finished: bool = false,
    exit_code: i64 = 0,
    bps: Breakpoints = .{},
    threads: @FieldType(Session, "threads") = &.{},
    thread: ?i64 = null,
    frames_thread: ?i64 = null,
    frames: @FieldType(Session, "frames") = &.{},
    frames_done: bool = false,
    selected: usize = 0,
    stop_waits: bool = false,
    stop: @FieldType(Session, "stop") = null,
    pause_waits: bool = false,
    pausing: bool = false,
    entry_waits: bool = false,
    disconnect_asked: bool = false,
    values: Shown = .{},
    memory: struct { gen: u32 = 1, version: u64 = 0, writes: []const Memory.Write = &.{}, can_read: bool = false, can_write: bool = false } = .{},
    step_targets: @FieldType(Session, "step_targets") = &.{},
    step_targets_new: bool = false,
    stops: u64 = 0,
    watch_texts: []const []const u8 = &.{},
    modules: []const Item(Session, "modules") = &.{},

    /// The fields that are the session's of the same name.
    const plain = [_][]const u8{
        "number",             "state",            "caps",             "attached",  "dump",   "process_id",    "arch",        "killed",   "let_go",     "configured",  "launched",
        "configuration_done", "begun",            "finished",         "exit_code", "thread", "frames_thread", "frames_done", "selected", "stop_waits", "pause_waits", "pausing",
        "entry_waits",        "disconnect_asked", "step_targets_new", "stops",
    };
    /// And those with strings or lists, in `stop_arena`.
    const of_stop = [_][]const u8{ "threads", "frames", "stop", "step_targets" };

    fn take(giver: *running.Giver, m: *const Item(Link, "members")) Allocator.Error!One {
        const arena = giver.arena;
        const s = m.session;
        const x = s.adapter;
        const texts = try arena.alloc([]const u8, s.watch_texts.items.len);
        for (texts, s.watch_texts.items) |*to, t| to.* = t;
        const files = try arena.alloc([]const u8, s.bps.files.items.len);
        for (files, s.bps.files.items) |*to, f| to.* = f;
        var out: One = .{
            .held = m.held,
            .unseen = m.unseen,
            .process = try giver.process(x.process),
            .unread = x.reader.buf.items[x.reader.used..],
            .next_seq = x.client.next_seq,
            .pending = x.client.pending.items,
            .log = x.log.items,
            .heard = x.heard,
            .end = x.end,
            .broken = x.broken,
            .names = s.names,
            .program = s.program,
            .arguments = try std.json.Stringify.valueAlloc(arena, s.arguments, .{}),
            .asked = s.asked.items,
            .events = s.events.items,
            .bps = .{ .list = s.bps.list, .files = files, .functions_sent = s.bps.functions_sent, .addresses_sent = s.bps.addresses_sent, .ids = s.bps.ids.items },
            .values = .take(&s.values),
            .memory = .{ .gen = s.memory.gen, .version = s.memory.version, .writes = s.memory.writes.items, .can_read = s.memory.can_read, .can_write = s.memory.can_write },
            .watch_texts = texts,
            .modules = s.modules.items,
        };
        inline for (plain ++ of_stop) |name| @field(out, name) = @field(s, name);
        return out;
    }

    /// Fills `s`, just adopted.
    fn put(self: *const One, s: *Session) running.Error!void {
        const gpa = s.gpa;
        const last = s.launch_arena.allocator();
        const x = s.adapter;
        try x.reader.feed(gpa, self.unread);
        x.client.next_seq = self.next_seq;
        try x.client.pending.appendSlice(gpa, self.pending);
        try x.log.appendSlice(gpa, self.log);
        x.heard = self.heard;
        x.end = try own(last, self.end);
        x.broken = try own(last, self.broken);

        inline for (plain) |name| @field(s, name) = @field(self, name);
        inline for (of_stop) |name| @field(s, name) = try own(s.stop_arena.allocator(), @field(self, name));
        s.names = try own(last, self.names);
        s.program = try last.dupe(u8, self.program);
        s.arguments = std.json.parseFromSliceLeaky(std.json.Value, last, try last.dupe(u8, self.arguments), .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.BadSaved,
        };
        try s.asked.appendSlice(gpa, try own(s.purpose_arena.allocator(), self.asked));
        try s.events.appendSlice(gpa, try own(s.events_arena.allocator(), self.events));
        s.bps.list = try own(s.bps.arena.allocator(), self.bps.list);
        for (self.bps.files) |f| try keep(gpa, &s.bps.files, f);
        s.bps.functions_sent = self.bps.functions_sent;
        s.bps.addresses_sent = self.bps.addresses_sent;
        try s.bps.ids.appendSlice(gpa, self.bps.ids);
        try self.values.put(&s.values);
        s.memory.gen = self.memory.gen;
        s.memory.version = self.memory.version;
        s.memory.can_read = self.memory.can_read;
        s.memory.can_write = self.memory.can_write;
        try s.memory.writes.ensureUnusedCapacity(gpa, self.memory.writes.len);
        for (self.memory.writes) |w| s.memory.writes.appendAssumeCapacity(.{ .vaddr = w.vaddr, .data = try gpa.dupe(u8, w.data) });
        for (self.watch_texts) |t| try keep(gpa, &s.watch_texts, t);
        try s.modules.appendSlice(gpa, try own(s.module_arena.allocator(), self.modules));
    }

    fn keep(gpa: Allocator, list: *std.ArrayList([]u8), text: []const u8) Allocator.Error!void {
        try list.ensureUnusedCapacity(gpa, 1);
        list.appendAssumeCapacity(try gpa.dupe(u8, text));
    }
};

pub const Saved = struct {
    members: []const One = &.{},
    /// The one shown, by its place in `members`.
    session: ?usize = null,
    last_number: u32 = 0,
    holding: bool = false,
    relaunch: ?bool = null,
    detached: []const u32 = &.{},
    dumps: []const u32 = &.{},
    run_to: u32 = 0,

    pub fn take(giver: *running.Giver, link: *const Link) Allocator.Error!Saved {
        const members = try giver.arena.alloc(One, link.members.items.len);
        var shown: ?usize = null;
        for (members, link.members.items, 0..) |*to, *m, i| {
            to.* = try .take(giver, m);
            if (link.session == m.session) shown = i;
        }
        return .{ .members = members, .session = shown, .last_number = link.last_number, .holding = link.holding, .relaunch = link.relaunch, .detached = link.detached.items, .dumps = link.dumps.items, .run_to = link.run_to };
    }

    pub fn put(self: *const Saved, taker: *running.Taker, link: *Link) running.Error!void {
        const gpa = link.gpa;
        try link.members.ensureUnusedCapacity(gpa, self.members.len);
        for (self.members) |*x| {
            const s: *Session = try .adopt(gpa, taker.io, try taker.process(x.process));
            // the link has it from here on, to let go of
            link.members.appendAssumeCapacity(.{ .session = s, .held = x.held, .unseen = x.unseen });
            try x.put(s);
        }
        if (self.session) |i| {
            if (i >= self.members.len) return error.BadSaved;
            link.session = link.members.items[i].session;
        }
        link.last_number = self.last_number;
        link.holding = self.holding;
        link.relaunch = self.relaunch;
        link.run_to = self.run_to;
        try link.detached.appendSlice(gpa, self.detached);
        try link.dumps.appendSlice(gpa, self.dumps);
    }
};
