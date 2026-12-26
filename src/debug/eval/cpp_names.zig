//! The types that the names of C++'s templates have for arguments, as
//! expressions name them (#875).

const std = @import("std");
const core = @import("core.zig");
const match = @import("match.zig");
const parse = @import("parse.zig");

const Allocator = std.mem.Allocator;
const Ctx = @import("Ctx.zig");

pub fn isType(c: *Ctx, name: []const u8) bool {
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
pub fn typeText(c: *Ctx, a: Allocator, arg: []const u8) core.Error!?[]const u8 {
    const base = std.mem.trimEnd(u8, arg, "* ");
    const stars = arg[base.len..];
    if (numbers.get(base)) |n| return try a.print("{s}{s}", .{ n, stars });
    if (!parse.leafBuiltinTypeKeyFromName(base).isZero()) return arg;
    return if (isType(c, base)) try a.print("`{s}`{s}", .{ base, stars }) else null;
}
