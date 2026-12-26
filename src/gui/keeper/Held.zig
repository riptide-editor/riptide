//! A terminal as the keeper has it: its shell on rstd's console server
//! (`shell_pty.zig`), the screen that is written into, and, while a window
//! shows it, what is done to that screen since the window was last told.

const std = @import("std");
const rstd = @import("rstd");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const Pty = @import("../../ide/terminal/Pty.zig");
const idle = @import("idle.zig");
const shell_pty = @import("../../ide/terminal/shell_pty.zig");
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Wake = @import("../../project/Process.zig").Wake;
const replay = rstd.vt.replay;
const windows = rstd.windows;

const Held = @This();

/// Of what was done to the screen, waiting for a window that does not read:
/// past it the screen is sent anew.
const most_waiting = 4 << 20;
/// How often a screen in the middle of a sequence is looked at again before
/// the sequence is ended.
const patience = 5;

gpa: Allocator,
/// Of `kept`'s strings.
arena: std.heap.ArenaAllocator,
kept: Keeping.Kept,
/// Seconds since 1970.
since: i64,
/// The window's own when it was started.
environ: std.process.Environ.Map,
base: shell_pty.Base,
screen: rstd.vt.Screen,
pty: Pty,
/// `pty`'s, of `screen` and what follows it.
lock: Pty.Lock,
record: replay.Recorder,
/// Whether the window shows it, and is to have the screen first.
shown: bool = false,
anew: bool = false,
half: u8 = 0,
/// Whether a `resize` of the window's is to be answered.
sized: bool = false,
/// Whether the window knows that it ended.
told: bool = false,
/// The programs in it when it was first typed into, in `arena`.
before: ?[]const idle.Program = null,

pub const StartError = Pty.StartError || error{BadStart};

/// Starts `s`; `wake` is told when there is something for the window.
pub fn start(gpa: Allocator, io: std.Io, number: u32, s: *const wire.Start, wake: Wake) StartError!*Held {
    const self = try gpa.create(Held);
    errdefer gpa.destroy(self);
    self.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .kept = undefined,
        .since = std.Io.Timestamp.now(io, .real).toSeconds(),
        .environ = .init(gpa),
        .base = undefined,
        .screen = undefined,
        .pty = undefined,
        .lock = undefined,
        .record = .{ .gpa = gpa, .limit = most_waiting },
    };
    errdefer self.arena.deinit();
    errdefer self.environ.deinit();
    errdefer self.record.deinit();
    const arena = self.arena.allocator();
    self.kept = .{
        .number = number,
        .keep = .{ .tab = s.keep.tab, .expr = try arena.dupe(u8, s.keep.expr), .title = try arena.dupe(u8, s.keep.title), .agent = s.keep.agent, .rerun = s.keep.rerun, .lines = s.keep.lines },
        .command = try arena.dupe(u8, s.command),
        .cwd = try arena.dupe(u8, s.cwd),
        .env = env: {
            const out = try arena.alloc(Keeping.Var, s.env.len);
            for (out, s.env) |*to, v| to.* = .{ .name = try arena.dupe(u8, v.name), .value = try arena.dupe(u8, v.value) };
            break :env out;
        },
    };
    for (s.base) |v| {
        if (!std.process.Environ.Map.validateKeyForPut(v.name)) return error.BadStart;
        try self.environ.put(v.name, v.value);
    }
    self.base = .{ .io = io, .environ = &self.environ, .other = true };
    const size: Pty.Size = .{ .columns = std.math.clamp(s.size.columns, 1, 1000), .rows = std.math.clamp(s.size.rows, 1, 1000) };
    self.screen = try .init(gpa, size.columns, size.rows, s.keep.lines);
    errdefer self.screen.deinit();
    replay.apply(&self.screen, s.screen) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadOperation => return error.BadStart,
    };
    self.pty = try shell_pty.starter(&self.base).open(gpa, s.command, s.cwd, self.kept.env, .{ .size = size, .host = .server, .screen = &self.screen }, wake);
    self.lock = self.pty.lock orelse {
        self.pty.close();
        return error.CannotStart;
    };
    return self;
}

/// Ends what runs in it, which takes a moment.
pub fn end(self: *Held) void {
    self.pty.close();
    self.screen.deinit();
    self.record.deinit();
    self.environ.deinit();
    self.arena.deinit();
    self.gpa.destroy(self);
}

