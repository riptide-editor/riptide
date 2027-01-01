//! Tests: no field of what the interface knows about what runs is
//! forgotten (#787).

const std = @import("std");
const rstd = @import("rstd");
const riptide = @import("riptide");
const agents = @import("../../agents/__root__.zig");
const expectFields = @import("fields.zig").expect;
const debug = @import("../../../debug/__root__.zig");
const language_servers = @import("../../language_servers.zig");
const lsp = @import("../../../lsp/__root__.zig");
const running = @import("../running.zig");
const Debugger = @import("../../debugger/Debugger.zig");
const Frame = @import("../../Frame.zig");
const Mcp = @import("../../agents/Mcp.zig");
const Proposals = @import("../../agents/Proposals.zig");
const Terminals = @import("../../terminal/Terminals.zig");

/// What a list or a map `field` of `T` has.
fn Item(comptime T: type, comptime field: []const u8) type {
    return std.meta.Child(@FieldType(@FieldType(T, field), "items"));
}

test "ide saved running: every field of the terminals is written or begun again" {
    try expectFields(Terminals, &.{ "list", "profiles", "keys_tab", "agent_tab", "behind", "wrote" }, &.{ "gpa", "starter", "wake", "now_us", "blink_ms" });
    // what the mouse does begins again, and the colors are the theme's
    try expectFields(Terminals.Session, &.{ "tab", "screen", "pty", "exit", "failed", "scroll", "selection", "command", "title", "cwd", "env", "agent", "rerun", "expr", "seen", "seen_version", "output" }, &.{ "selecting", "unit", "mouse_cell", "mouse_held", "drag_scroll_us", "blink_from_us", "colors", "drawn" });
    try expectFields(@FieldType(Frame, "kept_terminals"), &.{ "on", "old" }, &.{ "gpa", "link", "ends" });
}

test "ide saved running: every field of the language servers is written or begun again" {
    try expectFields(language_servers.Servers, &.{ "running", "version", "starts", "logs" }, &.{ "gpa", "database" });
    try expectFields(@typeInfo(std.meta.Elem(@FieldType(@FieldType(language_servers.Servers, "running"), "values"))).optional.child, &.{ "server", "command", "root", "setup", "start", "counted", "written", "told" }, &.{});
    // who asked asks again, and an edit asked for is made before a reload
    try expectFields(lsp.Server, &.{ "process", "reader", "state", "next_id", "initialize_id", "shutdown_id", "sync_kind", "save_kind", "language_id", "docs", "diagnostics", "diagnostics_version", "moves", "log", "log_dropped", "end", "broken", "capabilities" }, &.{ "gpa", "io", "output", "requests", "caps_arena", "asked" });
    try expectFields(Item(lsp.Server, "docs"), &.{ "path", "uri", "version", "seen", "text", "saves", "since_save" }, &.{});
    try expectFields(Item(lsp.Server, "diagnostics"), &.{ "path", "list", "given" }, &.{"arena"});
    try expectFields(@import("../../server_log.zig").Log, &.{ "buf", "of", "shown" }, &.{});
}

test "ide saved running: every field of the agents is written or begun again" {
    try expectFields(Mcp, &.{ "endpoint", "failed", "name_buf", "name_len", "token", "sessions", "waiting", "next_serial" }, &.{ "gpa", "starter", "wake", "pid", "exe", "server_info", "tools", "wanted_port", "answer", "question" });
    try expectFields(@FieldType(Frame, "claude_ide"), &.{ "core", "lock_path", "lock_root", "latest", "clients", "proposals" }, &.{ "config_dir", "running", "sent" });
    try expectFields(std.meta.Child(Item(Proposals, "list")), &.{ "name", "serial", "path", "before", "after", "hunks", "tab", "over", "from", "outcome" }, &.{ "arena", "lines" });
    // the profiles are the user's file's, a list of sessions is asked for again, and so is a write
    const Agents = @FieldType(Frame, "acp");
    try expectFields(Agents, &.{ "tabs", "next_base", "last_tab", "choosing" }, &.{ "gpa", "profiles", "question", "asking_sessions" });
    try expectFields(Item(Agents, "tabs"), &.{ "tab", "conn", "failed", "diffs", "attachments" }, &.{ "texts", "replaceable" });
    const Connection = agents.acp.Connection;
    try expectFields(Connection, &.{ "process", "client", "session", "lines", "log", "state", "agent", "notice", "end", "cwd", "again", "again_title", "servers", "argv", "term_login", "files", "next_serial", "term_asks", "terminals", "next_terminal", "commands_allowed" }, &.{ "gpa", "io", "output", "info_arena", "listing", "servers_arena" });
    try expectFields(Item(Connection, "files"), &.{ "id", "write", "path", "line", "limit", "content", "serial" }, &.{});
    try expectFields(Item(Connection, "term_asks"), &.{ "id", "serial", "what" }, &.{"arena"});
    try expectFields(Item(Connection, "terminals"), &.{ "id", "tab", "limit", "released" }, &.{});
    const Session = rstd.acp.Session;
    try expectFields(Session, &.{ "id", "entries", "messages", "tools", "notices", "plans", "commands", "title", "usage", "currency", "options", "modes", "asked", "running", "canceling", "last_stop", "version" }, &.{ "gpa", "commands_arena", "options_arena" });
    try expectFields(Item(Session, "messages"), &.{ "role", "id", "text" }, &.{});
    try expectFields(Item(Session, "tools"), &.{ "id", "title", "kind", "status", "content", "locations", "canceled" }, &.{"arena"});
    try expectFields(Item(Session, "asked"), &.{ "id", "tool", "options" }, &.{"arena"});
    try expectFields(rstd.acp.Client, &.{ "next_id", "pending" }, &.{"gpa"});
}

