//! Night mode as a post-process over an opaque RGBA8 buffer. Reproduces the CoreGraphics
//! drawing it replaces: a difference blend with gray INK over the page, then the page hue-blended
//! on top (PDF non-separable Hue: SetLum(SetSat(Cs, Sat(Cb)), Lum(Cb)), ISO 32000 §11.3.5.3).

use std::sync::OnceLock;

/// CoreGraphics quantises the 0.9 gray to 230.
pub const INK: f32 = 230.0 / 255.0;

#[inline]
fn lum(c: [f32; 3]) -> f32 {
    0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2]
}

#[inline]
fn clip_color(mut c: [f32; 3]) -> [f32; 3] {
    let l = lum(c);
    let n = c[0].min(c[1]).min(c[2]);
    let x = c[0].max(c[1]).max(c[2]);
    if n < 0.0 {
        for v in &mut c {
            *v = l + (*v - l) * l / (l - n);
        }
    }
    if x > 1.0 {
        for v in &mut c {
            *v = l + (*v - l) * (1.0 - l) / (x - l);
        }
    }
    c
}

#[inline]
fn set_lum(c: [f32; 3], l: f32) -> [f32; 3] {
    let d = l - lum(c);
    clip_color([c[0] + d, c[1] + d, c[2] + d])
}

#[inline]
fn set_sat(c: [f32; 3], s: f32) -> [f32; 3] {
    let mut idx = [0usize, 1, 2];
    idx.sort_by(|&a, &b| c[a].total_cmp(&c[b]));
    let (mn, md, mx) = (idx[0], idx[1], idx[2]);
    let mut out = [0.0f32; 3];
    if c[mx] > c[mn] {
        out[md] = (c[md] - c[mn]) * s / (c[mx] - c[mn]);
        out[mx] = s;
    }
    out
}

#[inline]
fn sat(c: [f32; 3]) -> f32 {
    c[0].max(c[1]).max(c[2]) - c[0].min(c[1]).min(c[2])
}

/// The reference formula for one pixel.
pub fn night_pixel(r: u8, g: u8, b: u8) -> [u8; 3] {
    let p = [r as f32 / 255.0, g as f32 / 255.0, b as f32 / 255.0];
    let cb = [(p[0] - INK).abs(), (p[1] - INK).abs(), (p[2] - INK).abs()];
    let o = set_lum(set_sat(p, sat(cb)), lum(cb));
    [(o[0] * 255.0 + 0.5) as u8, (o[1] * 255.0 + 0.5) as u8, (o[2] * 255.0 + 0.5) as u8]
}

/// Same maths without the sort, for the remainder pixels of `apply_hybrid`.
#[inline]
fn night_pixel_fast(r: u8, g: u8, b: u8) -> [u8; 3] {
    let k = 1.0 / 255.0;
    let p = [r as f32 * k, g as f32 * k, b as f32 * k];
    let cb = [(p[0] - INK).abs(), (p[1] - INK).abs(), (p[2] - INK).abs()];
    let s = cb[0].max(cb[1]).max(cb[2]) - cb[0].min(cb[1]).min(cb[2]);
    let mx = p[0].max(p[1]).max(p[2]);
    let mn = p[0].min(p[1]).min(p[2]);
    let f = if mx > mn { s / (mx - mn) } else { 0.0 };
    let c = [(p[0] - mn) * f, (p[1] - mn) * f, (p[2] - mn) * f];
    let d = lum(cb) - lum(c);
    let o = clip_color([c[0] + d, c[1] + d, c[2] + d]);
    [(o[0] * 255.0 + 0.5) as u8, (o[1] * 255.0 + 0.5) as u8, (o[2] * 255.0 + 0.5) as u8]
}

/// Gray in → gray out: |v − 230|.
pub fn gray_lut() -> &'static [u8; 256] {
    static LUT: OnceLock<[u8; 256]> = OnceLock::new();
    LUT.get_or_init(|| {
        let mut lut = [0u8; 256];
        for (i, v) in lut.iter_mut().enumerate() {
            *v = night_pixel(i as u8, i as u8, i as u8)[0];
        }
        lut
    })
}

/// Every pixel through `night_pixel` (tests' reference).
pub fn apply_exact(px: &mut [u8]) {
    for p in px.chunks_exact_mut(4) {
        let o = night_pixel(p[0], p[1], p[2]);
        p[..3].copy_from_slice(&o);
    }
}

