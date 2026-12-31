//! The height of a row of code text, a multiple of the font size, as CSS's
//! unitless `line-height` and the Customize section of commitmono.com take
//! it, in place of the reference's 1.5 times the font's own line height
//! (ascent, descent and gap), which spaced each font by the gap it builds in.

const std = @import("std");
const rstd = @import("rstd");

const fnt = rstd.rgl.font.cache;

/// Rows as tall as the font size times this when the user sets none
/// (emanspeaks, 2026-12-30); commitmono.com sets its code at 1.
pub const default: f32 = 1.2;

/// The least and greatest multiples taken; others leave the default.
pub const min: f32 = 0.5;
pub const max: f32 = 4;

/// A row's height in whole pixels, the nearest to `factor` times the size
/// of `size` points.
pub fn pixels(size: f32, factor: f32) f32 {
    return @max(1, @round(fnt.emPixels(size) * factor));
}

/// Whether `factor` is one of the multiples taken.
pub fn taken(factor: f32) bool {
    return factor >= min and factor <= max;
}

/// How far the highest glyph of a font of metrics `m` rises above the top
/// of a row `height` pixels tall whose text is placed as a box places it
/// (`Box.textPosition`), and into the `covered` pixels below that top which
/// something else draws over; in whole pixels and at most the row's
/// height, 0 where it stays clear of them.
pub fn overshoot(m: fnt.Metrics, height: f32, covered: f32) f32 {
    const baseline = @floor(height / 2 + m.ascent / 2 - m.descent / 2);
    return std.math.clamp(@ceil(m.top + covered - baseline), 0, height);
}
