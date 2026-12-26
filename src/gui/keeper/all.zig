//! What is kept in every project (#772; `docs/design.md`, "Finding it, and
//! who may connect"): asked of each keeper that has a file in the sessions'
//! folder, on a connection of its own, by any window and in any protocol.

const std = @import("std");
const Client = @import("Client.zig");
const Keeping = @import("../../ide/terminal/Keeping.zig");
const place = @import("place.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// For an answer: the window waits for each keeper meanwhile.
const patience_ms = 500;

/// The keepers of the sessions in `folder`, in `arena`.
pub fn list(gpa: Allocator, io: Io, arena: Allocator, folder: []const u8, version: []const u8) Allocator.Error![]const Keeping.Going {
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var out: std.ArrayList(Keeping.Going) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (!std.mem.endsWith(u8, e.name, place.ending)) continue;
        const name = try arena.dupe(u8, e.name);
        const path = try Io.Dir.path.join(arena, &.{ folder, name });
        const there = try place.read(arena, io, path) orelse continue;
        var going: Keeping.Going = .{ .file = name, .root = there.folder, .pid = there.pid, .version = there.version };
        if (open(gpa, io, path, version)) |c| {
            defer c.close();
            if (try c.list(arena)) |items| {
                going.items = items;
                going.answers = true;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotThere => continue,
            error.NoAnswer => {},
        }
        try out.append(arena, going);
    }
    return out.items;
}

/// Ends `number`, or all for 0, in the keeper of the file `name`; whether
/// that was heard, or there is no such keeper any more.
pub fn end(gpa: Allocator, io: Io, folder: []const u8, name: []const u8, number: u32, version: []const u8) Allocator.Error!bool {
    const path = try Io.Dir.path.join(gpa, &.{ folder, name });
    defer gpa.free(path);
    const c = open(gpa, io, path, version) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotThere => true,
        error.NoAnswer => false,
    };
    defer c.close();
    return c.end(number);
}

fn open(gpa: Allocator, io: Io, path: []const u8, version: []const u8) place.ConnectError!*Client {
    return Client.open(gpa, io, path, try place.connect(gpa, io, path), version, patience_ms);
}
