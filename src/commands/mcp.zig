//! riptide mcp: the relay a coding agent starts to reach RIPTIDE's MCP
//! server (#460). In an agent's terminal tab its environment names the
//! window's pipe, the token and the window's process; the relay checks
//! that the pipe is that process's, sends the token, and copies messages
//! both ways, a line each. When the window goes and the agent does not,
//! since a keeper goes on with it (#772), the relay waits for the next one
//! (`Relay.zig`). Outside such a tab it answers alone, with no tools.

const std = @import("std");
const sysinfo = @import("builtin");
const rstd = @import("rstd");
const Mcp = @import("../ide/agents/Mcp.zig");
const Relay = @import("../ide/agents/Relay.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Server = rstd.mcp.Server;

/// Relays standard input and output to the window's server. Returns the
/// program's exit code.
pub fn run(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) !u8 {
    if (sysinfo.target.os.tag == .windows) {
        if (environ.get(Mcp.pipe_var)) |name| if (environ.get(Mcp.token_var)) |token| if (environ.get(Mcp.pid_var)) |pid| return Link.run(gpa, io, name, token, pid);
    }
    return serveAlone(gpa, io);
}

/// How often the next window is looked for.
const look_ms = 1000;

const Link = struct {
    const pipe = rstd.windows.pipe;

    gpa: Allocator,
    io: Io,
    name: []const u8,
    token: []const u8,
    /// This program's, which the window's must be.
    own_path: []const u8,
    /// Of `logic`. The other two are taken after it, or alone, so that an
    /// agent or a window that does not read holds up one direction alone.
    mutex: Io.Mutex = .init,
    logic: Relay,
    /// Of writing to `c` and of its end.
    to_window: Io.Mutex = .init,
    /// The window's, while `logic.here`.
    c: pipe.Connection,
    /// Of standard output.
    to_agent: Io.Mutex = .init,

    fn run(gpa: Allocator, io: Io, name: []const u8, token: []const u8, pid: []const u8) !u8 {
        const own_path = std.process.executablePathAlloc(io, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try gpa.dupeSentinel(u8, "", 0),
        };
        defer gpa.free(own_path);
        const c = pipe.connect(gpa, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                say(io, "riptide mcp: RIPTIDE's window that started this is not there\n");
                return 1;
            },
        };
        const want = std.fmt.parseInt(u32, pid, 10) catch 0;
        // an agent that outlived that window may start this for the next
        if (c.peerProcessId(false) != want and !try isWindow(gpa, c, own_path)) {
            c.close();
            say(io, "riptide mcp: the pipe is not RIPTIDE's window's\n");
            return 1;
        }
        var self: Link = .{ .gpa = gpa, .io = io, .name = name, .token = token, .own_path = own_path, .logic = .{ .gpa = gpa }, .c = c };
        defer self.logic.deinit();
        try self.greet(&.{});
        // the agent's side ends the process when its input ends
        const input = try std.Thread.spawn(.{}, copyInput, .{&self});
        input.detach();
        while (true) {
            self.copyOutput() catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.AgentGone => return 0,
            };
            try self.wait();
        }
    }

    fn isWindow(gpa: Allocator, c: pipe.Connection, own_path: []const u8) Allocator.Error!bool {
        const path = try rstd.windows.process.programOf(gpa, c.peerProcessId(false) orelse return false) orelse return false;
        defer gpa.free(path);
        return Relay.isSame(path, own_path);
    }

    /// The token and `lines`; a window that does not take them is gone, as
    /// the reader sees.
    fn greet(self: *Link, lines: []const []const u8) Allocator.Error!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        for ([_][]const []const u8{ &.{self.token}, lines }) |list| for (list) |l| {
            try out.appendSlice(self.gpa, l);
            try out.append(self.gpa, '\n');
        };
        self.c.writeAll(out.items) catch {};
    }

    /// The window's lines to the agent, until the window goes.
    fn copyOutput(self: *Link) (Allocator.Error || error{AgentGone})!void {
        var lines: rstd.mcp.Lines = .{};
        defer lines.deinit(self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = self.c.read(&buf) catch break;
            try lines.feed(self.gpa, buf[0..n]);
            while (lines.next()) |line| {
                _ = arena_state.reset(.retain_capacity);
                self.mutex.lockUncancelable(self.io);
                const wanted = self.logic.fromWindow(arena, line);
                self.mutex.unlock(self.io);
                if (try wanted) try self.tell(arena, line);
            }
        }
        _ = arena_state.reset(.retain_capacity);
        self.mutex.lockUncancelable(self.io);
        const answers = self.logic.gone(arena);
        self.mutex.unlock(self.io);
        {
            self.to_window.lockUncancelable(self.io);
            defer self.to_window.unlock(self.io);
            self.c.close();
        }
        for (try answers) |a| try self.tell(arena, a);
    }

    fn tell(self: *Link, arena: Allocator, line: []const u8) (Allocator.Error || error{AgentGone})!void {
        const framed = try rstd.mcp.Lines.frame(arena, line);
        self.to_agent.lockUncancelable(self.io);
        defer self.to_agent.unlock(self.io);
        rstd.io.stdout().writeStreamingAll(self.io, framed) catch return error.AgentGone;
    }

    /// Waits for the next window. The process ends with the agent meanwhile.
    fn wait(self: *Link) Allocator.Error!void {
        const c = while (true) {
            self.io.sleep(.fromMilliseconds(look_ms), .awake) catch {};
            const c = pipe.connect(self.gpa, self.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            if (try isWindow(self.gpa, c, self.own_path)) break c;
            c.close();
        };
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.c = c;
        try self.greet(try self.logic.back(arena_state.allocator()));
    }

    /// Gives the window `line` where it is for it.
    fn handOn(self: *Link, arena: Allocator, line: []const u8) Allocator.Error!Relay.To {
        const framed = try rstd.mcp.Lines.frame(arena, line);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const to = try self.logic.fromAgent(arena, line);
            if (to != .window) return to;
            // before the window can go
            self.to_window.lockUncancelable(self.io);
        }
        defer self.to_window.unlock(self.io);
        // one that goes now is seen by the reader
        self.c.writeAll(framed) catch {};
        return .window;
    }

    /// The agent's lines to the window, until the agent goes.
    fn copyInput(self: *Link) void {
        self.takeInput() catch {};
        std.process.exit(0);
    }

    fn takeInput(self: *Link) !void {
        var lines: rstd.mcp.Lines = .{};
        defer lines.deinit(self.gpa);
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var buf: [8192]u8 = undefined;
        while (true) {
            const n = try rstd.io.stdin().readStreaming(self.io, &.{&buf});
            try lines.feed(self.gpa, buf[0..n]);
            while (lines.next()) |line| {
                _ = arena_state.reset(.retain_capacity);
                switch (try self.handOn(arena, line)) {
                    .window, .nowhere => {},
                    .agent => |a| try self.tell(arena, a),
                }
            }
        }
    }
};

