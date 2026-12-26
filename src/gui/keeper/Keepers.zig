//! The keepers this window has something in (#772): the one of its project's
//! session, which what is first to be kept starts, and those of the projects
//! it had before. It starts the interface's terminals, and its builds and
//! agents (`beginProcess`): in a keeper what is to outlive the window, where that can be, and anything else in the window
//! itself (`shell_pty.zig`).

const std = @import("std");
const rstd = @import("rstd");
const sysinfo = @import("builtin");
const Client = @import("Client.zig");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const Process = @import("../../project/Process.zig");
const Pty = @import("../../ide/terminal/Pty.zig");
const all = @import("all.zig");
const place = @import("place.zig");
const shell_pty = @import("../../ide/terminal/shell_pty.zig");
const quoteArg = @import("../../ide/agents/launch.zig").quoteArg;
const wire = @import("wire.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Wake = Process.Wake;
const replay = rstd.vt.replay;
const windows = rstd.windows;

const Keepers = @This();

/// How long a keeper started may take to be there.
const start_ms = 5000;

const Project = struct { path: []const u8, root: []const u8 };

/// What the keeper is started as.
pub const Program = struct {
    /// This program's own path unless one is given.
    path: ?[]const u8 = null,
    version: []const u8,
};

gpa: Allocator,
io: Io,
environ: *const std.process.Environ.Map,
program: Program,
/// Of the terminals the window has itself.
base: shell_pty.Base,
clients: std.ArrayList(*Client) = .empty,
/// Whose keeper gets what is started; its strings in `gpa`.
project: ?Project = null,
trouble: []const u8 = "",
/// Whether it was said that the job this window is in ends its programs.
job_said: bool = false,

pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map, program: Program) Keepers {
    return .{ .gpa = gpa, .io = io, .environ = environ, .program = program, .base = .{ .io = io, .environ = environ } };
}

/// Once the interface has closed its terminals.
pub fn deinit(self: *Keepers) void {
    self.forgetProject();
    for (self.clients.items) |c| c.close();
    self.clients.deinit(self.gpa);
}

/// Points to `self`, which must stay where it is.
pub fn starter(self: *Keepers) Pty.Starter {
    return .{ .ctx = self, .start = start };
}

pub fn keeping(self: *Keepers) Keeping {
    return .{ .ctx = self, .vtable = &vtable };
}

const vtable: Keeping.VTable = .{ .use = use, .stop = stop, .take = take, .take_process = takeProcess, .drop = drop, .staying = staying, .leave = leave, .everything = everything, .end = end, .trouble = takeTrouble };

fn of(ctx: *anyopaque) *Keepers {
    return @ptrCast(@alignCast(ctx));
}

fn forgetProject(self: *Keepers) void {
    const p = self.project orelse return;
    self.gpa.free(p.path);
    self.gpa.free(p.root);
    self.project = null;
}

/// The keeper of the session `path` that this window has.
fn client(self: *const Keepers, path: []const u8) ?*Client {
    for (self.clients.items) |c| if (std.mem.eql(u8, c.path, path)) return c;
    return null;
}

/// `client`, but for one that went.
fn alive(self: *Keepers, path: []const u8) ?*Client {
    const c = self.client(path) orelse return null;
    if (!c.gone.load(.acquire)) return c;
    // its terminals still show their last text, and have it
    if (c.remotes.items.len != 0 or c.processes.items.len != 0) {
        self.gpa.free(c.path);
        c.path = "";
        return null;
    }
    const i = std.mem.findScalar(*Client, self.clients.items, c) orelse return null;
    self.clients.swapRemove(i).close();
    return null;
}

fn use(ctx: *anyopaque, arena: Allocator, path: []const u8, root: []const u8, out: *Keeping.Has) Keeping.Found {
    return of(ctx).useProject(arena, path, root, out) catch .out_of_memory;
}

