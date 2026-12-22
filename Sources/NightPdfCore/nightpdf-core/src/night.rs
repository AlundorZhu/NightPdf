//! Night mode as a post-process over an opaque RGBA8 buffer. Reproduces the CoreGraphics
//! drawing it replaces: a difference blend with gray INK over the page, then the page hue-blended
//! on top (PDF non-separable Hue: SetLum(SetSat(Cs, Sat(Cb)), Lum(Cb)), ISO 32000 §11.3.5.3).

use std::sync::OnceLock;

/// CoreGraphics quantises the 0.9 gray to 230.
pub const INK: f32 = 230.0 / 255.0;

/// One pixel by the formula above.
pub fn night_pixel(r: u8, g: u8, b: u8) -> [u8; 3] {
    let min = |c: [f32; 3]| c[0].min(c[1]).min(c[2]);
    let max = |c: [f32; 3]| c[0].max(c[1]).max(c[2]);
    let lum = |c: [f32; 3]| 0.3 * c[0] + 0.59 * c[1] + 0.11 * c[2];
    let source = [r, g, b].map(|v| v as f32 / 255.0);
    let backdrop = source.map(|v| (v - INK).abs());
    // SetSat
    let (low, high) = (min(source), max(source));
    let stretch = if high > low { (max(backdrop) - min(backdrop)) / (high - low) } else { 0.0 };
    let saturated = source.map(|v| (v - low) * stretch);
    // SetLum
    let shift = lum(backdrop) - lum(saturated);
    let mut c = saturated.map(|v| v + shift);
    // ClipColor
    let (l, n, x) = (lum(c), min(c), max(c));
    if n < 0.0 {
        c = c.map(|v| l + (v - l) * l / (l - n));
    }
    if x > 1.0 {
        c = c.map(|v| l + (v - l) * (1.0 - l) / (x - l));
    }
    c.map(|v| (v * 255.0 + 0.5) as u8)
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
        let o = night_pixel(p[0], p[1], p[2]);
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
        let o = night_pixel(p[0], p[1], p[2]);
        for i in 0..3 {
            p[i] = ((p[i] as u32 * a + o[i] as u32 * (255 - a) + 127) / 255) as u8;
        }
    }
}
