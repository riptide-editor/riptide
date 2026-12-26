//! The question before an accepted edit of an agent's replaces lines the
//! user changed and did not save (emanspeaks, 2026-12-26; #934): accept it
//! anyway, or go back to the diff, whose accepted hunks are open again. Asked
//! of a proposed edit of Claude Code's (`ide_diffs.zig`) and of an ACP
//! agent's (`acp/view.zig`), whether it is accepted whole or by its last hunk.

const std = @import("std");
const rstd = @import("rstd");
const popup = @import("../popup.zig");
const core = @import("../../ui/__root__.zig").core;
const hunks = @import("acp/hunks.zig");
const ide_diffs = @import("ide_diffs.zig");
const ide_files = @import("ide_files.zig");
const unsaved_lines = @import("unsaved_lines.zig");
const Agents = @import("acp/Agents.zig");
const Connection = @import("acp/Connection.zig");
const Frame = @import("../Frame.zig");

const Allocator = std.mem.Allocator;
const UnsavedQuestion = @This();

/// How an ACP agent's edit was accepted: by its hunk, by the whole (null),
/// or by one of the request's own options.
pub const How = union(enum) { hunk: ?hunks.Hunk, option: []const u8 };

/// The edit asked about: the proposal of the waiting call `proposal`, or the
/// tool call `tool` of the Agent tab `tab`.
const About = union(enum) {
    proposal: u64,
    call: struct { tab: u64, tool: []const u8, how: How },
};

arena: std.heap.ArenaAllocator,
/// Null while none is asked; in `arena`.
asked: ?About = null,
/// The file, by its name; in `arena`.
name: []const u8 = "",

pub fn init(gpa: Allocator) UnsavedQuestion {
    return .{ .arena = .init(gpa) };
}

pub fn deinit(self: *UnsavedQuestion) void {
    self.arena.deinit();
}

/// Whether `result` written to `path` takes back changes of its text here
/// that are not saved.
pub fn replaces(fr: *Frame, arena: Allocator, path: []const u8, result: []const u8) Allocator.Error!bool {
    const d = ide_files.find(fr, path) orelse return false;
    if (!d.buf.isModified()) return false;
    return unsaved_lines.replaced(arena, try savedText(fr, arena, path), try d.buf.slice(arena, .{ .max = d.buf.len() }), result);
}

/// What the open file `path` has on disk, empty where it cannot be read.
fn savedText(fr: *Frame, arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const d = ide_files.find(fr, path) orelse return "";
    return try fr.documents.textOnDisk(arena, fr.io orelse return "", d) orelse "";
}

/// Asks about the proposal of the waiting call `serial`, for `path`.
pub fn askProposal(fr: *Frame, serial: u64, path: []const u8) Allocator.Error!void {
    try ask(fr, .{ .proposal = serial }, path);
}

/// Whether the edit of the tool call `tool`, accepted as `how` says, is
/// asked about first: it is allowed by that, and takes back lines not saved.
pub fn holdCall(fr: *Frame, arena: Allocator, t: *Agents.Tab, c: *Connection, tool: []const u8, how: How) Allocator.Error!bool {
    switch (how) {
        .hunk => |h| if (!try hunks.allowsAfter(t, c, tool, h)) return false,
        .option => |id| if (!hunks.isAllow(c, tool, id)) return false,
    }
    const call = c.session.tool(tool) orelse return false;
    for (call.content) |x| {
        if (x != .diff) continue;
        const d = ide_files.find(fr, x.diff.path) orelse continue;
        if (!d.buf.isModified()) continue;
        const now = try d.buf.slice(arena, .{ .max = d.buf.len() });
        const saved = try savedText(fr, arena, x.diff.path);
        // an edit of text that is nowhere here is asked about as it is written
        const result = try unsaved_lines.edited(arena, saved, now, x.diff.old_text, x.diff.new_text) orelse continue;
        if (!try unsaved_lines.replaced(arena, saved, now, result)) continue;
        try ask(fr, .{ .call = .{ .tab = t.tab, .tool = tool, .how = how } }, x.diff.path);
        return true;
    }
    return false;
}

