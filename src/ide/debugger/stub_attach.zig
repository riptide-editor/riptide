//! Attach to a process of another machine, through the stub there (#952):
//! the stubs are those the project's targets name; one chosen lists its
//! processes, over the connection its secret opens (`StubSecrets.zig`),
//! and a process chosen is attached to. The `attach` command's text is a
//! stub's address, or a process's ID, `@` and that.

const std = @import("std");
const attach = @import("attach.zig");
const debug = @import("../../debug/__root__.zig");
const debugging = @import("../../project/debugging.zig");
const ui = @import("../../ui/__root__.zig");
const dap_link = @import("dap_link.zig");
const Frame = @import("../Frame.zig");

const Allocator = std.mem.Allocator;
const Item = ui.commands.Item;
const engine = debug.engine;

/// The lister's tag for a stub's processes.
pub const tag = "stub_processes";

/// The stub Attach goes to, and the process there, or its list where null.
pub const Wanted = struct {
    address: []const u8,
    pid: ?u32,
    /// The message sent; 0 while the secret is waited for.
    id: engine.MsgId = 0,

    pub fn deinit(w: Wanted, gpa: Allocator) void {
        gpa.free(w.address);
    }

    pub fn send(w: *Wanted, fr: *Frame, arena: Allocator) Allocator.Error!void {
        const d = &fr.debugger;
        const pid = w.pid orelse {
            w.id = try d.listThere(w.address);
            return;
        };
        try attach.begin(fr);
        try d.attachThere(pid, try d.stubs.listed.nameOf(arena, w.address, pid), w.address, try images(fr, d.msg_arena.allocator(), w.address));
        w.id = d.attach_id;
    }
};

/// A stub's processes, as the engine said them.
pub const Listed = struct {
    address: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,

    pub fn deinit(l: *Listed, gpa: Allocator) void {
        l.address.deinit(gpa);
        l.text.deinit(gpa);
    }

    const Row = struct { pid: []const u8, name: []const u8 };

    fn rows(l: *const Listed, arena: Allocator) Allocator.Error![]const Row {
        var out: std.ArrayList(Row) = .empty;
        var it = std.mem.tokenizeScalar(u8, l.text.items, '\n');
        while (it.next()) |line| {
            const pid, const name = std.mem.cutScalar(u8, line, '\t') orelse continue;
            try out.append(arena, .{ .pid = pid, .name = name });
        }
        return out.items;
    }

    /// The program of process `pid` of `address`; empty where not known.
    fn nameOf(l: *const Listed, arena: Allocator, address: []const u8, pid: u32) Allocator.Error![]const u8 {
        if (!std.ascii.eqlIgnoreCase(l.address.items, address)) return "";
        for (try l.rows(arena)) |r| if (std.fmt.parseInt(u32, r.pid, 10) catch null == pid) return r.name;
        return "";
    }
};

/// Whether `text` is one of a stub's, which is then asked, or refused.
pub fn run(fr: *Frame, text: []const u8) Allocator.Error!bool {
    const s = std.mem.trim(u8, text, " \t");
    const id, const address = std.mem.cutScalar(u8, s, '@') orelse .{ "", s };
    if (std.mem.findScalar(u8, address, ':') == null) return false;
    const pid: ?u32 = if (id.len == 0) null else std.fmt.parseInt(u32, id, 10) catch return false;
    const d = &fr.debugger;
    if (dap_link.inUse(fr)) {
        fr.setStatus("A stub is debugged through by RIPTIDE's own engine: take debug_adapter out of the project's settings");
        return true;
    }
    // the list would stop it, and say nothing of that
    if (d.running) {
        fr.setStatus("Halt the program first: a stub is asked while nothing runs");
        return true;
    }
    d.stubs.dropWanted();
    d.stubs.wanted = .{ .address = try d.gpa.dupe(u8, address), .pid = pid };
    return true;
}

/// What the engine says of what was asked: a list opens in the lister.
pub fn said(fr: *Frame, ev: engine.Event) Allocator.Error!void {
    const stubs = &fr.debugger.stubs;
    const w = stubs.wanted orelse return;
    if (w.id == 0 or ev.msg_id != w.id) return;
    switch (ev.kind) {
        .processes_listed => {
            const l = &stubs.listed;
            l.address.clearRetainingCapacity();
            l.text.clearRetainingCapacity();
            try l.address.appendSlice(stubs.gpa, w.address);
            try l.text.appendSlice(stubs.gpa, ev.string);
            fr.lister.openItems(tag, .zero);
            stubs.dropWanted();
        },
        .@"error" => stubs.dropWanted(),
        // one refused says so with the error that follows
        .stopped => if (ev.os_id != 0) stubs.dropWanted(),
        else => {},
    }
}

fn targets(fr: *const Frame) []const debugging.Target {
    return if (fr.projects.current) |*p| p.settings.debugging.targets.items else &.{};
}

fn addressOf(t: debugging.Target) []const u8 {
    return std.mem.trim(u8, t.address, " \t");
}

/// A row for each stub, which lists its processes.
pub fn stubItems(fr: *const Frame, arena: Allocator, out: *std.ArrayList(Item)) Allocator.Error!void {
    const first = out.items.len;
    next: for (targets(fr)) |t| {
        const address = addressOf(t);
        if (address.len == 0) continue;
        for (out.items[first..]) |x| if (std.ascii.eqlIgnoreCase(x.detail, address)) continue :next;
        const a = try arena.dupe(u8, address);
        try out.append(arena, .{ .name = "Processes of another machine", .detail = a, .command = "attach", .string = a });
    }
}

/// The programs here of the targets there, absolute, in `a`.
fn images(fr: *Frame, a: Allocator, address: []const u8) Allocator.Error![]const []const u8 {
    const root = if (fr.projects.current) |*p| p.root else return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (targets(fr)) |t| {
        const exe = std.mem.trim(u8, t.executable, " \t");
        if (exe.len == 0 or !std.ascii.eqlIgnoreCase(addressOf(t), address)) continue;
        try out.append(a, try a.dupe(u8, try debugging.absolute(a, root, exe)));
    }
    return out.items;
}

/// The lister's rows of the processes listed, but those debugged.
pub fn items(fr: *Frame, arena: Allocator) Allocator.Error![]const Item {
    const l = &fr.debugger.stubs.listed;
    const have = try attach.debugged(fr, arena);
    var out: std.ArrayList(Item) = .empty;
    next: for (try l.rows(arena)) |r| {
        const pid = std.fmt.parseInt(u32, r.pid, 10) catch continue;
        if (pid == 0) continue;
        for (have) |x| if (engine.isStub(x.handle) and x.os_id == pid) continue :next;
        try out.append(arena, .{ .name = r.name, .detail = r.pid, .command = "attach", .string = try arena.print("{s}@{s}", .{ r.pid, l.address.items }) });
    }
    return out.items;
}
