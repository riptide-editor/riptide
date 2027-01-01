//! Programs started to be debugged, by the engine on its machine and by a
//! stub on its own (#766): each in a job of its own, which ends it with who
//! started it (`LaunchJobs.zig`), its standard input a file and its output
//! read (`Output.zig`) where that is asked for. For the thread that controls
//! the demon.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const LaunchJobs = @import("LaunchJobs.zig");
const Output = @import("Output.zig");

const Allocator = std.mem.Allocator;
const demon = riptide.debug.demon;
const kernel32 = rstd.win32.kernel32;
const Launcher = @This();

jobs: LaunchJobs = .{},
output: Output,

pub const Params = struct {
    /// Without a job and streams, which are given to it here.
    program: demon.LaunchParams,
    /// The job around the program's own, if any.
    outer_job: ?*anyopaque = null,
    /// `ds_ctrl_launch`'s: the file it reads as its standard input.
    stdin_path: []const u8 = "",
    capture_output: bool = false,
    /// What the output's sink is told; the process ID where null.
    output_id: ?u64 = null,
};

pub const Result = union(enum) {
    pid: u32,
    /// Why it did not start, in `arena`; as `dmn_ctrl_launch` says it.
    refused: []const u8,
};

/// Ends what was started and not let go.
pub fn deinit(l: *Launcher, gpa: Allocator) void {
    l.output.stopAll(gpa);
    l.jobs.deinit(gpa);
}

/// Starts the program; its first events come with the next run of `d`.
pub fn launch(l: *Launcher, gpa: Allocator, io: std.Io, arena: Allocator, d: *demon.Demon, p: Params) (Allocator.Error || std.Thread.SpawnError)!Result {
    const stdin: ?std.Io.File = if (p.stdin_path.len == 0) null else std.Io.Dir.cwd().openFile(io, p.stdin_path, .{}) catch {
        return .{ .refused = try arena.print("The standard input {s} could not be opened", .{p.stdin_path}) };
    };
    defer if (stdin) |f| f.close(io);
    if (stdin) |f| if (kernel32.SetHandleInformation(f.handle, 1, .{ .INHERIT = 1 }) == 0) {
        return .{ .refused = try arena.print("The standard input {s} could not be given to the program", .{p.stdin_path}) };
    };
    const pipe: ?Output.Pipe = if (p.capture_output) Output.Pipe.make(io) else null;
    // the program has the write end; the read end is the reader's once it starts
    defer if (pipe) |x| {
        _ = kernel32.CloseHandle(x.write);
    };
    var reading = false;
    defer if (pipe) |x| if (!reading) {
        _ = kernel32.CloseHandle(x.read);
    };
    const out: ?*anyopaque = if (pipe) |x| x.write else null;
    try l.jobs.reserve(gpa);
    const job = rstd.windows.job.Job.create() catch {
        return .{ .refused = "There was an error starting the program: no job could be made for it" };
    };
    var held = false;
    defer if (!held) job.close();
    var program = p.program;
    program.job = p.outer_job;
    program.inner_job = job.handle;
    program.stdin = if (stdin) |f| f.handle else null;
    program.stdout = out;
    program.stderr = out;
    const pid = d.launch(program) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const name = if (program.cmd_line.len != 0) program.cmd_line[0] else "";
            const why = switch (err) {
                error.StartFailed => "Windows could not start it",
                error.CannotAssignJob => "it could not be put in the debugger's job",
                else => @errorName(err),
            };
            return .{ .refused = try arena.print("There was an error starting {s}: {s}", .{ name, why }) };
        },
    };
    l.jobs.add(pid, job);
    held = true;
    if (pipe) |x| {
        try l.output.start(gpa, x.read, p.output_id orelse pid);
        reading = true;
    }
    return .{ .pid = pid };
}

/// Why a process is not attached to.
pub fn whyNotAttached(err: demon.Demon.AttachError) []const u8 {
    return switch (err) {
        error.NotRunning => "it does not run, or a debugger has it already",
        error.AccessDenied => "Windows does not allow it",
        error.AttachFailed => "Windows could not attach to it",
    };
}