/// The window shows it from now on, in `tab`.
pub fn show(self: *Held, tab: u64) void {
    self.kept.keep.tab = tab;
    self.shown = true;
    self.anew = true;
    self.told = false;
}

/// The window is gone, or its tab.
pub fn hide(self: *Held) void {
    self.lock.hold();
    defer self.lock.letGo();
    self.screen.effects.follower = null;
    self.record.clear();
    self.shown = false;
    self.sized = false;
}

/// Bytes the window has for the program.
pub fn input(self: *Held, bytes: []const u8) Allocator.Error!void {
    if (self.before == null) self.before = try self.programs(self.arena.allocator());
    try self.pty.write(bytes);
}

pub fn setColors(self: *Held, colors: rstd.vt.Screen.Colors) void {
    self.lock.hold();
    defer self.lock.letGo();
    self.screen.setColors(colors);
}

pub fn exit(self: *const Held) ?u32 {
    return self.pty.exitCode();
}

/// Whether nothing runs in it.
pub fn isIdle(self: *const Held) Allocator.Error!bool {
    if (self.exit() != null) return true;
    // an agent, or a command of one, which is no shell
    if (self.kept.keep.agent != null or !self.kept.keep.rerun) return false;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const now = try self.programs(arena_state.allocator()) orelse return false;
    return idle.isIdle(now, self.before, shell_pty.terminalOf(self.pty).reading());
}

/// What runs in it, its own program first, in `arena`; null where that
/// cannot be asked.
fn programs(self: *const Held, arena: Allocator) Allocator.Error!?[]const idle.Program {
    const ids = shell_pty.terminalOf(self.pty).programs(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotQuery => return null,
    };
    const out = try arena.alloc(idle.Program, ids.len);
    for (out, ids) |*p, pid| p.* = .{ .pid = pid, .name = idle.nameOf(try windows.process.programOf(arena, pid) orelse "") };
    return out;
}

pub fn item(self: *const Held) wire.Item {
    return .{
        .number = self.kept.number,
        .kind = "terminal",
        .title = if (self.kept.keep.title.len != 0) self.kept.keep.title else self.kept.keep.expr,
        .command = self.kept.command,
        .folder = self.kept.cwd,
        .since = self.since,
        .exit = self.exit(),
    };
}

/// Appends to `out` what the window is to have of it now; whether it is to
/// be asked again soon.
pub fn gather(self: *Held, out: *std.ArrayList(u8)) Allocator.Error!bool {
    if (!self.shown) return false;
    const gpa = self.gpa;
    const number = self.kept.number;
    // before its output, all of which is there then
    const code = self.exit();
    // what comes from here on is told of anew
    var nothing: std.ArrayList(u8) = .empty;
    try self.pty.take(gpa, &nothing);
    var again = false;
    {
        self.lock.hold();
        defer self.lock.letGo();
        if (self.anew or self.record.lost) {
            again = !try self.sendScreen(out);
        } else if (self.record.bytes.items.len != 0) {
            try wire.append(gpa, out, .output, number, self.record.bytes.items);
            self.record.clear();
        }
    }
    if (again) return true;
    if (self.sized) try wire.append(gpa, out, .sized, number, "");
    self.sized = false;
    if (!self.told) if (code) |c| {
        try wire.appendValue(gpa, out, .ended, number, wire.Ended{ .code = c });
        self.told = true;
    };
    return false;
}

/// The screen as it is, with its lock held; false while a sequence is half there.
fn sendScreen(self: *Held, out: *std.ArrayList(u8)) Allocator.Error!bool {
    var whole: replay.Recorder = .{ .gpa = self.gpa };
    defer whole.deinit();
    replay.snapshot(self.gpa, &self.screen, self.screen.history.count, &whole) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.HalfSequence => {
            self.half += 1;
            // CAN ends one that its program does not
            if (self.half == patience) self.screen.feed("\x18");
            return false;
        },
    };
    self.half = 0;
    try wire.append(self.gpa, out, .screen, self.kept.number, whole.bytes.items);
    self.record.clear();
    self.screen.effects.follower = self.record.follower();
    self.anew = false;
    return true;
}
