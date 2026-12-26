//! A keeper on a thread of the tests, with its file in a folder of theirs:
//! what it does as a process of its own but for its start.

const std = @import("std");
const rstd = @import("rstd");
const Keeper = @import("../Keeper.zig");
const Keepers = @import("../Keepers.zig");
const Pty = @import("../../../ide/terminal/Pty.zig");
const place = @import("../place.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Fixture = @This();

tmp: testing.TmpDir,
/// The session's file, which is not there, and the keeper's.
session: []const u8,
path: []const u8,
thread: ?std.Thread = null,
environ: std.process.Environ.Map,

pub fn init(self: *Fixture) !void {
    var tmp = testing.tmpDir(.{});
    errdefer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const session = try std.Io.Dir.path.join(gpa, &.{ dir, "project.riptide_session" });
    errdefer gpa.free(session);
    self.* = .{ .tmp = tmp, .session = session, .path = try place.pathOf(gpa, session), .environ = try testing.environ.createMap(gpa) };
    errdefer gpa.free(self.path);
    errdefer self.environ.deinit();
    try self.environ.put("RIPTIDE_KEEPER_TEST", "from the window");
}

/// Waits for the keeper to end by itself.
pub fn deinit(self: *Fixture) void {
    if (self.thread) |t| t.join();
    self.environ.deinit();
    gpa.free(self.path);
    gpa.free(self.session);
    self.tmp.cleanup();
}

pub fn start(self: *Fixture) !void {
    self.thread = try std.Thread.spawn(.{}, run, .{self});
    for (0..1000) |_| {
        if (self.there()) return;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.TestTimedOut;
}

fn run(self: *Fixture) void {
    _ = Keeper.run(gpa, io, self.path, "C:\\project", "1.2.3") catch |err| std.debug.panic("the keeper failed: {t}", .{err});
}

/// Whether the keeper's file is.
pub fn there(self: *const Fixture) bool {
    std.Io.Dir.cwd().access(io, self.path, .{}) catch return false;
    return true;
}

pub fn keepers(self: *const Fixture) Keepers {
    return .init(gpa, io, &self.environ, .{ .version = "1.2.3" });
}

/// Waits of 5 ms: other builds may have the machine meanwhile.
const patience = 6000;

/// A window's side of one terminal.
pub const Shown = struct {
    screen: rstd.vt.Screen,
    pty: Pty,

    pub fn open(self: *Shown, k: *Keepers, tab: u64, line: []const u8) !void {
        self.screen = try .init(gpa, 60, 10, 100);
        errdefer self.screen.deinit();
        self.pty = try k.starter().open(gpa, line, "", &.{.{ .name = "OF_THE_TAB", .value = "too" }}, .{ .size = .{ .columns = 60, .rows = 10 }, .host = .server, .screen = &self.screen, .keep = .{ .tab = tab, .expr = "a profile", .lines = 100 } }, null);
    }

    /// One that a keeper has.
    pub fn take(self: *Shown, k: *Keepers, number: u32, tab: u64) !void {
        self.screen = try .init(gpa, 80, 24, 100);
        errdefer self.screen.deinit();
        self.pty = try k.keeping().take(gpa, number, tab, &self.screen, null);
    }

    pub fn close(self: *Shown) void {
        self.pty.close();
        self.screen.deinit();
    }

    /// Waits until a line has `want`.
    pub fn waitFor(self: *Shown, want: []const u8) !void {
        for (0..patience) |_| {
            if (try self.has(want)) return;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        const lock = self.pty.lock orelse return error.TestUnexpectedResult;
        lock.hold();
        defer lock.letGo();
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        rstd.vt.replay.remains(&self.screen, 100, &text.writer) catch {};
        std.debug.print("no \"{s}\" on the screen, whose program {s}: {s}\n", .{ want, if (self.pty.exitCode() == null) "runs" else "ended", text.written() });
        return error.TestTimedOut;
    }

    pub fn has(self: *Shown, want: []const u8) !bool {
        const lock = self.pty.lock orelse return error.TestUnexpectedResult;
        lock.hold();
        defer lock.letGo();
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        for (0..self.screen.lineCount()) |i| {
            line.clearRetainingCapacity();
            for (self.screen.line(i)) |cell| try line.append(gpa, std.math.cast(u8, cell.char) orelse '?');
            if (std.mem.find(u8, line.items, want) != null) return true;
        }
        return false;
    }

    pub fn waitForEnd(self: *Shown) !u32 {
        for (0..patience) |_| {
            if (self.pty.exitCode()) |code| return code;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TestTimedOut;
    }
};
