//! riptide keep: the process that has a project's terminals (#772;
//! `docs/design.md`, "What runs: the keeper"), which a window starts.

const std = @import("std");
const sysinfo = @import("builtin");
const Keeper = @import("../gui/keeper/Keeper.zig");

/// Runs until nothing is left to keep; returns the program's exit code.
pub fn run(gpa: std.mem.Allocator, io: std.Io, args: []const []const u8, version: []const u8, out: *std.Io.Writer) !u8 {
    if (args.len != 2) {
        try out.writeAll("riptide keep: a window starts this, with its session's file and the project's folder\n");
        return 2;
    }
    if (sysinfo.target.os.tag != .windows) return 1;
    return Keeper.run(gpa, io, args[0], args[1], version);
}
