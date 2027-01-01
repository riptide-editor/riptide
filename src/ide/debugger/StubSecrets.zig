//! The secrets of the stubs (#766) that targets with an `address` are
//! debugged through: asked for in the window before a launch, as the stub
//! shows it on its console, kept in memory until the window closes, and
//! never in a project's file, the session, a log or what is said.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const commands = @import("commands.zig");
const stub_attach = @import("stub_attach.zig");
const popup = @import("../popup.zig");
const ui = @import("../../ui/__root__.zig");
const Debugger = @import("Debugger.zig");
const Frame = @import("../Frame.zig");

const Allocator = std.mem.Allocator;
const core = ui.core;
const Secret = riptide.debug.demon.link.handshake.Secret;
const StubSecrets = @This();

const Known = struct { address: []const u8, secret: Secret };

/// Why it is asked for.
const Why = enum { unknown, refused, no_secret };

const Launch = struct { cmd: Debugger.Cmd, only: ?usize };

gpa: Allocator,
known: std.ArrayList(Known) = .empty,
/// The stub whose secret is asked for, in `gpa`; the commands wait for it.
asked: ?[]const u8 = null,
why: Why = .unknown,
input: [Secret.text_size + 33]u8 = undefined,
edit: ui.widgets.Edit = .{ .buffer = &.{} },
/// The last launch through a stub, to be made again with another secret.
last: ?Launch = null,
/// Its stub, one of `known`'s until that is forgotten.
last_address: []const u8 = "",
/// What Attach asks of a stub (#952).
wanted: ?stub_attach.Wanted = null,
/// The processes last listed, for the lister.
listed: stub_attach.Listed = .{},

pub fn init(gpa: Allocator) StubSecrets {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *StubSecrets) void {
    while (self.known.items.len != 0) self.forgetAt(0);
    self.known.deinit(self.gpa);
    self.endQuestion();
    self.dropWanted();
    self.listed.deinit(self.gpa);
}

pub fn dropWanted(self: *StubSecrets) void {
    if (self.wanted) |w| w.deinit(self.gpa);
    self.wanted = null;
}

fn endQuestion(self: *StubSecrets) void {
    if (self.asked) |a| self.gpa.free(a);
    self.asked = null;
    std.crypto.secureZero(u8, &self.input);
    self.edit = .{ .buffer = &.{} };
}

fn forgetAt(self: *StubSecrets, i: usize) void {
    std.crypto.secureZero(u8, &self.known.items[i].secret.bytes);
    self.gpa.free(self.known.orderedRemove(i).address);
}

fn indexOf(self: *const StubSecrets, address: []const u8) ?usize {
    const at = std.mem.trim(u8, address, " \t");
    for (self.known.items, 0..) |k, i| if (std.ascii.eqlIgnoreCase(k.address, at)) return i;
    return null;
}

/// The secret of the stub at `address`, where it was given.
pub fn of(self: *const StubSecrets, address: []const u8) ?Secret {
    return if (self.indexOf(address)) |i| self.known.items[i].secret else null;
}

/// Keeps the secret of the stub at `address`.
pub fn put(self: *StubSecrets, address: []const u8, secret: Secret) Allocator.Error!void {
    if (self.indexOf(address)) |i| {
        self.known.items[i].secret = secret;
        return;
    }
    try self.known.ensureUnusedCapacity(self.gpa, 1);
    self.known.appendAssumeCapacity(.{ .address = try self.gpa.dupe(u8, std.mem.trim(u8, address, " \t")), .secret = secret });
}

fn ask(self: *StubSecrets, fr: *Frame, address: []const u8) Allocator.Error!void {
    const why: Why = if (self.why == .refused) .refused else .unknown;
    self.endQuestion();
    self.asked = try self.gpa.dupe(u8, std.mem.trim(u8, address, " \t"));
    self.why = why;
    fr.popup_keys.reset();
}

