//! Before riptide.exe is installed: Windows writes over no program that
//! runs, but lets it be renamed. One that does, as the keeper of a project's
//! terminals, goes on as `riptide.exe.old-N`, and those no longer in use are
//! deleted (`docs/design.md`, "A build or an update while it runs").
//! Arguments: the folder, then for each file its name there and the new file.

const std = @import("std");
const sysinfo = @import("builtin");
const rstd = @import("rstd");

const Io = std.Io;

/// How many old ones there may be.
const max_old = 64;

/// Makes a file's place free, before `install`; `rstd_mod` is rstd's of `buildutils`.
pub fn add(b: *std.Build, rstd_mod: anytype, install: *std.Build.Step.InstallArtifact, name: []const u8) void {
    const mod = b.createModule(.{ .root_source_file = b.path("build/move_aside.zig"), .target = b.graph.host, .optimize = .debug });
    rstd_mod.addImportToModule(mod);
    const run = b.addRunArtifact(b.addExecutable(.{ .name = "move-aside", .root_module = mod }));
    run.has_side_effects = true;
    run.addDirectoryArg2(.{ .relative = .{ .base = .install_bin, .sub_path = "" } }, .{});
    run.addArg(name);
    run.addFileArg2(install.artifact.getEmittedBin(), .{});
    install.step.dependOn(&run.step);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.MissingArguments;
    var dir = Io.Dir.cwd().openDir(init.io, args[1], .{}) catch |err| switch (err) {
        // nothing was installed yet
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(init.io);
    try moveAside(arena, init.io, dir, args[1], args[2], args[3]);
}

fn moveAside(arena: std.mem.Allocator, io: Io, dir: Io.Dir, folder: []const u8, name: []const u8, new: []const u8) !void {
    var free: ?[]const u8 = null;
    for (0..max_old) |i| {
        const old = try arena.print("{s}.old-{d}", .{ name, i });
        // one in use is not deleted
        dir.deleteFile(io, old) catch |err| if (err != error.FileNotFound) continue;
        if (free == null) free = old;
    }
    const there = dir.statFile(io, name, .{}) catch return;
    const comes = try Io.Dir.cwd().statFile(io, new, .{});
    // what the install step takes for the same file, and leaves
    if (there.size == comes.size and there.mtime.nanoseconds == comes.mtime.nanoseconds) return;
    if (dir.openFile(io, name, .{ .mode = .read_write })) |file| return file.close(io) else |_| {}
    const old = free orelse return error.TooManyInUse;
    if (sysinfo.target.os.tag != .windows) return dir.rename(name, dir, old, io);
    // std's rename opens the file to write to it, which one that runs refuses
    const from = try wide(arena, folder, name);
    const to = try wide(arena, folder, old);
    if (rstd.win32.kernel32.MoveFileW(from, to) == 0) return error.CannotRename;
}

fn wide(arena: std.mem.Allocator, folder: []const u8, name: []const u8) ![:0]const u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(arena, try Io.Dir.path.resolveAlloc(arena, &.{ folder, name }));
}
