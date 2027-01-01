//! The fonts a user names in their file, as config text: `main_font` for
//! the interface and `code_font` for code, or `font` for both when
//! `use_alternative_font_for_ui` is 0. Each is a font file's path, or a
//! font's file name or family among the system's fonts (`rgl.font.cache`);
//! one empty, missing or unreadable leaves the default, which RIPTIDE
//! carries (#850; `build/carried_fonts.zig`). `fallback_fonts` names the
//! fonts for what those lack (`fallback_fonts.zig`), and `line_height` how
//! tall a row of code is, a multiple of the font size (`ui.editor.line_height`).
//! The editor and the terminal draw the code font's contextual alternates
//! (its smart kerning and the like) unless `contextual_alternates` is 0 or
//! `false`, and the OpenType features `font_features` turns on or off, as
//! CSS's `font-feature-settings` spells them (`ss01, cv02 off`), after it.
//!
//! After the font settings of the user's schema (`src/raddbg/
//! raddbg.mdesk`) and "get fonts from config" in `rd_frame`
//! (`src/raddbg/raddbg_core.c`), commit d33d0a49 of EpicGames/raddebugger;
//! MIT, Copyright (c) Epic Games Tools.

const std = @import("std");
const carried = @import("carried_fonts");
const metadesk = @import("../metadesk/__root__.zig");
const settings_text = @import("settings_text.zig");
const fnt = @import("rstd").rgl.font.cache;
const editor_line_height = @import("../ui/__root__.zig").editor.line_height;
const feature_settings = fnt.feature_settings;

const Allocator = std.mem.Allocator;

pub const Settings = struct {
    gpa: Allocator,
    /// Null when the file does not say; the reference's default is 1.
    use_alternative_font_for_ui: ?bool = null,
    /// The strings are the settings'; empty when the file does not say.
    main_font: []const u8 = "",
    code_font: []const u8 = "",
    font: []const u8 = "",
    /// Separated by `;`, looked in before the ones RIPTIDE carries.
    fallback_fonts: []const u8 = "",
    /// Features of code text on or off, separated by commas.
    font_features: []const u8 = "",
    /// Null when the file does not say, or says what is out of range.
    line_height: ?f32 = null,
    contextual_alternates: bool = true,

    pub fn deinit(self: *Settings) void {
        for ([_][]const u8{ self.main_font, self.code_font, self.font, self.fallback_fonts, self.font_features }) |s| self.gpa.free(s);
    }

    /// How tall a row of code text is, a multiple of the font size.
    pub fn lineHeight(self: *const Settings) f32 {
        return self.line_height orelse editor_line_height.default;
    }

    /// The fonts' paths, null for the default's.
    pub fn paths(self: *const Settings) struct { main: ?[]const u8, code: ?[]const u8 } {
        if (self.use_alternative_font_for_ui orelse true) return .{ .main = orNull(self.main_font), .code = orNull(self.code_font) };
        return .{ .main = orNull(self.font), .code = orNull(self.font) };
    }

    /// Sets the font `field` (one of the five strings) to `value`.
    pub fn set(self: *Settings, field: *[]const u8, value: []const u8) Allocator.Error!void {
        const owned = try self.gpa.dupe(u8, value);
        self.gpa.free(field.*);
        field.* = owned;
    }

    /// The fonts' tags in `cache`: each one named, or the carried one
    /// where none is named or it cannot be read, which `failed` names; and
    /// the cache draws code text by `codeFeatures`.
    pub fn open(self: *const Settings, arena: Allocator, cache: *fnt.Cache, io: std.Io) fnt.Face.Error!Opened {
        const p = self.paths();
        var failed: ?[]const u8 = null;
        const own_main = try userFont(cache, io, p.main, &failed);
        const own_code = try userFont(cache, io, p.code, &failed);
        return .{
            .main = own_main orelse try cache.tagFromData(carried.main),
            .code = own_code orelse try cache.tagFromData(carried.code),
            .faces = if (own_main) |tag| try faces(arena, cache, io, tag) else .{
                .strong = try cache.tagFromData(carried.main_strong),
                .emphasis = try cache.tagFromData(carried.main_emphasis),
                .strong_emphasis = try cache.tagFromData(carried.main_strong_emphasis),
            },
            .failed = failed,
            .features = try self.setFeatures(arena, cache),
        };
    }

    /// The OpenType features of code text: contextual alternates unless they
    /// are off, then `font_features` in its order; and its first entry that
    /// is not a feature on or off.
    pub fn codeFeatures(self: *const Settings, arena: Allocator) Allocator.Error!Features {
        const parsed = try feature_settings.parse(arena, self.font_features);
        const defaults: []const [4]u8 = if (self.contextual_alternates) &fnt.Cache.default_features else &.{};
        return .{ .tags = try feature_settings.resolve(arena, defaults, parsed.settings), .skipped = parsed.first_skipped };
    }

    fn setFeatures(self: *const Settings, arena: Allocator, cache: *fnt.Cache) Allocator.Error!Features {
        const f = try self.codeFeatures(arena);
        if (!std.mem.eql([4]u8, f.tags, cache.features())) try cache.setFeatures(f.tags);
        return f;
    }

    /// The settings as config text, which `read` reads back; only what
    /// the file said.
    pub fn write(self: *const Settings, gpa: Allocator) Allocator.Error![]u8 {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var parts: std.ArrayList([]const u8) = .empty;
        if (self.use_alternative_font_for_ui) |b| try parts.append(arena, try settings_text.setting(arena, "use_alternative_font_for_ui", if (b) "1" else "0"));
        if (!self.contextual_alternates) try parts.append(arena, try settings_text.setting(arena, "contextual_alternates", "0"));
        for ([_][]const u8{ "main_font", "code_font", "font", "fallback_fonts", "font_features" }, [_][]const u8{ self.main_font, self.code_font, self.font, self.fallback_fonts, self.font_features }) |name, v| {
            if (v.len != 0) try parts.append(arena, try settings_text.setting(arena, name, v));
        }
        if (self.line_height) |h| try parts.append(arena, try settings_text.setting(arena, "line_height", try arena.print("{d}", .{h})));
        return std.mem.concat(gpa, u8, parts.items);
    }
};

