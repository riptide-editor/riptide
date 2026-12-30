//! Where RIPTIDE takes a file of chasingdaylight/fonts from: the one place
//! that maps a path in that repository (`text-fonts/arimo/OFL.txt`) to the
//! dependency of `build.zig.zon` that holds it, for `carried_fonts.zig`
//! and `icon_font.zig`. Each folder is the archive of release v0.1.0 named
//! as the folder, which holds it at its path in the repository, and is the
//! dependency of the package's name (`text-fonts/arimo` is `arimo`,
//! `icon-fonts/font-awesome-4` is `font_awesome_4`). A path under `rhcnm/`
//! is a file of the release of RHyperCommitNerdMono, which is built there
//! and not kept in the tree.

// cspell:ignore rhcnm

const std = @import("std");

/// The folders of the repository RIPTIDE takes files from.
const folders = [_][]const u8{
    "icon-fonts/codicons",
    "icon-fonts/elusive-icons",
    "icon-fonts/entypo-2",
    "icon-fonts/fluent-system-icons",
    "icon-fonts/font-awesome-4",
    "icon-fonts/iconic",
    "icon-fonts/modern-pictograms-1",
    "icon-fonts/typicons",
    "nerd-fonts/symbols-only",
    "text-fonts/arimo",
    "text-fonts/droid-sans-fallback",
    "text-fonts/noto-color-emoji",
};

const release_prefix = "rhcnm/";

/// The file at `sub_path`, a path in the repository or under `rhcnm/`.
/// Panics on a path in no folder of the list, a mistake in the build.
pub fn path(b: *std.Build, sub_path: []const u8) std.Build.LazyPath {
    if (std.mem.startsWith(u8, sub_path, release_prefix)) return b.dependency("rhcnm", .{}).path(sub_path[release_prefix.len..]);
    for (folders) |folder| {
        if (std.mem.startsWith(u8, sub_path, folder) and sub_path.len > folder.len and sub_path[folder.len] == '/')
            return holder(b, folder).path(sub_path);
    }
    std.debug.panic("{s}: in no folder of build/fonts.zig", .{sub_path});
}

/// The icon sets' folders, at their paths in the repository, as one tree
/// for the icon font generator.
pub fn iconSources(b: *std.Build) std.Build.LazyPath {
    const wf = b.addWriteFiles();
    for (folders) |folder| {
        if (std.mem.startsWith(u8, folder, "icon-fonts/")) _ = wf.addCopyDirectory(holder(b, folder).path(folder), folder, .{});
    }
    return wf.getDirectory();
}

/// The dependency that holds `folder`: its archive, by the package's name.
fn holder(b: *std.Build, folder: []const u8) *std.Build.Dependency {
    const name = b.fmt("{s}", .{std.Io.Dir.path.basename(folder)});
    std.mem.replaceScalar(u8, name, '-', '_');
    return b.dependency(name, .{});
}
