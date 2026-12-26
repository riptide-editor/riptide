//! How the types of GCC's C++ library, libstdc++, show (#875), as the
//! headers of GCC 16.2 lay them out. The members a view reads are looked at
//! first, so that another version's layout shows as it is. A node keeps its
//! value as bytes, so the value's type comes from the container's name.
//! Not the reference's, whose views are MSVC's.
// cspell:ignore cxx11 deque libstdc

const std = @import("std");
const core = @import("core.zig");
const cache = @import("types/cache.zig");
const keys = @import("types/keys.zig");
const match = @import("match.zig");
const ops = @import("types/ops.zig");
const parse = @import("parse.zig");
const template_name = @import("template_name.zig");

const Allocator = std.mem.Allocator;
const Ctx = @import("Ctx.zig");

const Container = enum {
    vector,
    basic_string,
    basic_string_view,
    unique_ptr,
    shared_ptr,
    weak_ptr,
    optional,
    array,
    span,
    list,
    forward_list,
    deque,
    variant,
    map,
    multimap,
    set,
    multiset,
    unordered_map,
    unordered_multimap,
    unordered_set,
    unordered_multiset,
};

/// The hook expression of a container of libstdc++'s, or null for any other
/// type.
pub fn hookFromType(c: *Ctx, a: Allocator, key: core.TypeKey) core.Error!?[]const u8 {
    const t = try cache.typeFromKey(c, key);
    if (t.kind != .@"struct" and t.kind != .class) return null;
    if (!std.mem.startsWith(u8, t.name, "std::")) return null;
    var rest = t.name["std::".len..];
    // the namespace of the strings and lists since GCC 5
    if (std.mem.startsWith(u8, rest, "__cxx11::")) rest = rest["__cxx11::".len..];
    const name = template_name.split(rest) orelse return null;
    switch (std.meta.stringToEnum(Container, name.base) orelse return null) {
        .vector => {
            if (!std.mem.eql(u8, name.arg(0) orelse "", "bool")) return try with(c, key, &.{ "_M_impl", "_M_start" }, "array($._M_impl._M_start, $._M_impl._M_finish - $._M_impl._M_start)");
            const start = "$._M_impl._M_start.";
            const finish = "$._M_impl._M_finish.";
            return try with(c, key, &.{ "_M_impl", "_M_start", "_M_p" }, "bits(" ++ start ++ "_M_p, " ++ start ++ "_M_offset, (" ++ finish ++ "_M_p - " ++ start ++ "_M_p) * sizeof(*" ++ start ++ "_M_p) * 8 + " ++ finish ++ "_M_offset - " ++ start ++ "_M_offset)");
        },
        .basic_string => {
            if (!try has(c, key, &.{"_M_string_length"})) return null;
            return try with(c, key, &.{ "_M_dataplus", "_M_p" }, "array($._M_dataplus._M_p, $._M_string_length)");
        },
        .basic_string_view => {
            if (!try has(c, key, &.{"_M_len"})) return null;
            return try with(c, key, &.{"_M_str"}, "array($._M_str, $._M_len)");
        },
        .unique_ptr => {
            const at = try heldPointer(c, key) orelse return null;
            const size = keys.byteSizeFromKey(c, at.type_key);
            const held = name.arg(0) orelse return null;
            const element = try typeText(c, a, std.mem.cutSuffix(u8, held, "[]") orelse held) orelse return null;
            return try a.print("cast({s} *)(*(cast(uint{d} *)(cast(uint8 *)(&$) + {d})))", .{ element, size * 8, at.off });
        },
        .shared_ptr, .weak_ptr => {
            if (!try has(c, key, &.{"_M_refcount"})) return null;
            return try with(c, key, &.{"_M_ptr"}, "$._M_ptr");
        },
        .optional => {
            if (!try has(c, key, &.{ "_M_payload", "_M_engaged" })) return null;
            return try with(c, key, &.{ "_M_payload", "_M_payload", "_M_value" }, "$._M_payload._M_engaged ? $._M_payload._M_payload._M_value : \"nullopt\"");
        },
        .array => return try with(c, key, &.{"_M_elems"}, "$._M_elems"),
        .span => {
            if (try with(c, key, &.{ "_M_extent", "_M_extent_value" }, "array($._M_ptr, $._M_extent._M_extent_value)")) |e| return e;
            // of an extent that its type says
            const extent = template_name.number(name.arg(1) orelse return null) orelse return null;
            return try with(c, key, &.{"_M_ptr"}, try a.print("array($._M_ptr, {d})", .{extent}));
        },
        .list => {
            const value = name.arg(0) orelse return null;
            const node = try a.print("std::_List_node<{s}>", .{try closed(a, value)});
            const element = try typeText(c, a, value) orelse return null;
            if (!isType(c, node)) return null;
            return try with(c, key, &.{ "_M_impl", "_M_node", "_M_size" }, try a.print(
                "links(cast(`{s}` *)$._M_impl._M_node._M_next, _M_next, cast({s})_M_storage, $._M_impl._M_node._M_size)",
                .{ node, element },
            ));
        },
        // it has no count: a null pointer is its end
        .forward_list => {
            const value = name.arg(0) orelse return null;
            const node = try a.print("std::_Fwd_list_node<{s}>", .{try closed(a, value)});
            const element = try typeText(c, a, value) orelse return null;
            if (!isType(c, node)) return null;
            return try with(c, key, &.{ "_M_impl", "_M_head", "_M_next" }, try a.print(
                "links(cast(`{s}` *)$._M_impl._M_head._M_next, _M_next, cast({s})_M_storage)",
                .{ node, element },
            ));
        },
        .deque => {
            const at = try memberAt(c, key, &.{ "_M_impl", "_M_start", "_M_cur" }) orelse return null;
            const size = keys.byteSizeFromKey(c, try ops.unwrap(c, at.type_key, ops.Unwrap.all));
            if (size == 0) return null;
            const start = "$._M_impl._M_start.";
            const finish = "$._M_impl._M_finish.";
            const first = "(" ++ start ++ "_M_cur - " ++ start ++ "_M_first)";
            const last = "(" ++ finish ++ "_M_cur - " ++ finish ++ "_M_first)";
            // `__deque_buf_size`
            const length = if (size < 512) 512 / size else 1;
            return try a.print("blocks(" ++ start ++ "_M_node, {d}, " ++ first ++ ", (" ++ finish ++ "_M_node - " ++ start ++ "_M_node) * {d} + " ++ last ++ " - " ++ first ++ ")", .{ length, length });
        },
        .variant => {
            if (!try has(c, key, &.{"_M_index"}) or !try has(c, key, &.{ "_M_u", "_M_first" })) return null;
            var out: std.ArrayList(u8) = .empty;
            var held: std.ArrayList(u8) = .empty;
            try held.appendSlice(a, "$._M_u");
            var i: usize = 0;
            while (name.arg(i)) |arg| : (i += 1) {
                const element = try typeText(c, a, arg) orelse return null;
                try out.print(a, "$._M_index == {d} ? *(cast({s} *)(&{s}._M_first)) : (", .{ i, element, held.items });
                try held.appendSlice(a, "._M_rest");
            }
            try out.appendSlice(a, "\"valueless\"");
            try out.appendNTimes(a, ')', i);
            return out.items;
        },
        .map, .multimap, .set, .multiset => {
            const value = try innerArg(c, key, "_M_t", "std::_Rb_tree", 1) orelse return null;
            const node = try a.print("std::_Rb_tree_node<{s}>", .{try closed(a, value)});
            const element = try typeText(c, a, value) orelse return null;
            if (!isType(c, node)) return null;
            return try with(c, key, &.{ "_M_t", "_M_impl", "_M_header", "_M_parent" }, try a.print(
                "tree(cast(`{s}` *)$._M_t._M_impl._M_header._M_parent, _M_left, _M_right, cast({s})_M_storage, $._M_t._M_impl._M_node_count)",
                .{ node, element },
            ));
        },
        .unordered_map, .unordered_multimap, .unordered_set, .unordered_multiset => {
            const value = try innerArg(c, key, "_M_h", "std::_Hashtable", 1) orelse return null;
            const element = try typeText(c, a, value) orelse return null;
            // a node that keeps its hash is another type
            const node = for ([_][]const u8{ "false", "true", "0", "1" }) |kept| {
                const n = try a.print("std::__detail::_Hash_node<{s}{s}{s}>", .{ value, template_name.separatorOf(t.name), kept });
                if (isType(c, n)) break n;
            } else return null;
            return try with(c, key, &.{ "_M_h", "_M_before_begin", "_M_nxt" }, try a.print(
                "links(cast(`{s}` *)$._M_h._M_before_begin._M_nxt, _M_nxt, cast({s})_M_storage, $._M_h._M_element_count)",
                .{ node, element },
            ));
        },
    }
}

