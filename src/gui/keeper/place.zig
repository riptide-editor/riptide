//! The file by which a keeper is found (`docs/design.md`, "Finding it, and
//! who may connect"): beside the session's, written once the keeper listens,
//! and deleted when it ends.

const std = @import("std");
const rstd = @import("rstd");
const Store = @import("../../ide/session/Store.zig");
const written = @import("../../ide/saved/written.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const pipe = rstd.windows.pipe;

pub const ending = Store.ending ++ ".keeper";

pub const Place = struct {
    /// The pipe's name.
    pipe: []const u8 = "",
    pid: u32 = 0,
    version: []const u8 = "",
    /// The project's.
    folder: []const u8 = "",
};

/// The path of the file for the session `session`.
pub fn pathOf(gpa: Allocator, session: []const u8) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ session, ending[Store.ending.len..] });
}

pub fn write(gpa: Allocator, io: Io, path: []const u8, place: Place) (Allocator.Error || error{CannotWrite})!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try Store.write(gpa, io, path, try written.write(arena_state.allocator(), place));
}

/// What `path` says, in `arena`; null for none, or one that cannot be read.
pub fn read(arena: Allocator, io: Io, path: []const u8) Allocator.Error!?Place {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    return written.read(Place, arena, try arena.dupeSentinel(u8, bytes, 0)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Unreadable => null,
    };
}

/// Deletes the file `path` if it is still that of the process `pid`.
pub fn remove(gpa: Allocator, io: Io, path: []const u8, pid: u32) void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const there = (read(arena_state.allocator(), io, path) catch return) orelse return;
    if (there.pid == pid) Io.Dir.cwd().deleteFile(io, path) catch {};
}

pub const ConnectError = Allocator.Error || error{
    /// No keeper is there; its file is deleted if there was one.
    NotThere,
    /// It is there and cannot be reached.
    NoAnswer,
};

/// Connects to the keeper that `path` leads to.
pub fn connect(gpa: Allocator, io: Io, path: []const u8) ConnectError!pipe.Connection {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const place = try read(arena_state.allocator(), io, path) orelse return error.NotThere;
    const c = pipe.connect(gpa, place.pipe) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => {
            remove(gpa, io, path, place.pid);
            return error.NotThere;
        },
        else => return error.NoAnswer,
    };
    // a pipe of that name that is another program's
    if (c.peerProcessId(false) != place.pid) {
        c.close();
        return error.NoAnswer;
    }
    return c;
}
