//! The program's functions called from a watch (#870), once Return ends its
//! typing: the evaluator says which call the expression needs, the engine
//! makes it on the stopped thread (`engine/call.zig`), and the expression is
//! evaluated again with its value, until it needs none. Nothing else calls
//! a function: a redraw, a hover and a condition have only the values kept
//! until the program goes on. The window waits meanwhile, a second for a
//! call at most.

const std = @import("std");
const debug = @import("../../debug/__root__.zig");
const rstd = @import("rstd");
const riptide = @import("riptide");
const eval = @import("../../debug/eval/__root__.zig");
const dap_link = @import("dap_link.zig");
const Engine = @import("Engine.zig");
const restart_args = @import("restart_args.zig");
const watch_views = @import("watch/views.zig");
const Frame = @import("../Frame.zig");

const Allocator = std.mem.Allocator;
const rdi = riptide.debug.rdi;

/// Of one expression.
const max_calls = 16;
/// How often what an expression needs is read again: half a second.
const max_tries = 100;

/// Makes the calls the expression `text` needs, saying in the status bar
/// why one could not be.
pub fn run(fr: *Frame, arena: Allocator, text: []const u8) eval.core.Error!void {
    const d = &fr.debugger;
    const io = fr.io orelse return;
    // an adapter evaluates its watches itself
    if (dap_link.inUse(fr) or d.running or std.mem.findScalar(u8, text, '(') == null) return;
    const s = d.stopped orelse return;
    const e = &(d.engine orelse return);
    if (d.stack.selectedRow() == null) return;
    const ev = &d.tables.evaluator;
    const table = &d.calls;
    table.begin();
    defer {
        table.end();
        ev.invalidate();
    }
    for (0..max_calls) |_| {
        for (0..max_tries) |i| {
            table.wanted = null;
            ev.invalidate();
            const c = try ev.scope(0, watch_views.inputOf(fr));
            _ = try eval.bundles.evalFromString(c, text);
            // some of the memory was not read yet: what a call is given may
            // be of it
            if (!ev.stale and !ev.pending) break;
            if (i + 1 == max_tries) return fr.setStatus("Not called: the program's memory was not read in time");
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        const want = table.wanted orelse return;
        const c = &ev.ctx;
        const module = for (c.base.modules) |*m| {
            if (m.vaddr_range.min <= want.vaddr and want.vaddr < m.vaddr_range.max) break m;
        } else return fr.setStatus("Not called: the function is in no module of the program");
        const p = c.dbgInfoFromModule(module).rdi;
        const voff = want.vaddr - module.vaddr_range.min;
        const procedure = p.procedureFromVoff(voff);
        const name = try arena.dupe(u8, p.stringFromIdx(procedure.name_string_idx));
        if (refused(d.onDump(), p, procedure, voff)) |why| return fr.setStatus(try arena.print("Not called: {s}", .{why}));
        const result = debug.engine.returned.resultOf(p, c.base.thread_arch, voff);
        if (result == null and !restart_args.returnsNothing(p, &procedure)) return fr.setStatus("Not called: how the function returns its value is not known");
        if (result) |r| if (r.how == .object or r.size > 8) return fr.setStatus("Not called: the function's value is no number or address");
        const args = try arena.alloc(debug.engine.call.Arg, want.args.len);
        for (args, want.args) |*to, from| to.* = .{ .value = from.value, .size = from.size, .is_float = from.is_float };
        var call: debug.engine.call.Call = .{
            .vaddr = want.vaddr,
            .args = args,
            .how = if (result) |r| r.how else null,
            .size = if (result) |r| r.size else 0,
        };
        try make(e, d.newId(), s.process, s.thread, &call);
        if (call.why.len != 0) return fr.setStatus(try arena.print("Calling {s}: {s}; the thread is where it was", .{ name, call.why }));
        try table.put(call.value);
    }
    fr.setStatus(try arena.print("Only {d} calls are made for an expression", .{max_calls}));
}

/// Why the function at `voff` is not called; null where it is.
fn refused(on_dump: bool, p: *const rdi.Parsed, procedure: rdi.format.Symbol, voff: u64) ?[]const u8 {
    if (on_dump) return "nothing runs in a crash dump";
    if (procedure.root_scope_idx == 0 or p.firstVoffFromProcedure(procedure) != voff) return "the function has no debug information";
    const unit = p.unitFromVoff(voff);
    const is_exported = procedure.container_flags & rdi.format.ContainerFlags.external != 0;
    if (debug.engine.returned.isZig(p, &unit)) return if (is_exported) null else "only the functions that a Zig program exports have a calling convention that is known";
    if (unit.language != .c and unit.language != .cplusplus) return "only functions of C, C++ and Zig are called";
    return null;
}

/// Has the control thread make `call`, and waits for it.
fn make(e: *Engine, msg_id: debug.engine.MsgId, process: debug.engine.Handle, thread: debug.engine.Handle, call: *debug.engine.call.Call) Allocator.Error!void {
    try e.ctrl.pushMsgs(&.{.{ .kind = .call_function, .msg_id = msg_id, .entity = thread, .parent = process, .call = call }});
    // `call` is this function's until then
    while (!e.ctrl.waitIdle(std.time.ns_per_s)) {}
}
