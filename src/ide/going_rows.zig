//! What goes on without its window, in any project (#772), as rows of the
//! Sessions view over those of the sessions: a row for each project's
//! keeper, with its process ID, and one for each terminal, build and agent
//! in it, each with a button that ends it once that is answered.

const std = @import("std");
const popup = @import("popup.zig");
const sessions_view = @import("sessions_view.zig");
const ui = @import("../ui/__root__.zig");
const view_tabs = @import("view_tabs.zig");
const Frame = @import("Frame.zig");
const Going = @import("session/Going.zig");
const Keeping = @import("terminal/Keeping.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Spec = ui.commands.Spec;
const core = ui.core;
const widgets = ui.widgets;

pub const command = "end_kept";

pub const specs = [_]Spec{
    .{ .name = command, .display_name = "End What Goes On", .description = "Ends a terminal, build or agent that goes on without its window, chosen in the Sessions view; asks first.", .search_tags = "keeper,keep,running,terminal,agent,build,kill,stop" },
};

/// Asks about `what`, a number and a keeper's file, before it is ended.
pub fn run(fr: *Frame, what: []const u8, arena: Allocator) Allocator.Error!void {
    const colon = std.mem.findScalar(u8, what, ':') orelse {
        _ = try view_tabs.show(fr, sessions_view.name);
        return fr.setStatus("Choose what to end in the Sessions view");
    };
    const number = std.fmt.parseInt(u32, what[0..colon], 10) catch return;
    const r = fr.going.find(what[colon + 1 ..], number) orelse return fr.setStatus("That is gone already");
    // a key meant for something else does not answer
    fr.popup_keys.reset();
    try fr.going.ask(.{ .file = r.keeper.file, .number = number, .detail = try detail(arena, r) });
}

/// The most things named in the question.
const most_named = 8;

fn detail(arena: Allocator, r: Going.Row) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}\n", .{projectOf(r.keeper)});
    if (r.item) |i| {
        try out.print(arena, "{s}: {s}\n", .{ try kindOf(arena, i), i.title });
        if (i.command.len != 0) try out.print(arena, "{s}\n", .{i.command});
        return std.mem.trimEnd(u8, out.items, "\n");
    }
    const items = r.keeper.items;
    for (items[0..@min(items.len, most_named)]) |*i| try out.print(arena, "{s}: {s}\n", .{ try kindOf(arena, i), i.title });
    if (items.len > most_named) try out.print(arena, "and {d} more\n", .{items.len - most_named});
    return std.mem.trimEnd(u8, out.items, "\n");
}

/// Asks about the one `run` left over `window` (from `popup.build`).
pub fn buildQuestion(fr: *Frame, s: *core.State, window: core.Bounds) core.Error!void {
    const a = fr.going.asked orelse return;
    const labels: popup.Labels = .{ .yes = "End", .no = "Cancel" };
    const title = if (a.number == 0) "End all of this?" else "End this?";
    const answer = try popup.askWith(fr, s, title, a.detail, labels, window) orelse return;
    defer fr.going.asked = null;
    if (answer != .yes) return;
    const link = fr.kept_terminals.link orelse return;
    const folder = fr.session.folder orelse return;
    const heard = try link.end(folder, a.file, a.number);
    fr.going.stale = true;
    fr.setStatus(if (heard) "It is ended" else "Not ended: its keeper does not answer. It can be ended in the Task Manager by the process ID shown");
}

fn projectOf(k: *const Keeping.Going) []const u8 {
    return if (k.root.len == 0) "The window without a project" else k.root;
}

/// `i`'s kind as a word that begins a line.
fn kindOf(arena: Allocator, i: *const Keeping.Item) Allocator.Error![]const u8 {
    if (i.kind.len == 0) return "Program";
    const out = try arena.dupe(u8, i.kind);
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

/// The row `r`; whether its button was pressed.
pub fn build(fr: *Frame, s: *core.State, r: Going.Row, now: Io.Timestamp) core.Error!bool {
    const arena = s.buildArena();
    try sessions_view.begin(s);
    defer sessions_view.end(s);
    const k = r.keeper;
    const number = if (r.item) |i| i.number else 0;
    var pressed = false;
    if (r.item == null and k.answers and k.items.len == 0) {
        _ = try s.spacer(s.em(8, 1));
    } else pressed = try sessions_view.button(fr, s, if (number == 0) "End All" else "End", command, try arena.print("{d}:{s}", .{ number, k.file }));
    const i = r.item orelse {
        _ = try widgets.label(s, projectOf(k));
        _ = try s.setNextTag("weak");
        _ = try s.setNext(.pref_width, .pct(1, 0));
        const what = if (!k.answers) "does not answer, " else if (k.items.len == 0) "nothing kept, " else "goes on in ";
        _ = try widgets.label(s, try arena.print("{s}process {d}, RIPTIDE {s}", .{ what, k.pid, k.version }));
        return pressed;
    };
    _ = try s.spacer(s.em(2, 1));
    _ = try widgets.label(s, try kindOf(arena, i));
    if (i.title.len != 0) _ = try widgets.label(s, i.title);
    _ = try s.setNextTag("weak");
    const since = try sessions_view.ago(arena, now.nanoseconds - @as(i96, i.since) * std.time.ns_per_s);
    _ = try widgets.label(s, if (i.exit) |code| try arena.print("ended with {d}, started {s}", .{ code, since }) else try arena.print("started {s}", .{since}));
    _ = try s.setNextTag("weak");
    _ = try s.setNext(.pref_width, .pct(1, 0));
    _ = try widgets.label(s, if (i.command.len != 0) i.command else i.folder);
    return pressed;
}
