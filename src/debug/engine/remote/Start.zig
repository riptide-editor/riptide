//! The command a gdb target's `start` gives (#919), such as QEMU's: run on
//! this machine before the connection, in a job that ends it, and what it
//! started, with the session.

const std = @import("std");
const rstd = @import("rstd");

const Allocator = std.mem.Allocator;
const HANDLE = rstd.win32.foundation.HANDLE;
const job_mod = rstd.windows.job;
const kernel32 = rstd.win32.kernel32;
const threading = rstd.win32.system.threading;
const Start = @This();

pub const Params = struct {
    /// As `CreateProcessW` takes it.
    command: []const u8,
    folder: []const u8 = "",
    no_window: bool = false,
    new_console: bool = false,
    /// The write end of a pipe for its standard output and error,
    /// inheritable; none for its own.
    output: ?HANDLE = null,
    /// A job its own nests in.
    outer_job: ?*anyopaque = null,
};

/// How long its end is waited for, so that its port is free again.
const end_ms = 5_000;
/// Between two tries of the connection.
const turn_ms = 50;

process: HANDLE,
job: job_mod.Job,

pub fn begin(arena: Allocator, p: Params) (Allocator.Error || error{CannotStart})!Start {
    const command = std.unicode.utf8ToUtf16LeAllocZ(arena, p.command) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CannotStart;
    const folder: ?[*:0]const u16 = if (p.folder.len == 0) null else (std.unicode.utf8ToUtf16LeAllocZ(arena, p.folder) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.CannotStart).ptr;
    const job = job_mod.Job.create() catch return error.CannotStart;
    errdefer job.close();
    var flags: threading.PROCESS_CREATION_FLAGS = .{ .CREATE_SUSPENDED = 1 };
    if (p.no_window) flags.CREATE_NO_WINDOW = 1;
    if (p.new_console) flags.CREATE_NEW_CONSOLE = 1;
    var startup = std.mem.zeroes(threading.STARTUPINFOW);
    startup.cb = @sizeOf(threading.STARTUPINFOW);
    if (p.output) |h| {
        startup.hStdOutput = h;
        startup.hStdError = h;
        startup.dwFlags.USESTDHANDLES = 1;
    }
    var info = std.mem.zeroes(threading.PROCESS_INFORMATION);
    if (kernel32.CreateProcessW(null, command.ptr, null, null, @intFromBool(p.output != null), flags, null, folder, &startup, &info) == 0) return error.CannotStart;
    const thread = info.hThread orelse return error.CannotStart;
    defer _ = kernel32.CloseHandle(thread);
    const process = info.hProcess orelse return error.CannotStart;
    errdefer {
        _ = kernel32.TerminateProcess(process, 1);
        _ = kernel32.CloseHandle(process);
    }
    if (p.outer_job) |h| if (kernel32.AssignProcessToJobObject(h, process) == 0) return error.CannotStart;
    job.assign(process) catch return error.CannotStart;
    job_mod.resumeThread(thread);
    return .{ .process = process, .job = job };
}

/// The exit code where it has ended; else null, after a moment.
pub fn ended(s: Start) ?u32 {
    if (kernel32.WaitForSingleObject(s.process, turn_ms) != .NO_ERROR) return null;
    var code: u32 = 0;
    _ = kernel32.GetExitCodeProcess(s.process, &code);
    return code;
}

/// Ends it, with what it started.
pub fn end(s: Start) void {
    s.job.terminate(1);
    _ = kernel32.WaitForSingleObject(s.process, end_ms);
    s.job.close();
    _ = kernel32.CloseHandle(s.process);
}

/// Lets it outlive the engine.
pub fn letGo(s: Start) void {
    s.job.letGo() catch {};
    s.job.close();
    _ = kernel32.CloseHandle(s.process);
}