/// A message on standard error, which the agent keeps in its log.
fn say(io: Io, text: []const u8) void {
    rstd.io.stderr().writeStreamingAll(io, text) catch {};
}

/// Answers on standard input and output with no tools, as outside an
/// agent's tab of RIPTIDE.
fn serveAlone(gpa: Allocator, io: Io) !u8 {
    var server: Server = .{ .info = .{
        .name = Mcp.info.name,
        .version = Mcp.info.version,
        .instructions = "RIPTIDE's tools are offered only to an agent started in a terminal tab of RIPTIDE.",
    }, .tools = &.{} };
    var lines: rstd.mcp.Lines = .{};
    defer lines.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var buf: [8192]u8 = undefined;
    const stdin = rstd.io.stdin();
    const stdout = rstd.io.stdout();
    while (true) {
        const n = stdin.readStreaming(io, &.{&buf}) catch return 0;
        try lines.feed(gpa, buf[0..n]);
        while (lines.next()) |line| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            switch (try server.handle(arena, line)) {
                .none, .canceled => {},
                .reply => |r| stdout.writeStreamingAll(io, try rstd.mcp.Lines.frame(arena, r)) catch return 0,
                // no tool is listed, so none is called
                .call => |call| stdout.writeStreamingAll(io, try rstd.mcp.Lines.frame(arena, try Server.toolResult(arena, call.id, "No tools here", true))) catch return 0,
            }
        }
    }
}
