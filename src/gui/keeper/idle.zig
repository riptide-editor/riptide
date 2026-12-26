//! Whether nothing runs in a shell, so that it may end with the window
//! (#892; `docs/design.md`, "At a close, and after"). Where that cannot be
//! said, something runs.

const std = @import("std");
const rstd = @import("rstd");

const Reading = rstd.pty.Reading;

/// The shells known, by the names of their programs; whether each waits in a
/// console's read at its prompt, and so says by it that it does nothing.
/// WSL's is not among them: what runs in it is not seen from outside.
const shells: std.StaticStringMapWithEql(bool, std.static_string_map.eqlAsciiIgnoreCase) = .initComptime(.{
    .{ "cmd", true },
    .{ "powershell", true },
    .{ "pwsh", true },
    .{ "bash", false },
    .{ "sh", false },
    .{ "dash", false },
    .{ "zsh", false },
    .{ "fish", false },
    .{ "ksh", false },
    .{ "mksh", false },
    .{ "tcsh", false },
    .{ "nu", false },
    .{ "xonsh", false },
});

/// A process of a terminal, by the name of its program without `.exe`;
/// empty where it is not known.
pub const Program = struct { pid: u32, name: []const u8 };

/// The name of the program at `path`.
pub fn nameOf(path: []const u8) []const u8 {
    const base = std.Io.Dir.path.basename(path);
    return if (std.ascii.endsWithIgnoreCase(base, ".exe")) base[0 .. base.len - 4] else base;
}

/// Whether nothing runs in the terminal of `now`, its own program first,
/// which had `before` when it was first typed into (null: it was not).
pub fn isIdle(now: []const Program, before: ?[]const Program, reading: Reading) bool {
    if (now.len == 0) return true;
    const shell = now[0].name;
    const waits = shells.get(shell) orelse return false;
    if (waits and reading != .now) return false;
    for (now[1..]) |p| {
        // one that the shell's own start is, as Git's bash is by another
        if (!std.ascii.eqlIgnoreCase(p.name, shell)) return false;
        const known = before orelse continue;
        for (known) |b| {
            if (b.pid == p.pid) break;
        } else return false;
    }
    return true;
}

test "idle: a shell at its prompt, alone or with those of its own start" {
    const cmd = [_]Program{.{ .pid = 4, .name = "cmd" }};
    try std.testing.expect(isIdle(&cmd, null, .now));
    try std.testing.expect(isIdle(&cmd, &cmd, .now));
    const git = [_]Program{ .{ .pid = 4, .name = "bash" }, .{ .pid = 8, .name = "bash" } };
    try std.testing.expect(isIdle(&git, &git, .never));
    try std.testing.expect(isIdle(&.{}, null, .never));
}

test "idle: what runs, or cannot be told, stays" {
    const ps = [_]Program{.{ .pid = 4, .name = "PowerShell" }};
    // a command it runs in itself, and one that never waited
    try std.testing.expect(!isIdle(&ps, &ps, .before));
    try std.testing.expect(!isIdle(&ps, &ps, .never));
    const bash = [_]Program{.{ .pid = 4, .name = "bash" }};
    // a script is another bash, and any program another name
    try std.testing.expect(!isIdle(&.{ bash[0], .{ .pid = 9, .name = "bash" } }, &bash, .never));
    try std.testing.expect(!isIdle(&.{ bash[0], .{ .pid = 9, .name = "make" } }, null, .never));
    try std.testing.expect(!isIdle(&.{ bash[0], .{ .pid = 9, .name = "" } }, null, .never));
    try std.testing.expect(!isIdle(&.{.{ .pid = 4, .name = "wsl" }}, null, .now));
    try std.testing.expect(!isIdle(&.{.{ .pid = 4, .name = "claude" }}, null, .now));
}

test "idle: the name of a program" {
    try std.testing.expectEqualStrings("bash", nameOf("C:\\msys64\\usr\\bin\\bash.exe"));
    try std.testing.expectEqualStrings("CMD", nameOf("C:\\Windows\\System32\\CMD.EXE"));
}