/// The member `path[0]` of `key`, its type's member `path[1]`, ...: the last,
/// with its offset in `key`; null where one is not there.
fn memberAt(c: *Ctx, key: core.TypeKey, path: []const []const u8) core.Error!?core.Member {
    var out: core.Member = .{ .type_key = key };
    var off: u64 = 0;
    for (path) |name| {
        out = try cache.memberFromName(c, try ops.unwrap(c, out.type_key, ops.Unwrap.all_decorative), name);
        if (out.kind != .data_field) return null;
        off += out.off;
    }
    out.off = off;
    return out;
}

fn has(c: *Ctx, key: core.TypeKey, path: []const []const u8) core.Error!bool {
    return try memberAt(c, key, path) != null;
}

/// The pointer a `unique_ptr` keeps: its deleter may be a member of the same
/// name, in another base of the tuple both are in.
fn heldPointer(c: *Ctx, key: core.TypeKey) core.Error!?core.Member {
    const tuple = try memberAt(c, key, &.{ "_M_t", "_M_t" }) orelse return null;
    for (try cache.dataMembers(c, try ops.unwrap(c, tuple.type_key, ops.Unwrap.all_decorative))) |m| {
        if (!std.mem.eql(u8, m.name, "_M_head_impl")) continue;
        const ptr = try ops.unwrap(c, m.type_key, ops.Unwrap.all_decorative);
        if (keys.kindFromKey(ptr) != .ptr) continue;
        // a deleter may be a function
        if (keys.kindFromKey(try ops.unwrap(c, ptr, ops.Unwrap.all)) == .function) continue;
        var out = m;
        out.off += tuple.off;
        return out;
    }
    return null;
}