test "ide saved running: every field of the debugger is written or begun again" {
    try expectFields(Debugger, &.{
        "engine",             "next_msg_id", "running",     "run_state",     "soft_halt_issued", "processes",     "dumps",        "last_stop",   "stopped",       "thread_wait",
        "attach_id",          "attaching",   "crash",       "detach_id",     "detaching",        "dump_id",       "opening_dump", "dump_path",   "place_pending", "place_new",
        "place_quiet",        "place_frame", "place_none",  "stack",         "tables",           "run_hash",      "launch_error", "run_to_file", "run_to_line",   "run_to_vaddr",
        "launch_after_build", "launch_into", "launch_only", "last_run_kind", "last_run_traps",   "prefer_disasm", "output",       "returns",     "returned",      "into",
        "into_call",
        // `places.zig`
                 "lines",
        // `dap.zig`
              "dap",
    }, &.{
        // read from the engine again
        "disasm",        "entities",         "rich_hover",
        // over before a reload
        "cmds",          "msgs",             "msg_arena",
        "deferred",      "step_retries",     "user_error",
        // made again by a press of Return
        "calls",
        // answered first, and what was allowed asked about again
                "connect_question",
        // asked for again, since a secret is written nowhere
        "stubs",
        // waited for, or found again by asking
        "memory_search", "gpa",              "stop_arena",
    });
    try expectFields(running.Handles, &.{ "processes", "terminals", "endpoints", "engine", "exe", "symbols_dir", "session_lock" }, &.{});
    try expectFields(@import("../../session/Session.zig"), &.{ "store", "failed" }, &.{
        // the window's, the user's file's, and written anew
        "gpa",        "on",            "folder",  "job",    "written_key", "seen_key", "seen_us",
        "changed_us", "not_before_us", "good_in", "closed",
    });
    try expectFields(@import("../../session/Store.zig"), &.{ "root", "path", "lock", "blocked" }, &.{"gpa"});
}

test "ide saved running: every field of a debug adapter's sessions is written or begun again" {
    const Link = @FieldType(Debugger, "dap");
    const Session = debug.dap.Session;
    // what the lists show is listed again, and how RIPTIDE's own adapter is started is the host's
    try expectFields(Link, &.{ "session", "members", "last_number", "holding", "relaunch", "detached", "dumps", "run_to" }, &.{ "gpa", "own", "arena" });
    try expectFields(Item(Link, "members"), &.{ "session", "held", "unseen" }, &.{});
    try expectFields(Session, &.{
        "adapter",          "number", "state",  "caps",         "names",            "program",  "arguments",          "attached", "dump",        "process_id", "arch",
        "killed",           "let_go", "asked",  "events",       "configured",       "launched", "configuration_done", "begun",    "finished",    "exit_code",  "bps",
        "threads",          "thread", "frames", "frames_done",  "frames_thread",    "selected", "stop_waits",         "stop",     "pause_waits", "pausing",    "entry_waits",
        "disconnect_asked", "values", "memory", "step_targets", "step_targets_new", "stops",    "watch_texts",        "modules",
    }, &.{ "gpa", "io", "launch_arena", "purpose_arena", "events_arena", "stop_arena", "module_arena" });
    try expectFields(debug.dap.Adapter, &.{ "process", "client", "reader", "log", "heard", "end", "broken" }, &.{ "gpa", "io", "output" });
    try expectFields(riptide.dap.Client, &.{ "next_seq", "pending" }, &.{"gpa"});
    try expectFields(@FieldType(Session, "bps"), &.{ "list", "files", "functions_sent", "addresses_sent", "ids" }, &.{ "gpa", "arena" });
    try expectFields(@FieldType(Session, "values"), &.{ "gen", "entries", "locals", "registers", "watches", "scopes", "hovers", "set_variable", "set_expression", "wanted" }, &.{"arena"});
    // the pages are asked for again
    try expectFields(@FieldType(Session, "memory"), &.{ "gen", "version", "writes", "can_read", "can_write" }, &.{ "gpa", "pages", "wanted" });
}
