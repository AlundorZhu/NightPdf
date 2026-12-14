//! One tile of one page into a caller-owned RGBA8 buffer.

use hayro::hayro_interpret::util::TransformExt;
use hayro::hayro_interpret::{InterpreterSettings, RenderContent};
use hayro::kurbo::Affine;
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::vello_cpu::{PixmapMut, RasterizerSettings, TargetInit};
use hayro::{Embolden, RenderSettings, render_into};

use crate::types::{
    ERR_ARGUMENT, ERR_PAGE_RANGE, OK, RENDER_EMBOLDEN, RENDER_NIGHT, RENDER_NO_ANNOTATIONS,
    RENDER_PRINT, TileRequest,
};
use crate::{annots, night};
use crate::worker::Worker;

pub const MAX_SIDE: u32 = 8192;
pub const MAX_PIXELS: u64 = 64 << 20;
pub const MAX_SCALE: f64 = 256.0;

/// `RENDER_EMBOLDEN`: grows filled glyphs to the weight macOS font smoothing gives
/// CoreGraphics text, whose dilation is proportional to the em size up to about 50 px/em (+28 %
/// ink on sample.pdf at 1–3×, +17 % at 8×). Tuned on sample.pdf, tests/weight.rs.
pub const MAC_EMBOLDEN: Embolden = Embolden { per_ppem: 0.0065, min: 0.0, max: 0.35 };

/// The byte count of the tile's buffer, if the tile is within the limits.
pub fn checked_len(tile: &TileRequest) -> Option<usize> {
    let sides_ok = (1..=MAX_SIDE).contains(&tile.width) && (1..=MAX_SIDE).contains(&tile.height);
    let pixels = tile.width as u64 * tile.height as u64;
    let scale_ok = tile.scale.is_finite() && tile.scale > 0.0 && tile.scale <= MAX_SCALE;
    let origin_ok = tile.origin_x.is_finite() && tile.origin_y.is_finite();
    (sides_ok && pixels <= MAX_PIXELS && scale_ok && origin_ok).then_some(pixels as usize * 4)
}

/// Opaque white, or night paper (25) when the tile asked for night: what the buffer holds on error.
pub fn fill_paper(out: &mut [u8], flags: u32) {
    let v = if flags & RENDER_NIGHT != 0 { night::gray_lut()[255] } else { 255 };
    for p in out.chunks_mut(4) {
        for (i, c) in p.iter_mut().enumerate() {
            *c = if i == 3 { 255 } else { v };
        }
    }
}

/// The page's decoded content, which its parse keeps once it has been read.
pub fn decoded_len(page: &hayro::hayro_syntax::page::Page<'_>) -> usize {
    page.page_stream().map_or(0, <[u8]>::len)
}

/// `out` is exactly the tile's `checked_len` bytes.
pub fn render(worker: &mut Worker, tile: &TileRequest, out: &mut [u8]) -> i32 {
    if tile.page >= worker.doc.page_count() {
        return ERR_PAGE_RANGE;
    }
    let (w, h) = (tile.width as u16, tile.height as u16);
    let (cell, ctx, resources) = worker.prepare(Some(tile.scale));
    let mut content = RenderContent::PAGE;
    if tile.flags & RENDER_NO_ANNOTATIONS == 0 {
        content |= RenderContent::ANNOTATIONS;
    }
    let print = tile.flags & RENDER_PRINT != 0;
    let settings = InterpreterSettings { render_content: content, print, ..Default::default() };
    let mut render_settings = RenderSettings::default();
    if tile.flags & RENDER_EMBOLDEN != 0 {
        render_settings.embolden = MAC_EMBOLDEN;
    }
    // Night keeps images as they are: hayro says where it painted them (the rule is on
    // `RenderSettings::image_coverage`), and the night transform leaves those pixels alone.
    render_settings.image_coverage = tile.flags & RENDER_NIGHT != 0;
    let drawn = cell.with_dependent(|pdf, caches| {
        let Some(page) = pdf.pages().get(tile.page as usize) else { return None };
        ctx.reset_and_resize(w, h);
        let transform = Affine::translate((-tile.origin_x, -tile.origin_y))
            * Affine::scale(tile.scale)
            * page.initial_transform(true).to_kurbo();
        let cover = render_into(page, &caches.render, &settings, &render_settings, ctx, transform);
        if content.contains(RenderContent::ANNOTATIONS) {
            annots::paint_fallbacks(page, ctx, transform, print);
        }
        ctx.flush();
        let target = PixmapMut::new(w, h, out)?;
        ctx.render_with(
            target,
            resources,
            RasterizerSettings { target_init: TargetInit::Clear(WHITE), ..Default::default() },
        );
        Some((decoded_len(page), cover))
    });
    let Some((decoded, cover)) = drawn else {
        return ERR_ARGUMENT;
    };
    worker.note_decoded(tile.page, decoded);
    if tile.flags & RENDER_NIGHT != 0 {
        match cover {
            Some(cover) => night::apply_hybrid_masked(out, cover.data_as_u8_slice()),
            None => night::apply_hybrid(out),
        }
    }
    OK
}