/// `expr` where `key` has the members of `path`.
fn with(c: *Ctx, key: core.TypeKey, path: []const []const u8, expr: []const u8) core.Error!?[]const u8 {
    return if (try has(c, key, path)) expr else null;
}

/// Argument `i` of the template `base` that `key`'s member `member` is of.
fn innerArg(c: *Ctx, key: core.TypeKey, member: []const u8, base: []const u8, i: usize) core.Error!?[]const u8 {
    const m = try cache.memberFromName(c, key, member);
    if (m.kind != .data_field) return null;
    const t = try cache.typeFromKey(c, try ops.unwrap(c, m.type_key, ops.Unwrap.all_decorative));
    const name = template_name.split(t.name) orelse return null;
    return if (std.mem.eql(u8, name.base, base)) name.arg(i) else null;
}

/// `arg` as a template's last argument: with a blank before the `>` of a
/// template.
fn closed(a: Allocator, arg: []const u8) Allocator.Error![]const u8 {
    return if (std.mem.endsWith(u8, arg, ">")) try a.print("{s} ", .{arg}) else arg;
}

fn isType(c: *Ctx, name: []const u8) bool {
    return c.matchName(name, 0, 0, match.Flag.types | match.Flag.allow_other_debug_infos, c.base.primary_dbg_info).section_kind == .type_nodes;
}

/// C++'s names of the numbers, which the debug information has in another
/// order of words, and Windows's sizes of them.
const numbers = std.StaticStringMap([]const u8).initComptime(.{
    .{ "signed char", "int8" },
    .{ "unsigned char", "uint8" },
    .{ "short", "int16" },
    .{ "unsigned short", "uint16" },
    .{ "wchar_t", "char16" },
    .{ "char16_t", "char16" },
    .{ "char32_t", "char32" },
    .{ "int", "int32" },
    .{ "unsigned int", "uint32" },
    .{ "long", "int32" },
    .{ "unsigned long", "uint32" },
    .{ "long long", "int64" },
    .{ "unsigned long long", "uint64" },
});

/// The type that a template's argument names, as an expression has it; null
/// where it is not known.
fn typeText(c: *Ctx, a: Allocator, arg: []const u8) core.Error!?[]const u8 {
    const base = std.mem.trimEnd(u8, arg, "* ");
    const stars = arg[base.len..];
    if (numbers.get(base)) |n| return try a.print("{s}{s}", .{ n, stars });
    if (!parse.leafBuiltinTypeKeyFromName(base).isZero()) return arg;
    return if (isType(c, base)) try a.print("`{s}`{s}", .{ base, stars }) else null;
}

test "eval: a template's last argument" {
    const text = try closed(std.testing.allocator, "std::pair<int const, int>");
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("std::pair<int const, int> ", text);
}
