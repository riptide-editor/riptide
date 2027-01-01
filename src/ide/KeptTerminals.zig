//! The terminals over a restart (#772, #892; `docs/design.md`, "At a close,
//! and after"): with the user file's `keep_running`, those in which
//! something runs go on in the project's keeper when the window closes, as do
//! its builds and agents (`KeptProcesses.zig`), and the next window shows
//! them again. A shell in which nothing runs ends, and
//! its tab gets a new one in the same folder, under the old text, which the
//! session has.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const Frame = @import("Frame.zig");
const acp = @import("agents/__root__.zig").acp;
const KeptProcesses = @import("KeptProcesses.zig");
const Keeping = @import("terminal/Keeping.zig");
const Terminals = @import("terminal/Terminals.zig");
const kept = @import("session/kept.zig");
const settings_text = @import("settings_text.zig");
const terminal_panel = @import("terminal_panel.zig");
const terminal_view = @import("terminal_view.zig");
const panels = @import("../ui/__root__.zig").panels;

const Allocator = std.mem.Allocator;
const Old = Terminals.Old;

const KeptTerminals = @This();

/// The user file's setting: off unless it is 1 or `true`.
pub const setting_name = "keep_running";

/// The lines of an ended shell that the session keeps.
const old_lines = 1000;

gpa: Allocator,
on: bool = false,
/// The window's; none where nothing can be kept.
link: ?Keeping = null,
/// Of tabs that have not been shown since; strings in `gpa`.
old: std.ArrayList(Old) = .empty,
/// The tabs whose shells end with the window, once `closing`.
ends: std.ArrayList(u64) = .empty,

pub fn init(gpa: Allocator, user: ?[]const u8) Allocator.Error!KeptTerminals {
    return .{ .gpa = gpa, .on = if (user) |text| try settings_text.readFlag(gpa, text, setting_name, false) else false };
}

pub fn deinit(self: *KeptTerminals) void {
    for (self.old.items) |*o| self.free(o);
    self.old.deinit(self.gpa);
    self.ends.deinit(self.gpa);
}

fn free(self: *const KeptTerminals, o: *const Old) void {
    self.gpa.free(o.folder);
    self.gpa.free(o.text);
}

/// The setting as config text; none for the default.
pub fn write(self: *const KeptTerminals, gpa: Allocator) Allocator.Error![]u8 {
    return settings_text.writeFlag(gpa, setting_name, self.on, false);
}

/// Turns the setting on or off, for the terminals opened from now on; those
/// that a keeper has already end with the window once it is off.
pub fn turn(fr: *Frame, on: bool) Allocator.Error!void {
    fr.kept_terminals.on = on;
    try begin(fr, .files);
}

/// The window has the project's session now, or none: shows what its keeper
/// has, in the tabs it was in where these are the ones restored.
pub fn begin(fr: *Frame, how: kept.How) Allocator.Error!void {
    const self = &fr.kept_terminals;
    const link = self.link orelse return;
    const store = if (fr.session.store) |*s| s else return link.stop();
    if (!self.on) return link.stop();
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var has: Keeping.Has = .{};
    switch (try link.use(arena, store.path, store.root, &has)) {
        .none, .kept => {},
        .in_use => fr.setStatus("Another window has what runs in this project's terminals: what this one starts ends with it"),
        .other_version => fr.setStatus("What runs in this project's terminals was started by another version of RIPTIDE, and stays with it: what this one starts ends with it"),
        .no_answer => fr.setStatus("The keeper of this project's terminals does not answer: what this window starts ends with it"),
        .out_of_memory => return error.OutOfMemory,
    }
    const moves = try arena.alloc(KeptProcesses.Move, has.terminals.len);
    for (moves, has.terminals) |*m, *k| m.* = .{ .from = k.keep.tab, .to = try show(fr, link, k, how) };
    try KeptProcesses.show(fr, link, arena, &has, moves, how);
}

/// Shows `k` in its tab, or in a new one, whose number it returns.
fn show(fr: *Frame, link: Keeping, k: *const Keeping.Kept, how: kept.How) Allocator.Error!u64 {
    const t = tabOf(fr, k, how) orelse new: {
        const t = try fr.tree.openTab(try terminal_panel.get(fr), viewOf(k));
        try fr.tree.setTabExpr(t, k.keep.expr);
        break :new t;
    };
    fr.kept_terminals.forget(t.id);
    const gpa = fr.terminals.gpa;
    const screen = try gpa.create(rstd.vt.Screen);
    screen.* = rstd.vt.Screen.init(gpa, 80, 24, fr.terminals.profiles.lines()) catch |err| {
        gpa.destroy(screen);
        return err;
    };
    // the tab's session has them from here on
    const s = fr.terminals.adopt(t.id, screen, null) catch |err| {
        screen.deinit();
        gpa.destroy(screen);
        return err;
    };
    s.command = try gpa.dupe(u8, k.command);
    s.title = try gpa.dupe(u8, k.keep.title);
    s.cwd = try gpa.dupe(u8, k.cwd);
    s.env = try Terminals.dupeEnv(gpa, k.env);
    s.agent = k.keep.agent;
    s.rerun = k.keep.rerun;
    s.expr = try gpa.dupe(u8, k.keep.expr);
    s.seen = s.mark();
    s.seen_version = screen.version;
    s.pty = link.take(gpa, k.number, t.id, screen, fr.terminals.wake) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotStart => null,
    };
    s.failed = s.pty == null;
    s.setKeys();
    if (s.agent) |a| {
        try acp.Agents.watchFiles(fr, fr.io orelse return t.id, k.cwd);
        try fr.mcp.goOn(k.env);
        if (a == .claude) try fr.claude_ide.goOn(fr, k.env);
        fr.terminals.agent_tab = t.id;
        fr.last_agent_tab = t.id;
    }
    return t.id;
}

