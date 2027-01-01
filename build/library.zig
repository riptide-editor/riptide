//! RIPTIDE's library (`src/lib`, the module `riptide`; docs/design.md) and
//! its tests, with the programs they debug: the debugger's own of Zig
//! (`src/lib/_os/windows/demon/_test`) and the Debugger Engine's of C with
//! a plugin DLL (`src/lib/_os/windows/dbgeng/_test`), each also of 32 bits.

// cspell:ignore gcodeview

const std = @import("std");
const rstd = @import("rstd");

const CompileCommands = @import("compile_commands.zig");

const rstdbuild = rstd.buildutils;
const Build = std.Build;

/// The module `riptide`, for RIPTIDE and for the programs that depend on it;
/// it takes the target of what imports it.
pub fn module(b: *Build, rstd_mod: rstdbuild.DepModule) *Build.Module {
    const mod = b.addModule("riptide", .{ .root_source_file = b.path("src/lib/__root__.zig") });
    rstd_mod.addImportToModule(mod);
    return mod;
}

/// The library's tests, of `target`, with `test_bins`, run by `step`.
pub fn addTests(b: *Build, step: *Build.Step, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, rstd_mod: rstdbuild.DepModule, test_bins: *Build.Module, filters: []const []const u8, commands: CompileCommands) void {
    const mod = b.createModule(.{ .root_source_file = b.path("src/lib/__root__.zig"), .target = target, .optimize = optimize });
    rstd_mod.addImportToModule(mod);
    mod.addImport("test_bins", test_bins);
    if (target.result.os.tag == .windows and target.result.cpu.arch == .x86_64) {
        const x86 = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows, .abi = target.result.abi });
        const opts = b.addOptions();
        for ([_]Build.ResolvedTarget{ target, x86 }, [_][]const u8{ "path", "path_x86" }) |t, name| {
            const debuggee = b.addExecutable(.{ .name = "demon-debuggee", .root_module = b.createModule(.{
                .root_source_file = b.path("src/lib/_os/windows/demon/_test/debuggee.zig"),
                .target = t,
                .optimize = optimize,
            }) });
            rstdbuild.addWin32ToModIfWinTgt(b, t, debuggee.root_module);
            opts.addOptionPath(name, debuggee.getEmittedBin());
        }
        mod.addImport("demon_debuggee", opts.createModule());
        mod.addImport("dbgeng_debuggee", dbgengDebuggee(b, target, commands));
    }
    const tests = b.addTest(.{ .name = "riptide-lib-test", .root_module = mod, .filters = filters });
    const run = b.addRunArtifact(tests);
    // the tests start programs and read files that are no input of the step
    run.has_side_effects = true;
    step.dependOn(&run.step);
}

/// The paths of the Debugger Engine's debuggee, with a PDB beside it, of its
/// source, and of the plugin DLL.
fn dbgengDebuggee(b: *Build, target: Build.ResolvedTarget, commands: CompileCommands) *Build.Module {
    const dir = "src/lib/_os/windows/dbgeng/_test/";
    const flags: []const []const u8 = &.{ "-std=c11", "-gcodeview", "-fno-sanitize=all" };
    const opts = b.addOptions();
    for ([_]std.Target.Cpu.Arch{ .x86_64, .x86 }, [_][]const u8{ "path", "path_x86" }) |arch, name| {
        const mod = b.createModule(.{
            .root_source_file = null,
            .target = b.resolveTargetQuery(.{ .cpu_arch = arch, .os_tag = .windows, .abi = .gnu }),
            .optimize = .debug,
            .link_libc = true,
        });
        mod.addCSourceFile(.{ .file = b.path(dir ++ "debuggee.c"), .flags = flags });
        if (arch == .x86_64) commands.addModule(mod);
        const debuggee = b.addExecutable(.{ .name = "dbgeng-debuggee", .root_module = mod, .use_llvm = true, .use_lld = true });
        _ = debuggee.getEmittedPdb();
        opts.addOptionPath(name, debuggee.getEmittedBin());
    }
    opts.addOptionPath("source", b.path(dir ++ "debuggee.c"));
    const plugin_mod = b.createModule(.{ .root_source_file = null, .target = target, .optimize = .debug, .link_libc = true });
    plugin_mod.addCSourceFile(.{ .file = b.path(dir ++ "plugin.c"), .flags = flags });
    commands.addModule(plugin_mod);
    const plugin = b.addLibrary(.{ .name = "dbgeng-plugin", .root_module = plugin_mod, .linkage = .dynamic, .use_llvm = true, .use_lld = true });
    _ = plugin.getEmittedPdb();
    opts.addOptionPath("plugin", plugin.getEmittedBin());
    opts.addOptionPath("plugin_source", b.path(dir ++ "plugin.c"));
    return opts.createModule();
}