fn ask(fr: *Frame, about: About, path: []const u8) Allocator.Error!void {
    const self = &fr.unsaved_question;
    fr.popup_keys.reset();
    _ = self.arena.reset(.retain_capacity);
    const a = self.arena.allocator();
    self.name = try a.dupe(u8, std.Io.Dir.path.basename(path));
    self.asked = switch (about) {
        .proposal => about,
        .call => |c| .{ .call = .{ .tab = c.tab, .tool = try a.dupe(u8, c.tool), .how = switch (c.how) {
            .hunk => c.how,
            .option => |id| .{ .option = try a.dupe(u8, id) },
        } } },
    };
    fr.redrawIn(0);
}

/// Asks the question over `window` (from `popup.build`).
pub fn build(fr: *Frame, s: *core.State, window: core.Bounds) core.Error!void {
    const self = &fr.unsaved_question;
    const about = self.asked orelse return;
    // the edit is gone with its call or its agent
    if (!waits(fr, about)) {
        self.asked = null;
        return;
    }
    const title = try s.buildArena().print("Replace lines of {s} that are not saved?", .{self.name});
    const choice = try popup.askWith(fr, s, title, "The edit takes back lines you changed and did not save. Undo brings them back.", .{ .yes = "Accept Anyway", .no = "Back to the Diff" }, window) orelse return;
    try answer(fr, s.buildArena(), choice == .yes);
}

fn waits(fr: *Frame, about: About) bool {
    switch (about) {
        .proposal => |serial| {
            const p = fr.claude_ide.proposals.bySerial(serial) orelse return false;
            return p.outcome == null;
        },
        .call => |x| {
            const t = fr.acp.of(x.tab) orelse return false;
            const c = t.conn orelse return false;
            return c.session.askedAbout(x.tool) != null;
        },
    }
}

/// The user's answer: the edit accepted, or its accepted hunks open again.
pub fn answer(fr: *Frame, arena: Allocator, accept: bool) Allocator.Error!void {
    const about = fr.unsaved_question.asked orelse return;
    fr.unsaved_question.asked = null;
    if (!waits(fr, about)) return;
    switch (about) {
        .proposal => |serial| {
            const p = fr.claude_ide.proposals.bySerial(serial) orelse return;
            if (accept) try ide_diffs.acceptAnyway(fr, p) else try ide_diffs.back(fr, p);
        },
        .call => |x| {
            const t = fr.acp.of(x.tab) orelse return;
            const c = t.conn orelse return;
            if (!accept) return hunks.reopen(t, c, x.tool);
            try acceptedAnyway(fr, arena, t, c, x.tool);
            switch (x.how) {
                .hunk => |h| _ = try hunks.decide(t, c, x.tool, h, .accepted, arena),
                .option => |id| try c.choose(x.tool, id),
            }
        },
    }
}

/// What `accepted_texts` has of `text` for the file `path`.
pub fn textKey(path: []const u8, text: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    h.update(path);
    h.update(&.{0});
    h.update(text);
    return h.final();
}

/// Keeps the texts the user accepted, so that their writes are not asked
/// about again (`acp/files.zig`).
fn acceptedAnyway(fr: *Frame, arena: Allocator, t: *Agents.Tab, c: *Connection, tool: []const u8) Allocator.Error!void {
    const call = c.session.tool(tool) orelse return;
    t.accepted_texts.clearRetainingCapacity();
    for (call.content) |x| {
        if (x != .diff) continue;
        const d = ide_files.find(fr, x.diff.path) orelse continue;
        const now = try d.buf.slice(arena, .{ .max = d.buf.len() });
        const result = try unsaved_lines.edited(arena, try savedText(fr, arena, x.diff.path), now, x.diff.old_text, x.diff.new_text) orelse continue;
        try t.accepted_texts.append(fr.acp.gpa, textKey(x.diff.path, result));
    }
}
