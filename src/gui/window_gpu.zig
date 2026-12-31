//! The window's frames on the GPU (`gpu_frame.zig`, #494) and what happens
//! when they fail (#992): the window draws in software, and a failure that
//! may pass is tried again later (`gpu_retry.zig`) by making the frames on
//! the GPU anew; a failure that cannot pass, or the user's `software`,
//! keeps the software surface. What the status bar is to say is returned.

const std = @import("std");
const rstd = @import("rstd");

const GpuFrame = @import("gpu_frame.zig");
const GpuRetry = @import("gpu_retry.zig");
const line = @import("table.zig");

const build_options = @import("build_options");
const rgl = rstd.rgl;
const win32 = rstd.win32.everything;
const Allocator = std.mem.Allocator;

const WindowGpu = @This();

/// The timer of the next try after a failure.
pub const timer: usize = 3;

/// The frames on the GPU, while it draws them.
frame: ?GpuFrame = null,
/// The user's `renderer`.
renderer: line.Renderer = .auto,
instance: ?win32.HINSTANCE = null,
hwnd: ?win32.HWND = null,
retry: GpuRetry = .{},
/// The status bar said that the GPU failed, and is to say when it is back.
said: bool = false,
/// Tries that fail on purpose, in a build with `-Dgpu-faults`, and how.
faults: u32 = 0,
fault: anyerror = error.Unknown,

/// What the status bar is to say.
pub const Say = union(enum) {
    nothing,
    /// The GPU could not be had when the window opened.
    not_used: anyerror,
    /// The GPU failed; `again` when it is to be tried again.
    failed: struct { err: anyerror, again: bool },
    back,
};

/// Makes the frames on the GPU for `hwnd`, unless the user asked for
/// software; the status bar says why not when the user asked for Vulkan.
pub fn open(self: *WindowGpu, gpa: Allocator, instance: ?win32.HINSTANCE, hwnd: win32.HWND, renderer: line.Renderer) Say {
    self.* = .{ .renderer = renderer, .instance = instance, .hwnd = hwnd };
    if (renderer == .software) return .nothing;
    // no Vulkan without it
    if (instance == null) {
        self.retry.given_up = true;
        return .nothing;
    }
    self.frame = self.make(gpa) catch |err| {
        const again = self.failed(err);
        if (renderer != .vulkan) return .nothing;
        self.said = true;
        return if (again) .{ .failed = .{ .err = err, .again = true } } else .{ .not_used = err };
    };
    return .nothing;
}

pub fn close(self: *WindowGpu, gpa: Allocator) void {
    if (self.frame) |*g| g.close(gpa);
    self.frame = null;
    if (self.hwnd) |h| _ = win32.KillTimer(h, timer);
}

/// After `err` on the GPU's frame: back to the software surface.
pub fn frameFailed(self: *WindowGpu, gpa: Allocator, err: anyerror) Say {
    if (self.frame) |*g| g.close(gpa);
    self.frame = null;
    self.said = true;
    return .{ .failed = .{ .err = err, .again = self.failed(err) } };
}

/// Tries the GPU again, at its timer; the next frame is to be drawn
/// whole where the GPU is back.
pub fn tryAgain(self: *WindowGpu, gpa: Allocator) Say {
    const hwnd = self.hwnd orelse return .nothing;
    _ = win32.KillTimer(hwnd, timer);
    if (self.frame != null or self.retry.given_up or self.renderer == .software) return .nothing;
    const now = win32.GetTickCount64();
    self.retry.tried(now);
    // for the checks of the retries
    if (build_options.gpu_faults) std.debug.print("riptide: the GPU is tried again at {d} ms\n", .{now});
    self.frame = self.make(gpa) catch |err| {
        // said once when it failed; again only when it is given up
        return if (self.said and !self.failed(err)) .{ .failed = .{ .err = err, .again = false } } else .nothing;
    };
    return .nothing;
}

/// An event that may end a failure (a display change, an unlock, the
/// window's activation) tries the GPU at once.
pub fn nudge(self: *WindowGpu, gpa: Allocator) Say {
    if (!self.retry.nudged(win32.GetTickCount64())) return .nothing;
    return self.tryAgain(gpa);
}

/// A frame was presented on the GPU.
pub fn presented(self: *WindowGpu) Say {
    self.retry.worked(win32.GetTickCount64());
    if (!self.said) return .nothing;
    self.said = false;
    return .back;
}

/// The failure asked for in a build with `-Dgpu-faults`, if one is left.
pub fn takeFault(self: *WindowGpu) ?anyerror {
    if (!build_options.gpu_faults or self.faults == 0) return null;
    self.faults -= 1;
    return self.fault;
}

fn make(self: *WindowGpu, gpa: Allocator) !GpuFrame {
    if (self.takeFault()) |err| return err;
    return GpuFrame.open(gpa, self.instance orelse return error.NoVulkanDevice, self.hwnd orelse return error.NoVulkanDevice);
}

/// Whether the GPU is to be tried again after `err`, at the timer.
fn failed(self: *WindowGpu, err: anyerror) bool {
    const wait = self.retry.failed(rgl.vulkan.failure.mayPass(err)) orelse return false;
    if (self.hwnd) |h| _ = win32.SetTimer(h, timer, wait, null);
    return true;
}