fn useProject(self: *Keepers, arena: Allocator, path: []const u8, root: []const u8, out: *Keeping.Has) Allocator.Error!Keeping.Found {
    self.forgetProject();
    const found = try self.find(arena, path, out);
    switch (found) {
        .none, .kept => {},
        else => return found,
    }
    const own = try self.gpa.dupe(u8, path);
    errdefer self.gpa.free(own);
    self.project = .{ .path = own, .root = try self.gpa.dupe(u8, root) };
    return found;
}

fn find(self: *Keepers, arena: Allocator, path: []const u8, out: *Keeping.Has) Allocator.Error!Keeping.Found {
    if (self.alive(path) != null) return .kept;
    const c = place.connect(self.gpa, self.io, try place.pathOf(arena, path)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotThere => .none,
        error.NoAnswer => .no_answer,
    };
    const new = Client.open(self.gpa, self.io, path, c, self.program.version, Client.patience_ms) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoAnswer => .no_answer,
    };
    errdefer new.close();
    if (!new.speaks()) {
        new.close();
        return .other_version;
    }
    out.* = try new.attach(arena) orelse {
        new.close();
        return .in_use;
    };
    try self.clients.append(self.gpa, new);
    return .kept;
}

fn stop(ctx: *anyopaque) void {
    of(ctx).forgetProject();
}

fn take(ctx: *anyopaque, _: Allocator, number: u32, tab: u64, screen: *rstd.vt.Screen, wake: ?Wake) Pty.Started {
    const self = of(ctx);
    const p = self.project orelse return .cannot_start;
    const c = self.alive(p.path) orelse return .cannot_start;
    return .of(c.follow(number, tab, screen, wake));
}

fn takeProcess(ctx: *anyopaque, gpa: Allocator, number: u32, out: u64, errors: u64, wake: ?Wake) ?*Process {
    const self = of(ctx);
    const p = self.project orelse return null;
    const c = self.alive(p.path) orelse return null;
    const process = Process.adopt(gpa, self.io, wake) catch return null;
    c.takeOver(process, number, .{ .out = out, .errors = errors }) catch {
        gpa.destroy(process);
        return null;
    };
    return process;
}

fn drop(ctx: *anyopaque, number: u32) void {
    const self = of(ctx);
    const p = self.project orelse return;
    const c = self.alive(p.path) orelse return;
    c.drop(number) catch {};
}

/// Starts `p` in the project's keeper; false where it is to run in the
/// window.
pub fn beginProcess(self: *Keepers, p: *Process) bool {
    const keep = p.keep orelse return false;
    const project = self.project orelse return false;
    self.startProcess(project, p, keep) catch {
        p.number = 0;
        p.keeper = 0;
        self.trouble = "The keeper could not be started: what runs ends with the window";
        return false;
    };
    return true;
}

fn startProcess(self: *Keepers, project: Project, p: *Process, keep: Process.Keep) !void {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = self.alive(project.path) orelse try self.begin(arena, project);
    try c.run(p, keep, p.env orelse try self.variables(arena));
}

/// The window's own environment, in `arena`.
fn variables(self: *const Keepers, arena: Allocator) Allocator.Error![]const Process.Variable {
    const out = try arena.alloc(Process.Variable, self.environ.count());
    for (out, self.environ.keys(), self.environ.values()) |*to, name, value| to.* = .{ .name = name, .value = value };
    return out;
}

fn staying(ctx: *anyopaque, arena: Allocator, out: *[]const u64) bool {
    var tabs: std.ArrayList(u64) = .empty;
    for (of(ctx).clients.items) |c| c.staying(arena, &tabs) catch return false;
    out.* = tabs.items;
    return true;
}

fn leave(ctx: *anyopaque, tabs: []const u64, notes: []const Keeping.Note) void {
    for (of(ctx).clients.items) |c| {
        const n: Keeping.Note = for (notes) |n| {
            if (n.keeper == @intFromPtr(c)) break n;
        } else .{};
        c.leave(tabs, n.text, n.processes);
    }
}

fn everything(ctx: *anyopaque, arena: Allocator, folder: []const u8, out: *[]const Keeping.Going) bool {
    const self = of(ctx);
    out.* = all.list(self.gpa, self.io, arena, folder, self.program.version) catch return false;
    return true;
}

