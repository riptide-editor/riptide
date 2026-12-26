//! The arguments of `riptide attach PID [--event HANDLE] [--user FILE]
//! [FOLDER]` (#876), whose numbers are written as Windows puts them in for
//! the `%ld` of the `AeDebug` registry key's command.

const std = @import("std");

const Args = @This();

pid: u32,
/// The event's handle; 0 for none.
event: usize = 0,
user: ?[]const u8 = null,
folder: ?[]const u8 = null,

/// Null where `args`, those after `attach`, are not that.
pub fn parse(args: []const []const u8) ?Args {
    if (args.len == 0) return null;
    var out: Args = .{ .pid = std.fmt.parseInt(u32, args[0], 10) catch return null };
    if (out.pid == 0) return null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        const more = i + 1 < args.len;
        if (std.mem.eql(u8, a, "--event") and more and out.event == 0) {
            i += 1;
            out.event = std.fmt.parseInt(u32, args[i], 10) catch return null;
            if (out.event == 0) return null;
        } else if (std.mem.eql(u8, a, "--user") and more and out.user == null) {
            i += 1;
            out.user = args[i];
        } else if (out.folder == null and !std.mem.startsWith(u8, a, "-")) {
            out.folder = a;
        } else return null;
    }
    return out;
}

test "attach arguments: a process, the event, a user file and a folder" {
    const expect = std.testing.expect;
    const a = parse(&.{ "1234", "--event", "568" }) orelse return error.TestUnexpectedResult;
    try expect(a.pid == 1234 and a.event == 568 and a.user == null and a.folder == null);
    const b = parse(&.{ "7", "--user", "u", "project" }) orelse return error.TestUnexpectedResult;
    try expect(b.pid == 7 and b.event == 0);
    try std.testing.expectEqualStrings("u", b.user.?); // zwanzig-disable-line optional-unwrap -- a test
    try std.testing.expectEqualStrings("project", b.folder.?); // zwanzig-disable-line optional-unwrap -- a test
    for ([_][]const []const u8{
        &.{},                       &.{"0"},                       &.{"x"},              &.{ "7", "--event" },
        &.{ "7", "--event", "0" },  &.{ "7", "--event", "0x1f4" }, &.{ "7", "--other" }, &.{ "7", "a", "b" },
        &.{ "7", "--event", "-5" },
    }) |bad| try expect(parse(bad) == null);
}
