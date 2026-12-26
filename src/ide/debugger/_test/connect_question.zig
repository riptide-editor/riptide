//! Tests: a gdb target on another machine is asked about before Run
//! connects to it, once until RIPTIDE closes, and its `start` command is
//! given to the engine with the program's path made absolute (#919).
//! Without an engine: nothing is connected to.

const std = @import("std");
const connect_question = @import("../connect_question.zig");
const frame_test = @import("../../_test/frame.zig");
const popup = @import("../../popup.zig");
const Settings = @import("../../../project/Settings.zig");

const testing = std.testing;
const Fixture = frame_test.Fixture;

test "ide debugger: a gdb target on another machine is asked about once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.frame.io = testing.io;
    const d = &f.frame.debugger;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Settings.file_name, .data =
        \\target: { executable: "C:/k/kernel.elf", gdb: "192.0.2.7:1234", start: "tools/vm.exe -S \"a b\"", enabled: 1 }
        \\target: { executable: "C:/k/kernel.elf", gdb: "127.0.0.1:1234", start: "vm -S" }
        \\
    });
    try f.frame.queue.push("open_project", .{ .string = try a.print(".zig-cache/tmp/{s}", .{tmp.sub_path}) });
    try f.step();

    try f.frame.queue.push("run", .{});
    try f.step();
    try f.step();
    try testing.expect(popup.open(&f.frame) and !d.running and d.msgs.items.len == 0);
    try connect_question.answer(d, false);
    try f.step();
    try testing.expect(!popup.open(&f.frame) and !d.running and d.msgs.items.len == 0);

    try f.frame.queue.push("run", .{});
    try f.step();
    try f.step();
    try testing.expectEqualStrings("192.0.2.7:1234", (d.connect_question.asked orelse return error.NotAsked).address);
    try connect_question.answer(d, true);
    try f.step();
    try testing.expect(!popup.open(&f.frame) and d.running);
    const m = d.msgs.items[0];
    try testing.expect(m.kind == .connect and m.elsewhere and m.no_window and m.capture_output);
    try testing.expect(std.mem.endsWith(u8, m.start, "\\tools\\vm.exe\" -S \"a b\""));
    try testing.expect(m.start[0] == '"' and std.Io.Dir.path.isAbsolute(m.start[1..]));

    // allowed until RIPTIDE closes, and one of this machine never asked about
    d.running = false;
    d.msgs.clearRetainingCapacity();
    try f.frame.queue.push("run", .{});
    try f.step();
    try f.step();
    try testing.expect(!popup.open(&f.frame) and d.running and d.msgs.items[0].elsewhere);
    const p = if (f.frame.projects.current) |*p| p else return error.NoProject;
    p.settings.debugging.targets.items[0].enabled = false;
    p.settings.debugging.targets.items[1].enabled = true;
    d.running = false;
    d.msgs.clearRetainingCapacity();
    try f.frame.queue.push("run", .{});
    try f.step();
    try f.step();
    try testing.expect(!popup.open(&f.frame) and d.running and !d.msgs.items[0].elsewhere);
    // found on the path
    try testing.expectEqualStrings("\"vm\" -S", d.msgs.items[0].start);
}
