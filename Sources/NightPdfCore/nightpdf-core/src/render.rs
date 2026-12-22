//! One tile of one page into a caller-owned RGBA8 buffer.

use hayro::hayro_interpret::util::TransformExt;
use hayro::hayro_interpret::{InterpreterSettings, RenderContent};
use hayro::kurbo::Affine;
use hayro::vello_cpu::color::palette::css::WHITE;
use hayro::vello_cpu::{PixmapMut, RasterizerSettings, TargetInit};
use hayro::{Embolden, RenderSettings, render_into};

use crate::api::CoreError;
use crate::types::{RENDER_EMBOLDEN, RENDER_NIGHT, RENDER_NO_ANNOTATIONS, TileRequest};
use crate::{annots, night};
use crate::worker::Worker;

pub const MAX_SIDE: u32 = 8192;
pub const MAX_PIXELS: u64 = 64 << 20;
pub const MAX_SCALE: f64 = 256.0;

/// `RENDER_EMBOLDEN`: grows filled glyphs to the weight macOS font smoothing gives
/// CoreGraphics text, whose dilation is proportional to the em size up to about 50 px/em (+22–23 %
/// ink on tracemonkey.pdf page 1 at 1–3×, +16 % at 8×). Tuned on an earlier test PDF,
/// tests/weight.rs.
pub const MAC_EMBOLDEN: Embolden = Embolden { per_ppem: 0.0065, min: 0.0, max: 0.35 };

/// The byte count of the tile's buffer, if the tile is within the limits.
pub fn checked_len(tile: &TileRequest) -> Option<usize> {
    let sides_ok = (1..=MAX_SIDE).contains(&tile.width) && (1..=MAX_SIDE).contains(&tile.height);
    let pixels = tile.width as u64 * tile.height as u64;
    let scale_ok = tile.scale.is_finite() && tile.scale > 0.0 && tile.scale <= MAX_SCALE;
    let origin_ok = tile.origin_x.is_finite() && tile.origin_y.is_finite();
    (sides_ok && pixels <= MAX_PIXELS && scale_ok && origin_ok).then_some(pixels as usize * 4)
}

/// Copies a tile's opaque RGBA pixels, `width` a row, to BGRA rows `bytes_per_row` apart.
///
/// # Safety
/// `target` must be valid for writes of that many rows, and nothing else may use them meanwhile.
pub unsafe fn copy_bgra(pixels: &[u8], width: usize, target: *mut u8, bytes_per_row: usize) {
    for (row, line) in pixels.chunks_exact(width * 4).enumerate() {
        let out = unsafe { std::slice::from_raw_parts_mut(target.add(row * bytes_per_row), line.len()) };
        for (to, from) in out.chunks_exact_mut(4).zip(line.chunks_exact(4)) {
            to.copy_from_slice(&[from[2], from[1], from[0], 255]);
        }
    }
}

/// The page's decoded content, which its parse keeps once it has been read.
pub fn decoded_len(page: &hayro::hayro_syntax::page::Page<'_>) -> usize {
    page.page_stream().map_or(0, <[u8]>::len)
}

/// `out` is exactly the tile's `checked_len` bytes.
pub fn render(worker: &mut Worker, tile: &TileRequest, out: &mut [u8]) -> Result<(), CoreError> {
    if tile.page >= worker.doc.pages.len() {
        return Err(CoreError::PageRange);
    }
    let (w, h) = (tile.width as u16, tile.height as u16);
    let (cell, ctx, resources) = worker.prepare(Some(tile.scale));
    let mut content = RenderContent::PAGE;
    if tile.flags & RENDER_NO_ANNOTATIONS == 0 {
        content |= RenderContent::ANNOTATIONS;
    }
    let settings = InterpreterSettings { render_content: content, ..Default::default() };
    let mut render_settings = RenderSettings::default();
    if tile.flags & RENDER_EMBOLDEN != 0 {
        render_settings.embolden = MAC_EMBOLDEN;
    }
    // Night keeps images as they are: hayro says where it painted them (the rule is on
    // `RenderSettings::image_coverage`), and the night transform leaves those pixels alone.
    render_settings.image_coverage = tile.flags & RENDER_NIGHT != 0;
    let drawn = cell.with_dependent(|pdf, caches| {
        let Some(page) = pdf.pages().get(tile.page) else { return None };
        ctx.reset_and_resize(w, h);
        let transform = Affine::translate((-tile.origin_x, -tile.origin_y))
            * Affine::scale(tile.scale)
            * page.initial_transform(true).to_kurbo();
        let cover = render_into(page, &caches.render, &settings, &render_settings, ctx, transform);
        if content.contains(RenderContent::ANNOTATIONS) {
            annots::paint_fallbacks(page, ctx, transform);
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
    let (decoded, cover) = drawn.ok_or(CoreError::PageRange)?;
    worker.note_decoded(tile.page, decoded);
    if tile.flags & RENDER_NIGHT != 0 {
        match cover {
            Some(cover) => night::apply_hybrid_masked(out, cover.data_as_u8_slice()),
            None => night::apply_hybrid(out),
        }
    }
    Ok(())
}
