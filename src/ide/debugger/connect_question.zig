//! The question before Run connects to a gdb server on another machine
//! (#919), as the protocol has neither authentication nor encryption. An
//! address the user allows is not asked about again until RIPTIDE closes;
//! it is written nowhere.

const std = @import("std");
const debug = @import("../../debug/__root__.zig");
const popup = @import("../popup.zig");
const project = @import("../../project/__root__.zig");
const ui = @import("../../ui/__root__.zig");
const Debugger = @import("Debugger.zig");
const Frame = @import("../Frame.zig");

const Allocator = std.mem.Allocator;
const Target = project.debugging.Target;
const core = ui.core;
const gdb_address = debug.engine.gdb_address;

/// The address, and the launch that waits for the answer.
pub const Asked = struct { address: []u8, cmd: Debugger.Cmd, only: ?usize };

pub const ConnectQuestion = struct {
    gpa: Allocator,
    asked: ?Asked = null,
    /// It was asked since the frame looked.
    new: bool = false,
    allowed: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) ConnectQuestion {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ConnectQuestion) void {
        self.withdraw();
        for (self.allowed.items) |a| self.gpa.free(a);
        self.allowed.deinit(self.gpa);
    }

    fn withdraw(self: *ConnectQuestion) void {
        if (self.asked) |a| self.gpa.free(a.address);
        self.asked = null;
    }

    /// Whether the launch `cmd` of `targets`, the one numbered `only` where
    /// it is of one, waits until the user has answered.
    pub fn asksFirst(self: *ConnectQuestion, cmd: Debugger.Cmd, targets: []const Target, only: ?usize) Allocator.Error!bool {
        for (targets) |t| {
            if (!t.enabled and targets.len != 1) continue;
            if (!elsewhere(t.gdb) or self.has(t.gdb)) continue;
            const own = try self.gpa.dupe(u8, std.mem.trim(u8, t.gdb, " \t"));
            self.withdraw();
            self.asked = .{ .address = own, .cmd = cmd, .only = only };
            self.new = true;
            return true;
        }
        return false;
    }

    /// Whether the user has allowed the address `text`.
    pub fn has(self: *const ConnectQuestion, text: []const u8) bool {
        const a = gdb_address.parse(text) orelse return false;
        for (self.allowed.items) |x| if (gdb_address.parse(x)) |b| if (a.eql(&b)) return true;
        return false;
    }
};

/// Whether `text` is an address of another machine.
fn elsewhere(text: []const u8) bool {
    return !gdb_address.isLoopback(gdb_address.parse(text) orelse return false);
}

/// Asks the question over `window` (from `popup.build`).
pub fn build(fr: *Frame, s: *core.State, window: core.Bounds) core.Error!void {
    const asked = fr.debugger.connect_question.asked orelse return;
    const title = try s.buildArena().print("Connect to {s}, on another machine?", .{asked.address});
    const detail = "A gdb server asks for no password and encrypts nothing: whoever is on the way can read and change what is sent. An SSH tunnel to an address of this machine is safer.";
    const choice = try popup.askWith(fr, s, title, detail, .{ .yes = "Connect", .no = "Cancel" }, window) orelse return;
    if (choice != .yes) fr.setStatus(try s.buildArena().print("Not connected to {s}", .{asked.address}));
    try answer(&fr.debugger, choice == .yes);
}

/// The user's answer: the launch goes on, or does not.
pub fn answer(d: *Debugger, yes: bool) Allocator.Error!void {
    const q = &d.connect_question;
    const a = q.asked orelse return;
    if (!yes) {
        d.endRunTo();
        return q.withdraw();
    }
    try q.allowed.append(q.gpa, a.address);
    q.asked = null;
    d.launch_only = a.only;
    try d.push(a.cmd);
}