/// An agent's command is no shell, and its view starts none.
fn viewOf(k: *const Keeping.Kept) []const u8 {
    return if (k.keep.rerun) terminal_view.name else terminal_view.command_name;
}

fn tabOf(fr: *const Frame, k: *const Keeping.Kept, how: kept.How) ?*panels.Tab {
    if (how != .window) return null;
    const t = fr.tree.tabFromId(k.keep.tab) orelse return null;
    return if (std.mem.eql(u8, t.view, viewOf(k)) and fr.terminals.of(t.id) == null) t else null;
}

/// What the tab `tab` showed when the window was last closed.
pub fn oldOf(self: *const KeptTerminals, tab: u64) ?*const Old {
    for (self.old.items) |*o| if (o.tab == tab) return o;
    return null;
}

/// The tab has a shell now.
pub fn forget(self: *KeptTerminals, tab: u64) void {
    for (self.old.items, 0..) |*o, i| if (o.tab == tab) {
        self.free(o);
        _ = self.old.swapRemove(i);
        return;
    };
}

/// Adds `list`, a session's, whose strings are another's.
pub fn put(self: *KeptTerminals, list: []const Old) Allocator.Error!void {
    for (list) |*o| {
        const folder = try self.gpa.dupe(u8, o.folder);
        errdefer self.gpa.free(folder);
        const text = try self.gpa.dupe(u8, o.text);
        errdefer self.gpa.free(text);
        self.forget(o.tab);
        try self.old.append(self.gpa, .{ .tab = o.tab, .folder = folder, .columns = o.columns, .text = text });
    }
}

/// How the shell of `tab` starts: `s`, in the folder the old one was in and
/// under its text, and in a keeper where the setting says so.
pub fn startOf(fr: *const Frame, tab: *const panels.Tab, s: Terminals.Start) Terminals.Start {
    var out = s;
    const self = &fr.kept_terminals;
    if (self.on) out.expr = tab.expr;
    const old = self.oldOf(tab.id) orelse return out;
    out.old = old;
    if (old.folder.len != 0 and isFolder(fr, old.folder)) out.cwd = old.folder;
    return out;
}

fn isFolder(fr: *const Frame, path: []const u8) bool {
    const io = fr.io orelse return false;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return false;
    dir.close(io);
    return true;
}

/// The window is about to close: notes which shells end with it and what
/// they leave, for the session to have.
pub fn closing(fr: *Frame) Allocator.Error!void {
    const self = &fr.kept_terminals;
    self.ends.clearRetainingCapacity();
    if (!self.on) return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const staying: []const u64 = if (self.link) |l| try l.staying(arena) else &.{};
    for (fr.terminals.list.items) |s| {
        if (std.mem.findScalar(u64, staying, s.tab) != null or KeptProcesses.isWanted(fr, s.tab)) continue;
        try self.ends.append(self.gpa, s.tab);
        const tab = fr.tree.tabFromId(s.tab) orelse continue;
        if (!std.mem.eql(u8, tab.view, terminal_view.name) or s.agent != null) continue;
        try self.put(&.{try leftBy(arena, s)});
    }
}

/// What the shell of `s` leaves, in `arena`.
fn leftBy(arena: Allocator, s: *Terminals.Session) Allocator.Error!Old {
    s.hold();
    defer s.letGo();
    var text: std.Io.Writer.Allocating = .init(arena);
    rstd.vt.replay.remains(s.screen, old_lines, &text.writer) catch return error.OutOfMemory;
    return .{ .tab = s.tab, .folder = try folderOf(arena, s), .columns = s.screen.columns, .text = text.written() };
}

/// The folder the shell last named, or the one it was started in.
fn folderOf(arena: Allocator, s: *const Terminals.Session) Allocator.Error![]const u8 {
    const named = s.screen.folder();
    if (named.len == 0) return s.cwd;
    // some name the path alone
    if (std.Io.Dir.path.isAbsolute(named)) return arena.dupe(u8, named);
    const path = try riptide.lsp.types.pathFromUri(arena, named) orelse return s.cwd;
    return if (std.Io.Dir.path.isAbsolute(path)) path else s.cwd;
}

/// The window closes, `written` saying whether the session has what
/// `closing` noted; without it no shell ends that a keeper has. What goes on
/// is no longer the frame's, which is to be ended next.
pub fn leave(fr: *Frame, written: bool) Allocator.Error!void {
    const self = &fr.kept_terminals;
    // once the setting is off all end with their tabs
    if (!self.on) return;
    const link = self.link orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const notes = try KeptProcesses.notes(fr, arena_state.allocator());
    link.leave(if (written) self.ends.items else &.{}, notes);
    KeptProcesses.letGo(fr, notes);
}

/// Says what went wrong with a keeper.
pub fn follow(fr: *Frame) void {
    const link = fr.kept_terminals.link orelse return;
    const text = link.trouble();
    if (text.len != 0) fr.setStatus(text);
}
