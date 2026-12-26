//! The builds and the agents of the Agent tabs over a restart (#772; #892;
//! `docs/design.md`, "At a close, and after"): the project's keeper goes on
//! with their processes and keeps what they write, and the window that
//! closes leaves a note with what it made of it so far, in the forms a hot
//! reload uses (`saved/`). The note is in the keeper's memory alone. After a
//! crash there is none: a build's output is read again from its beginning,
//! and an agent, whose half of the talk is lost, is ended.

const std = @import("std");
const acp_form = @import("saved/acp.zig");
const agents = @import("agents/__root__.zig");
const file_tabs = @import("file_tabs.zig");
const kept = @import("session/kept.zig");
const panels = @import("../ui/__root__.zig").panels;
const project = @import("../project/__root__.zig");
const project_form = @import("saved/project.zig");
const running = @import("saved/running.zig");
const written = @import("saved/written.zig");
const Frame = @import("Frame.zig");
const Keeping = @import("terminal/Keeping.zig");

const Allocator = std.mem.Allocator;
const Var = Keeping.Var;
const Connection = agents.acp.Connection;
const Process = project.Process;

/// `Process.Keep.kind`.
pub const build_kind = "build";
pub const agent_kind = "agent";

/// How a build or a run of the program is kept.
pub fn keepBuild(kind: project.Build.Kind) ?Process.Keep {
    return switch (kind) {
        .build => .{ .kind = build_kind, .title = "Build", .state = @tagName(kind) },
        .run => .{ .kind = build_kind, .title = "Run", .state = @tagName(kind) },
        // the results come from several programs the window talks with
        .@"test", .list_tests => null,
    };
}

/// A tab that has another number now.
pub const Move = struct { from: u64, to: u64 };

/// A process, and how much of its output the forms have.
const Read = struct { number: u32 = 0, out: u64 = 0, errors: u64 = 0 };
const Agent = struct { name: []const u8 = "", tab: acp_form.Tab = .{} };

/// The note's text.
const Left = struct {
    /// What the forms number from 1.
    processes: []const Read = &.{},
    build: usize = 0,
    output: project_form.Build = .{},
    agents: []const Agent = &.{},
    next_base: u64 = 1,

    fn read(self: *const Left, number: u32) ?struct { n: usize, read: Read } {
        for (self.processes, 1..) |p, n| if (p.number == number) return .{ .n = n, .read = p };
        return null;
    }

    fn agent(self: *const Left, n: usize) ?*const Agent {
        for (self.agents) |*a| if (a.tab.conn) |*c| if (c.process == n) return a;
        return null;
    }
};

fn buildOf(fr: *const Frame) ?*Process {
    const p = if (fr.projects.current) |*p| p else return null;
    const b = p.build.process orelse return null;
    return if (b.number != 0) b else null;
}

/// The agent of `t` that goes on.
fn agentOf(t: anytype) ?*Connection {
    const c = t.conn orelse return null;
    return if (c.process.number != 0 and c.end == null) c else null;
}

/// Whether the tab `tab` shows a command of an agent that goes on, which may
/// still ask how it ended.
pub fn isWanted(fr: *const Frame, tab: u64) bool {
    for (fr.acp.tabs.items) |*t| if (agentOf(t)) |c| for (c.terminals.items) |x| {
        if (x.tab == tab and !x.released) return true;
    };
    return false;
}

/// What goes on when the window closes, in `arena`, for `Keeping.leave`.
pub fn notes(fr: *Frame, arena: Allocator) Allocator.Error![]const Keeping.Note {
    var out: std.ArrayList(Keeping.Note) = .empty;
    if (buildOf(fr)) |p| try addNote(fr, arena, p.keeper, &out);
    for (fr.acp.tabs.items) |*t| if (agentOf(t)) |c| try addNote(fr, arena, c.process.keeper, &out);
    return out.items;
}

fn addNote(fr: *Frame, arena: Allocator, keeper: usize, out: *std.ArrayList(Keeping.Note)) Allocator.Error!void {
    for (out.items) |n| if (n.keeper == keeper) return;
    var giver: running.Giver = .{ .arena = arena };
    var left: Left = .{ .next_base = fr.acp.next_base };
    if (buildOf(fr)) |p| if (p.keeper == keeper) if (fr.projects.current) |*pr| {
        left.build = try giver.process(p);
        left.output = .take(&pr.build);
    };
    var list: std.ArrayList(Agent) = .empty;
    for (fr.acp.tabs.items) |*t| {
        const c = agentOf(t) orelse continue;
        if (c.process.keeper != keeper) continue;
        const tab = fr.tree.tabFromId(t.tab) orelse continue;
        try list.append(arena, .{ .name = tab.expr, .tab = try .take(&giver, t) });
    }
    left.agents = list.items;
    const reads = try arena.alloc(Read, giver.processes.items.len);
    for (reads, giver.processes.items) |*r, p| r.* = .{ .number = p.number, .out = p.taken, .errors = p.taken_errors };
    left.processes = reads;
    try out.append(arena, .{ .keeper = keeper, .text = try written.write(arena, left), .processes = giver.processes.items });
}