/// The launch the waiting commands make, if any.
fn launchOf(d: *const Debugger) ?Debugger.Cmd {
    for (d.cmds.items) |cmd| switch (cmd) {
        .launch_and_run, .restart => return .launch_and_run,
        .launch_and_step_into => return cmd,
        .run => if (d.processes == 0 and !d.running) return .launch_and_run,
        .step_into, .step_over => if (d.processes == 0 and !d.running) return .launch_and_step_into,
        else => {},
    };
    return null;
}

/// Whether the debugger's commands wait, as a launch among them goes
/// through a stub whose secret is not known, which is then asked for.
pub fn waits(fr: *Frame, arena: Allocator) Allocator.Error!bool {
    const d = &fr.debugger;
    const self = &d.stubs;
    if (self.asked != null) return true;
    if (self.wanted) |*w| if (w.id == 0) {
        if (self.indexOf(w.address) == null) {
            try self.ask(fr, w.address);
            return true;
        }
        try w.send(fr, arena);
        return false;
    };
    const cmd = launchOf(d) orelse return false;
    const p = if (fr.projects.current) |*p| p else return false;
    const list = Debugger.launchable(try commands.targetsOf(fr, arena, p.settings.debugging.targets.items));
    for (list) |t| {
        const address = std.mem.trim(u8, t.address, " \t");
        if (address.len == 0 or !(t.enabled or list.len == 1)) continue;
        const i = self.indexOf(address) orelse {
            try self.ask(fr, address);
            return true;
        };
        self.last = .{ .cmd = cmd, .only = d.launch_only };
        self.last_address = self.known.items[i].address;
    }
    return false;
}

/// The stub did not take the secret of the last launch: it is forgotten,
/// and the launch made again, which asks for another.
pub fn refused(fr: *Frame) Allocator.Error!void {
    const d = &fr.debugger;
    const self = &d.stubs;
    if (self.wanted) |*w| if (w.id != 0) {
        w.id = 0;
        if (self.indexOf(w.address)) |i| self.forgetAt(i);
        self.why = .refused;
        return;
    };
    const last = self.last orelse return;
    const i = self.indexOf(self.last_address) orelse return;
    self.last = null;
    self.last_address = "";
    self.forgetAt(i);
    self.why = .refused;
    d.launch_only = last.only;
    try d.push(last.cmd);
}

/// Asks the question over `window` (from `popup.build`): with an answer the
/// commands go on, without one the launch is dropped.
pub fn build(fr: *Frame, s: *core.State, window: core.Bounds) core.Error!void {
    const d = &fr.debugger;
    const self = &d.stubs;
    const address = self.asked orelse return;
    self.edit.buffer = &self.input;
    // the letters are the field's, not commands
    fr.text_edit_mode = true;
    const arena = s.buildArena();
    const detail = try arena.print("{s}The stub at {s} shows it on its console. RIPTIDE keeps it in memory until it closes, and writes it nowhere.", .{ switch (self.why) {
        .unknown => "",
        .refused => "The stub did not take the one it was given; it makes a new one at each start.\n",
        .no_secret => "That was no secret: one has 26 letters and digits.\n",
    }, address });
    const answer = try popup.askWith(fr, s, "The secret of the stub", detail, .{ .yes = "Connect", .no = "Cancel", .field = &self.edit }, window) orelse return;
    if (answer == .yes) {
        const secret = Secret.parse(self.edit.text()) orelse {
            self.why = .no_secret;
            return;
        };
        try self.put(address, secret);
    } else {
        const what = if (self.wanted != null) "Not connected" else "Not started";
        fr.setStatus(try arena.print("{s}: the secret of the stub at {s} was not given", .{ what, address }));
        self.dropWanted();
        d.cmds.clearRetainingCapacity();
        d.launch_only = null;
        d.endRunTo();
    }
    self.why = .unknown;
    self.endQuestion();
    s.is_animating = true;
}
