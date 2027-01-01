//! What a stub says on its console: who connects, and what is started,
//! attached to and ended for them.

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");

const Io = std.Io;
const link = riptide.debug.demon.link;
const Console = @This();

io: Io,
file: Io.File,
mutex: Io.Mutex = .init,

/// A line, from any thread; one that cannot be written is left out.
pub fn line(c: *Console, comptime fmt: []const u8, args: anytype) void {
    c.mutex.lockUncancelable(c.io);
    defer c.mutex.unlock(c.io);
    var buf: [512]u8 = undefined;
    var w = c.file.writerStreaming(c.io, &buf);
    w.interface.print(fmt ++ "\n", args) catch return;
    w.interface.flush() catch return;
}

/// A text of the debugger's, without what a console would take for more
/// than text.
pub fn text(s: []const u8) std.fmt.Alt([]const u8, writeText) {
    return .{ .data = s };
}

fn writeText(s: []const u8, w: *Io.Writer) Io.Writer.Error!void {
    var it = std.unicode.Wtf8View.initUnchecked(if (std.unicode.wtf8ValidateSlice(s)) s else "?").iterator();
    var left: usize = 1000;
    while (it.nextCodepointSlice()) |c| : (left -= 1) {
        if (left == 0) return w.writeAll("...");
        const cp = std.unicode.wtf8Decode(c) catch 0;
        // control characters, and those that turn or hide the rest of a line
        const plain = switch (cp) {
            0...0x1f, 0x7f...0x9f, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff, 0xd800...0xdfff => false,
            else => true,
        };
        try w.writeAll(if (plain) c else "?");
    }
}

pub fn watcher(c: *Console) link.Host.Watcher {
    return .{ .ctx = c, .said = said };
}

fn said(ctx: *anyopaque, s: link.Host.Said) void {
    const c: *Console = @ptrCast(@alignCast(ctx));
    switch (s) {
        .connected => |about| c.line("Connected: a debugger of RIPTIDE {s}", .{about.versionText()}),
        .disconnected => |why| c.line("Disconnected: {s}", .{switch (why) {
            .closed => "the debugger closed the connection, or it was lost",
            .silent => "nothing came from the debugger any more",
            .bad_message => "the debugger sent something this stub does not know",
            .failed => "the stub is out of memory or threads",
        }}),
        .wrong_secret => |n| c.line("Refused: a wrong secret ({d} so far)", .{n}),
        .other_protocol => |about| c.line("Refused: a debugger of RIPTIDE {s}, which speaks protocol {d} and this stub {d}; both are to be of the same RIPTIDE", .{ about.versionText(), about.protocol, link.handshake.protocol }),
        .stranger => c.line("Refused: something that is no debugger of RIPTIDE's", .{}),
        .second => c.line("Refused: a second debugger", .{}),
    }
}
