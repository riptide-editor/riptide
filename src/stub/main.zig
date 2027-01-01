//! `riptide-stub`: debugs programs on its machine for a RIPTIDE on another
//! (#766), started by hand and ended with its console. It listens on
//! 127.0.0.1 only, which a tunnel such as SSH's brings to the other machine,
//! and takes who knows the secret it shows.

const std = @import("std");
const build_options = @import("build_options");
const rstd = @import("rstd");
const riptide = @import("riptide");
const Console = @import("Console.zig");
const Target = @import("Target.zig");

const link = riptide.debug.demon.link;
const kernel32 = rstd.win32.kernel32;
const Host = link.Host;

const default_port = 7274;

const usage =
    \\Usage: riptide-stub [--port N]
    \\
    \\Debugs programs on this machine for a RIPTIDE on another, as the user who
    \\starts it. It listens on 127.0.0.1 only, on port 7274 or N (0 for a free
    \\one). From the other machine, make a tunnel to it:
    \\
    \\    ssh -L 7274:127.0.0.1:7274 USER@THIS-MACHINE
    \\
    \\then give the target in RIPTIDE the address 127.0.0.1:7274, and the secret
    \\this program shows when RIPTIDE asks for it. Ctrl+C ends the stub, and with
    \\it the programs it started; those it attached to run on.
    \\
;

/// For Windows' calls as the console closes.
var ending: ?*Ending = null;

const Ending = struct { host: *Host, io: std.Io, done: std.Io.Event = .unset };

fn onConsole(_: u32) callconv(.winapi) i32 {
    const e = ending orelse return 0;
    e.host.stop();
    // the process ends when this returns, if its window or session does
    e.done.waitUncancelable(e.io);
    return 1;
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var console: Console = .{ .io = io, .file = rstd.io.stdout() };
    const port = parse(try init.minimal.args.toSlice(init.arena.allocator())) catch |err| {
        console.line("{s}", .{usage});
        return if (err == error.Help) 0 else 2;
    };
    const secret: link.handshake.Secret = try .make(io);
    var target: Target = .{ .gpa = init.gpa, .io = io, .console = &console };
    var host = Host.init(init.gpa, io, port, secret, build_options.version, target.functions(), console.watcher(), .{}) catch |err| {
        if (err == error.AddressInUse) console.line("Port {d} is taken; name another with --port", .{port}) else console.line("Cannot listen on 127.0.0.1, port {d}: {t}", .{ port, err });
        return 1;
    };
    defer host.deinit();

    var e: Ending = .{ .host = &host, .io = io };
    ending = &e;
    _ = kernel32.SetConsoleCtrlHandler(onConsole, 1);
    var buf: [link.handshake.Secret.text_size]u8 = undefined;
    console.line(
        \\RIPTIDE's debugging stub {s}
        \\Address: 127.0.0.1:{d}, on this machine only
        \\Secret:  {s}
        \\Who has the secret may start and debug programs here as you. Ctrl+C ends the stub.
        \\
    , .{ build_options.version, host.port(), secret.text(&buf) });
    const end = host.run();
    switch (end) {
        .stopped => console.line("The stub ends", .{}),
        .too_many_wrong => console.line("Too many wrong secrets: the stub ends. A new one has a new secret.", .{}),
        .failed => console.line("The stub cannot listen any more and ends", .{}),
    }
    _ = kernel32.SetConsoleCtrlHandler(onConsole, 0);
    ending = null;
    e.done.set(io);
    return if (end == .stopped) 0 else 1;
}

fn parse(args: []const [:0]const u8) error{ Help, Wrong }!u16 {
    if (args.len == 1) return default_port;
    if (args.len == 3 and std.mem.eql(u8, args[1], "--port")) return std.fmt.parseInt(u16, args[2], 10) catch error.Wrong;
    for ([_][]const u8{ "help", "--help", "-h", "/?" }) |h| if (args.len == 2 and std.mem.eql(u8, args[1], h)) return error.Help;
    return error.Wrong;
}