/// Forgets what `notes` says goes on: the processes are gone.
pub fn letGo(fr: *Frame, given: []const Keeping.Note) void {
    for (given) |n| for (n.processes) |p| {
        if (fr.projects.current) |*pr| if (pr.build.process == p) {
            pr.build.process = null;
        };
        for (fr.acp.tabs.items) |*t| if (t.conn) |c| if (c.process == p) {
            c.letGo();
            t.conn = null;
        };
    };
}

/// Shows the processes a keeper has; those that cannot go on are ended.
pub fn show(fr: *Frame, link: Keeping, arena: Allocator, has: *const Keeping.Has, moves: []const Move, how: kept.How) Allocator.Error!void {
    if (has.processes.len == 0) return;
    const left: ?Left = if (has.note.len == 0) null else written.read(Left, arena, try arena.dupeSentinel(u8, has.note, 0)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => null,
    };
    if (left) |l| fr.acp.next_base = @max(fr.acp.next_base, l.next_base);
    for (has.processes) |*k| {
        const found = if (left) |*l| l.read(k.number) else null;
        if (std.mem.eql(u8, k.kind, build_kind)) {
            const output = if (left) |*l| if (found) |f| if (f.n == l.build) &l.output else null else null else null;
            if (try showBuild(fr, link, k, output, if (found) |f| f.read else .{})) continue;
            fr.setStatus("A build that went on without its window was ended, as another one runs here");
        } else if (std.mem.eql(u8, k.kind, agent_kind)) {
            if (left) |*l| if (found) |f| if (l.agent(f.n)) |a| if (try showAgent(fr, link, k, a, f.read, moves, how)) continue;
            fr.setStatus("An agent that went on without its window was ended: what it said meanwhile is not known. Its session may be taken up again in its tab");
        }
        link.drop(k.number);
    }
}

fn showBuild(fr: *Frame, link: Keeping, k: *const Keeping.KeptProcess, output: ?*const project_form.Build, from: Read) Allocator.Error!bool {
    const p = if (fr.projects.current) |*p| p else return false;
    if (p.build.running() or p.build.runs != 0) return false;
    const begun: project_form.Build = .{ .kind = std.meta.stringToEnum(project.Build.Kind, k.state) orelse .build, .argv = k.argv, .root = k.cwd, .runs = 1 };
    try (output orelse &begun).put(&p.build);
    p.build.end = null;
    p.build.process = link.takeProcess(p.gpa, k.number, from.out, from.errors, fr.projects.process_options.wake) orelse return false;
    return true;
}

/// Shows the agent `a` in its tab, or in a new one.
fn showAgent(fr: *Frame, link: Keeping, k: *const Keeping.KeptProcess, a: *const Agent, from: Read, moves: []const Move, how: kept.How) Allocator.Error!bool {
    const io = fr.io orelse return false;
    const t = tabOf(fr, a, how) orelse new: {
        const t = try fr.tree.openTab(file_tabs.textPanel(fr), agents.acp.Agents.view_name);
        try fr.tree.setTabExpr(t, a.name);
        break :new t;
    };
    const p = link.takeProcess(fr.acp.gpa, k.number, from.out, from.errors, fr.projects.process_options.wake) orelse return false;
    var form = a.tab;
    form.tab = t.id;
    if (form.conn) |*c| c.process = 1;
    var taken: [1]bool = .{false};
    var taker: running.Taker = .{ .io = io, .handles = &.{ .processes = &.{p} }, .processes = &taken, .terminals = &.{}, .endpoints = &.{} };
    form.put(&taker, &fr.acp) catch |err| {
        fr.acp.end(t.id);
        if (!taken[0]) p.finish();
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    };
    const c = fr.acp.connection(t.id) orelse return false;
    for (c.terminals.items) |*x| x.tab = for (moves) |m| {
        if (m.from == x.tab) break m.to;
    } else 0;
    try agents.acp.Agents.watchFiles(fr, io, c.cwd);
    // its MCP servers have the way to the window before
    for (c.servers) |s| {
        const env = try c.gpa.alloc(Var, s.env.len);
        defer c.gpa.free(env);
        for (env, s.env) |*to, v| to.* = .{ .name = v.name, .value = v.value };
        try fr.mcp.goOn(env);
    }
    return true;
}

fn tabOf(fr: *const Frame, a: *const Agent, how: kept.How) ?*panels.Tab {
    if (how != .window) return null;
    const t = fr.tree.tabFromId(a.tab.tab) orelse return null;
    if (!std.mem.eql(u8, t.view, agents.acp.Agents.view_name) or !std.mem.eql(u8, t.expr, a.name)) return null;
    return if (fr.acp.of(t.id) == null) t else null;
}