/// 8 pixels at a time: all gray → the lookup table, else a branch-free f32 path LLVM vectorises.
/// Within 1 of `apply_exact`. Alpha is left alone.
pub fn apply_hybrid(px: &mut [u8]) {
    const N: usize = 8;
    let lut = gray_lut();
    let k = 1.0f32 / 255.0;
    let mut chunks = px.chunks_exact_mut(4 * N);
    for ch in &mut chunks {
        let mut gray = true;
        for i in 0..N {
            gray &= ch[4 * i] == ch[4 * i + 1] && ch[4 * i + 1] == ch[4 * i + 2];
        }
        if gray {
            for i in 0..N {
                let v = lut[ch[4 * i] as usize];
                ch[4 * i] = v;
                ch[4 * i + 1] = v;
                ch[4 * i + 2] = v;
            }
            continue;
        }
        let mut r = [0f32; N];
        let mut g = [0f32; N];
        let mut b = [0f32; N];
        for i in 0..N {
            r[i] = ch[4 * i] as f32 * k;
            g[i] = ch[4 * i + 1] as f32 * k;
            b[i] = ch[4 * i + 2] as f32 * k;
        }
        let mut or = [0f32; N];
        let mut og = [0f32; N];
        let mut ob = [0f32; N];
        for i in 0..N {
            let (cr, cg, cbb) = ((r[i] - INK).abs(), (g[i] - INK).abs(), (b[i] - INK).abs());
            let s = cr.max(cg).max(cbb) - cr.min(cg).min(cbb);
            let lb = 0.3 * cr + 0.59 * cg + 0.11 * cbb;
            let mx = r[i].max(g[i]).max(b[i]);
            let mn = r[i].min(g[i]).min(b[i]);
            let den = mx - mn;
            let f = if den > 0.0 { s / den } else { 0.0 };
            let (x, y, z) = ((r[i] - mn) * f, (g[i] - mn) * f, (b[i] - mn) * f);
            let d = lb - (0.3 * x + 0.59 * y + 0.11 * z);
            let (x, y, z) = (x + d, y + d, z + d);
            // ClipColor
            let l = lb;
            let n = x.min(y).min(z);
            let m = x.max(y).max(z);
            let sn = if n < 0.0 { l / (l - n) } else { 1.0 };
            let (x, y, z) = (l + (x - l) * sn, l + (y - l) * sn, l + (z - l) * sn);
            let m2 = l + (m - l) * sn;
            let sx = if m2 > 1.0 { (1.0 - l) / (m2 - l) } else { 1.0 };
            or[i] = l + (x - l) * sx;
            og[i] = l + (y - l) * sx;
            ob[i] = l + (z - l) * sx;
        }
        for i in 0..N {
            ch[4 * i] = (or[i] * 255.0 + 0.5) as u8;
            ch[4 * i + 1] = (og[i] * 255.0 + 0.5) as u8;
            ch[4 * i + 2] = (ob[i] * 255.0 + 0.5) as u8;
        }
    }
    for p in chunks.into_remainder().chunks_exact_mut(4) {
        let o = night_pixel_fast(p[0], p[1], p[2]);
        p[..3].copy_from_slice(&o);
    }
}

/// Night mode that keeps images: `cover` (premultiplied RGBA8, the same size as `px`) is where
/// hayro painted them. Where its alpha is 0 a pixel gets `apply_hybrid`, where it is 255 the
/// pixel is kept, in between `orig·a + night(orig)·(1 − a)`. Runs of uncovered 8-pixel chunks go
/// through `apply_hybrid` as they are, so they come out byte for byte the same; fully covered
/// chunks are skipped.
pub fn apply_hybrid_masked(px: &mut [u8], cover: &[u8]) {
    const CHUNK: usize = 4 * 8;
    assert_eq!(px.len(), cover.len());
    let whole = px.len() / CHUNK * CHUNK;
    let covered = |at: usize| (0..8).fold(0u8, |m, i| m | cover[at + 4 * i + 3]);
    let full = |at: usize| (0..8).all(|i| cover[at + 4 * i + 3] == 255);
    let mut at = 0;
    while at < whole {
        let start = at;
        while at < whole && covered(at) == 0 {
            at += CHUNK;
        }
        if at > start {
            apply_hybrid(&mut px[start..at]);
            continue;
        }
        if !full(at) {
            let mut orig = [0u8; CHUNK];
            orig.copy_from_slice(&px[at..at + CHUNK]);
            apply_hybrid(&mut px[at..at + CHUNK]);
            for i in 0..CHUNK {
                let a = cover[at + i / 4 * 4 + 3] as u32;
                px[at + i] = ((orig[i] as u32 * a + px[at + i] as u32 * (255 - a) + 127) / 255) as u8;
            }
        }
        at += CHUNK;
    }
    for (p, c) in px[whole..].chunks_exact_mut(4).zip(cover[whole..].chunks_exact(4)) {
        let a = c[3] as u32;
        let o = night_pixel_fast(p[0], p[1], p[2]);
        for i in 0..3 {
            p[i] = ((p[i] as u32 * a + o[i] as u32 * (255 - a) + 127) / 255) as u8;
        }
    }
}