fn end(ctx: *anyopaque, folder: []const u8, file: []const u8, number: u32) Keeping.Heard {
    const self = of(ctx);
    const heard = all.end(self.gpa, self.io, folder, file, number, self.program.version) catch return .out_of_memory;
    return if (heard) .yes else .no;
}

fn takeTrouble(ctx: *anyopaque) []const u8 {
    const self = of(ctx);
    defer self.trouble = "";
    return self.trouble;
}

fn start(ctx: ?*anyopaque, gpa: Allocator, command_line: []const u8, cwd: []const u8, env: []const Pty.Var, on: Pty.On, wake: ?Wake) Pty.Started {
    const self = of(ctx orelse return .cannot_start);
    if (on.keep) |keep| if (on.host == .server) if (self.project) |p| {
        if (self.startKept(p, keep, command_line, cwd, env, on, wake)) |pty| return .{ .pty = pty } else |err| switch (err) {
            error.OutOfMemory => return .out_of_memory,
            // it would not start here either
            error.CannotStart => return .cannot_start,
            error.NoKeeper => self.trouble = "The keeper could not be started: this terminal ends with the window",
        }
    };
    return shell_pty.starter(&self.base).start(&self.base, gpa, command_line, cwd, env, on, wake);
}

const KeeperError = Pty.StartError || error{NoKeeper};

fn startKept(self: *Keepers, p: Project, keep: Keeping.Keep, command_line: []const u8, cwd: []const u8, env: []const Pty.Var, on: Pty.On, wake: ?Wake) KeeperError!Pty {
    var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const c = self.alive(p.path) orelse try self.begin(arena, p);
    var screen: replay.Recorder = .{ .gpa = arena };
    replay.snapshot(arena, on.screen, on.screen.history.count, &screen) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // only the old text of the tab is lost
        error.HalfSequence => screen.clear(),
    };
    var base: std.ArrayList(Keeping.Var) = .empty;
    try base.ensureTotalCapacity(arena, self.environ.count());
    for (self.environ.keys(), self.environ.values()) |name, value| base.appendAssumeCapacity(.{ .name = name, .value = value });
    return c.start(&.{
        .keep = keep,
        .command = command_line,
        .cwd = cwd,
        .env = env,
        .base = base.items,
        .size = .{ .columns = on.size.columns, .rows = on.size.rows },
        .screen = screen.bytes.items,
    }, on.screen, wake);
}

/// Starts the keeper of `p` and becomes its window.
fn begin(self: *Keepers, arena: Allocator, p: Project) (Allocator.Error || error{NoKeeper})!*Client {
    const file = try place.pathOf(arena, p.path);
    const exe = self.program.path orelse std.process.executablePathAlloc(self.io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoKeeper,
    };
    const line = try std.mem.join(arena, " ", &.{ try quoteArg(arena, exe), "keep", try quoteArg(arena, file), try quoteArg(arena, p.root) });
    // not in the project's folder, which could not be deleted then
    const pid = windows.process.startAlone(self.gpa, line, Io.Dir.path.dirname(file)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoKeeper,
    };
    if (!self.job_said and windows.job.endsWithJob()) {
        self.job_said = true;
        self.trouble = "This window runs in a job that ends what it starts: its terminals may end with it";
    }
    var waited: u32 = 0;
    while (waited < start_ms) : (waited += 10) {
        const there = try place.read(arena, self.io, file);
        if (there) |t| if (t.pid == pid) break;
        if (!windows.process.isRunning(pid)) return error.NoKeeper;
        self.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    var kept: Keeping.Has = .{};
    return switch (try self.find(arena, p.path, &kept)) {
        .kept => self.client(p.path) orelse error.NoKeeper,
        else => error.NoKeeper,
    };
}

test {
    if (sysinfo.target.os.tag == .windows) {
        _ = @import("_test/keepers.zig");
        _ = @import("_test/processes.zig");
    }
}
