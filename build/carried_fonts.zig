//! The fonts RIPTIDE carries, from chasingdaylight/fonts (`fonts.zig`), as
//! the module `carried_fonts`: the interface's and the code's
//! (`src/ide/font_settings.zig`), the interface's other faces, and those
//! that draw what these lack (`src/ide/fallback_fonts.zig`); each one's
//! bytes under its name, and the licenses, which a test holds equal to
//! the ones in `licenses/`.

// cspell:ignore rhcnm rhypercommitnerdmono

const std = @import("std");
const fonts = @import("fonts.zig");

/// A license file in the package, and the copy kept here.
const License = struct { file: []const u8, kept: []const u8 };

/// A font by its name in the module: its file and its licenses.
const Font = struct { name: []const u8, file: []const u8, licenses: []const License };

const arimo = [_]License{.{ .file = "text-fonts/arimo/OFL.txt", .kept = "licenses/arimo.txt" }};

/// The Nerd Fonts licenses the release of RHyperCommitNerdMono carries:
/// Nerd Fonts', its audit, and each glyph set's.
const nerd_fonts = [_]License{
    .{ .file = "rhcnm/nerd-fonts/LICENSE", .kept = "licenses/nerd-fonts.txt" },
    .{ .file = "rhcnm/nerd-fonts/license-audit.md", .kept = "licenses/nerd-fonts-license-audit.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/codicons/LICENSE.txt", .kept = "licenses/nerd-fonts-codicons.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/font-awesome/LICENSE.txt", .kept = "licenses/nerd-fonts-font-awesome.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/materialdesign/LICENSE", .kept = "licenses/nerd-fonts-materialdesign.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/octicons/LICENSE", .kept = "licenses/nerd-fonts-octicons.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/pomicons/LICENSE", .kept = "licenses/nerd-fonts-pomicons.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/powerline-extra/LICENSE", .kept = "licenses/nerd-fonts-powerline-extra.txt" },
    .{ .file = "rhcnm/nerd-fonts/glyphs/powerline-symbols/LICENSE.txt", .kept = "licenses/nerd-fonts-powerline-symbols.txt" },
};

/// The code's and the terminal's font, Regular only: neither draws bold
/// or italic code.
const code: Font = .{ .name = "code", .file = "rhcnm/RHyperCommitNerdMono-Regular.ttf", .licenses = &([_]License{
    .{ .file = "rhcnm/OFL.txt", .kept = "licenses/rhypercommitnerdmono.txt" },
    .{ .file = "rhcnm/OFL-AtkinsonHyperlegibleMono.txt", .kept = "licenses/atkinson-hyperlegible-mono.txt" },
} ++ nerd_fonts) };

const carried = [_]Font{
    .{ .name = "main", .file = "text-fonts/arimo/fonts/ttf/Arimo-Regular.ttf", .licenses = &arimo },
    .{ .name = "main_strong", .file = "text-fonts/arimo/fonts/ttf/Arimo-Bold.ttf", .licenses = &arimo },
    .{ .name = "main_emphasis", .file = "text-fonts/arimo/fonts/ttf/Arimo-Italic.ttf", .licenses = &arimo },
    .{ .name = "main_strong_emphasis", .file = "text-fonts/arimo/fonts/ttf/Arimo-BoldItalic.ttf", .licenses = &arimo },
    code,
    // the icons of Nerd Fonts, which Arimo lacks
    .{ .name = "symbols", .file = "nerd-fonts/symbols-only/SymbolsNerdFont-Regular.ttf", .licenses = &.{.{ .file = "nerd-fonts/symbols-only/LICENSE", .kept = "licenses/symbols-nerd-font.txt" }} },
    .{ .name = "ideographs", .file = "text-fonts/droid-sans-fallback/data/fonts/DroidSansFallback.ttf", .licenses = &.{.{ .file = "text-fonts/droid-sans-fallback/data/fonts/NOTICE", .kept = "licenses/droid-sans-fallback.txt" }} },
    .{ .name = "emoji", .file = "text-fonts/noto-color-emoji/2D/fonts/Noto-COLRv1.ttf", .licenses = &.{.{ .file = "text-fonts/noto-color-emoji/2D/fonts/LICENSE", .kept = "licenses/noto-color-emoji.txt" }} },
};

pub fn module(b: *std.Build) *std.Build.Module {
    const wf = b.addWriteFiles();
    var source: []const u8 = "";
    var licenses: []const u8 = "";
    for (carried) |f| {
        _ = wf.addCopyFile(fonts.path(b, f.file), f.name);
        source = b.fmt("{s}pub const {s} = @embedFile(\"{s}\");\n", .{ source, f.name, f.name });
        for (f.licenses, 0..) |l, i| {
            const name = b.fmt("{s}_license{d}", .{ f.name, i });
            _ = wf.addCopyFile(fonts.path(b, l.file), name);
            _ = wf.addCopyFile(b.path(l.kept), b.fmt("{s}_kept", .{name}));
            licenses = b.fmt("{s}    .{{ @embedFile(\"{s}\"), @embedFile(\"{s}_kept\") }},\n", .{ licenses, name, name });
        }
    }
    source = b.fmt("{s}/// Each font's licenses in the package, and the ones kept.\npub const licenses = [_][2][]const u8{{\n{s}}};\n", .{ source, licenses });
    return b.createModule(.{ .root_source_file = wf.add("carried_fonts.zig", source) });
}