/// The fonts opened, the one named that could not be, if any, and the
/// features of code text.
pub const Opened = struct { main: fnt.Tag, code: fnt.Tag, faces: Faces, failed: ?[]const u8, features: Features };

/// Features of code text, and an entry of `font_features` passed over.
pub const Features = struct { tags: []const [4]u8, skipped: ?[]const u8 = null };

/// The font at `path`; null for none, and for one that cannot be read,
/// which is then `failed`.
fn userFont(cache: *fnt.Cache, io: std.Io, path: ?[]const u8, failed: *?[]const u8) Allocator.Error!?fnt.Tag {
    return cache.tagFromPath(io, path orelse return null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            failed.* = path;
            return null;
        },
    };
}

/// The other faces of the main font (#524), each null where it has none.
pub const Faces = struct { strong: ?fnt.Tag = null, emphasis: ?fnt.Tag = null, strong_emphasis: ?fnt.Tag = null };

/// The faces of the font `main`, by the names Windows' own fonts give
/// their files beside the regular one's (`b`, `bd`), or fonts named by
/// style (`-Bold`).
fn faces(arena: Allocator, cache: *fnt.Cache, io: std.Io, main: fnt.Tag) Allocator.Error!Faces {
    const path = cache.pathFromTag(main);
    return .{
        .strong = try face(arena, cache, io, path, &.{ "b", "bd", "-Bold" }),
        .emphasis = try face(arena, cache, io, path, &.{ "i", "-Italic" }),
        .strong_emphasis = try face(arena, cache, io, path, &.{ "z", "bi", "-BoldItalic" }),
    };
}

fn face(arena: Allocator, cache: *fnt.Cache, io: std.Io, main: []const u8, suffixes: []const []const u8) Allocator.Error!?fnt.Tag {
    for (suffixes) |x| {
        const path = try faceFile(arena, main, x) orelse continue;
        std.Io.Dir.cwd().access(io, path, .{}) catch continue;
        return cache.tagFromPath(io, path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return null;
}

/// The file a face with `suffix` would have beside `main`, the regular one.
pub fn faceFile(arena: Allocator, main: []const u8, suffix: []const u8) Allocator.Error!?[]const u8 {
    const ext = std.Io.Dir.path.extension(main);
    const stem = main[0 .. main.len - ext.len];
    if (stem.len == 0) return null;
    const named = std.ascii.endsWithIgnoreCase(stem, "-Regular");
    if (named != (suffix[0] == '-')) return null;
    return try std.mem.concat(arena, u8, &.{ stem[0 .. stem.len - if (named) "-Regular".len else 0], suffix, ext });
}

/// The multiple of the font size `v` says, null for none taken.
pub fn lineHeightOf(v: []const u8) ?f32 {
    const h = std.fmt.parseFloat(f32, std.mem.trim(u8, v, " \t")) catch return null;
    return if (editor_line_height.taken(h)) h else null;
}

fn orNull(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

/// The settings of `text`'s top-level nodes; the rest is passed over.
pub fn read(gpa: Allocator, text: []const u8) Allocator.Error!Settings {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try metadesk.parseText(arena, "", text);
    var self: Settings = .{ .gpa = gpa };
    errdefer self.deinit();
    if (try settings_text.value(arena, parsed.root, "use_alternative_font_for_ui")) |v| self.use_alternative_font_for_ui = settings_text.flag(v);
    if (try settings_text.value(arena, parsed.root, "contextual_alternates")) |v| self.contextual_alternates = settings_text.flag(v) orelse true;
    inline for (.{ "main_font", "code_font", "font", "fallback_fonts", "font_features" }) |name| {
        if (try settings_text.value(arena, parsed.root, name)) |v| @field(self, name) = try gpa.dupe(u8, v);
    }
    if (try settings_text.value(arena, parsed.root, "line_height")) |v| self.line_height = lineHeightOf(v);
    return self;
}
