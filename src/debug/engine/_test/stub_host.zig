//! A stub for the tests (#766): its own parts in this process, reached over
//! 127.0.0.1 as a tunnel's end would be.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const Console = @import("../../../stub/Console.zig");
const Target = @import("../../../stub/Target.zig");

const testing = std.testing;
const Io = std.Io;
const link = riptide.debug.demon.link;

pub const secret: link.handshake.Secret = .{ .bytes = @splat(7) };
const file_name = "stub.txt";

pub const Stub = struct {
    dir: Io.Dir,
    /// What it says.
    file: Io.File,
    console: Console,
    target: Target,
    host: link.Host,
    thread: std.Thread,
    address_buf: [32]u8,
    address: []const u8,

    /// Starts it with its console in a file of `dir`, its programs in `job`.
    pub fn start(s: *Stub, dir: Io.Dir, job: ?*anyopaque) !void {
        const io = testing.io;
        s.dir = dir;
        s.file = try dir.createFile(io, file_name, .{});
        errdefer s.file.close(io);
        s.console = .{ .io = io, .file = s.file };
        s.target = .{ .gpa = testing.allocator, .io = io, .console = &s.console, .outer_job = job };
        s.host = try .init(testing.allocator, io, 0, secret, "test", s.target.functions(), s.console.watcher(), .{});
        errdefer s.host.deinit();
        s.address = try std.mem.print(&s.address_buf, "127.0.0.1:{d}", .{s.host.port()});
        s.thread = try .spawn(.{}, run, .{s});
    }

    fn run(s: *Stub) void {
        _ = s.host.run();
    }

    /// Ends it, and with it what it started.
    pub fn stop(s: *Stub) void {
        s.host.stop();
        s.thread.join();
        s.host.deinit();
        s.file.close(testing.io);
    }

    /// Whether its console says `want`, now or within some seconds.
    pub fn says(s: *Stub, arena: std.mem.Allocator, want: []const u8) !void {
        for (0..500) |_| {
            const text = try s.dir.readFileAlloc(testing.io, file_name, arena, .limited(1 << 20));
            if (std.mem.find(u8, text, want) != null) return;
            try Io.sleep(testing.io, .fromMilliseconds(10), .awake);
        }
        std.debug.print("stub test: the console does not say {s}\n", .{want});
        return error.NotSaid;
    }
};
