//! Pages with raster images for the night-mode tests. A fixture's content stream draws its image
//! with `{IM}` and its text with `{TR}` as the text render mode; `build(f, true)` swaps the image
//! for a black unit square and hides the text, so a render of it shows the image's footprint.
//! `/Ph` is a 16 × 16 8-bit RGB photo every fixture has in its resources, and `/Half` a graphics
//! state whose luminosity soft mask shows the left half of the page (x < 100 pt) only.

use super::pdf::PdfBuilder;

pub const JPEG: &[u8] = include_bytes!("../fixtures/night-photo.jpg");
pub const JPEG_SIDE: u32 = 16;

#[derive(Clone, Copy, PartialEq)]
pub enum Img {
    /// 8-bit DeviceRGB, FlateDecode.
    Rgb(u32, u32),
    /// The 16 × 16 baseline JPEG, DCTDecode.
    Dct,
    /// 16 × 16 8-bit RGB with an /SMask whose left half is 128, right half 255.
    SoftMasked,
    /// /ImageMask true, 1 bit, painted red.
    Stencil,
    /// 1-bit DeviceGray.
    Bilevel,
}

pub struct Fixture {
    pub name: &'static str,
    pub image: Img,
    pub content: &'static str,
    /// A form XObject /Fm's content; the page draws it.
    pub form: Option<&'static str>,
}

const TEXT: &str = "BT {TR} /F1 18 Tf 0 g 20 176 Td (Night text) Tj ET\n0.9 0.1 0.1 rg 150 172 30 20 re f\n";

pub fn fixtures() -> Vec<Fixture> {
    let f = |name, image, content, form| Fixture { name, image, content, form };
    vec![
        f("flate-rgb", Img::Rgb(16, 16), "q 120 0 0 100 40 40 cm {IM} Q", None),
        f("dct", Img::Dct, "q 120 0 0 100 40 40 cm {IM} Q", None),
        f("clip-rect", Img::Rgb(16, 16), "q 60 60 80 60 re W n 120 0 0 100 40 40 cm {IM} Q", None),
        f(
            "clip-circle",
            Img::Dct,
            "q 145 90 m 145 114.85 124.85 135 100 135 c 75.15 135 55 114.85 55 90 c 55 65.15 75.15 45 100 45 c \
             124.85 45 145 65.15 145 90 c h W n 120 0 0 100 40 40 cm {IM} Q",
            None,
        ),
        f(
            "rotated",
            Img::Rgb(16, 16),
            "q 1 0 0 1 100 95 cm 0.866 0.5 -0.5 0.866 0 0 cm 1 0 0.3 1 0 0 cm 90 0 0 70 -45 -35 cm {IM} Q",
            None,
        ),
        f("soft-mask", Img::SoftMasked, "q 120 0 0 100 40 40 cm {IM} Q", None),
        f("stencil", Img::Stencil, "q 1 0 0 rg 120 0 0 100 40 40 cm {IM} Q", None),
        f("bilevel", Img::Bilevel, "q 120 0 0 100 40 40 cm {IM} Q", None),
        f(
            "text-over",
            Img::Rgb(16, 16),
            "q 120 0 0 100 40 40 cm {IM} Q BT {TR} /F1 24 Tf 0 g 10 80 Td (Over image) Tj ET",
            None,
        ),
        f("form", Img::Dct, "q 1 0 0 1 20 10 cm /Fm Do Q", Some("q 120 0 0 100 20 30 cm {IM} Q")),
        f("smask-gs", Img::Rgb(16, 16), "q /Half gs 120 0 0 100 40 40 cm {IM} Q", None),
        f("smask-group", Img::Dct, "q /Half gs /Fm Do Q", Some("q 120 0 0 100 40 40 cm {IM} Q")),
        f("no-image", Img::Rgb(16, 16), "0 0.5 0 rg 40 40 120 100 re f 0 0 1 RG 4 w 30 30 m 170 150 l S", None),
    ]
}

/// The pixel at (x, y) of the generated RGB images: hues across, brightness down.
pub fn rgb_at(x: u32, y: u32, w: u32, h: u32) -> [u8; 3] {
    let (u, v) = (x * 255 / (w - 1).max(1), y * 255 / (h - 1).max(1));
    [u as u8, v as u8, (255 - (u + v) / 2) as u8]
}

fn rgb_data(w: u32, h: u32) -> Vec<u8> {
    (0..h).flat_map(|y| (0..w).flat_map(move |x| rgb_at(x, y, w, h))).collect()
}

/// zlib with stored (uncompressed) deflate blocks: a valid FlateDecode stream without a compressor.
pub fn zlib_stored(data: &[u8]) -> Vec<u8> {
    let mut out = vec![0x78, 0x01];
    let blocks: Vec<&[u8]> = if data.is_empty() { vec![&[]] } else { data.chunks(65535).collect() };
    for (i, block) in blocks.iter().enumerate() {
        out.push((i + 1 == blocks.len()) as u8);
        let len = block.len() as u16;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(!len).to_le_bytes());
        out.extend_from_slice(block);
    }
    let (mut a, mut b) = (1u32, 0u32);
    for &byte in data {
        a = (a + byte as u32) % 65521;
        b = (b + a) % 65521;
    }
    out.extend_from_slice(&((b << 16) | a).to_be_bytes());
    out
}

/// A 16 × 16 1-bit checkerboard of 4-pixel squares, two bytes a row.
fn checker_bits() -> Vec<u8> {
    (0..16).flat_map(|y| if (y / 4) % 2 == 0 { [0xF0, 0xF0] } else { [0x0F, 0x0F] }).collect()
}

fn add_image(b: &mut PdfBuilder, image: Img) -> u32 {
    let head = "/Type /XObject /Subtype /Image";
    match image {
        Img::Rgb(w, h) => b.stream(
            &format!("{head} /Width {w} /Height {h} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode"),
            &zlib_stored(&rgb_data(w, h)),
        ),
        Img::Dct => b.stream(
            &format!(
                "{head} /Width {JPEG_SIDE} /Height {JPEG_SIDE} /ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode"
            ),
            JPEG,
        ),
        Img::SoftMasked => {
            let alpha: Vec<u8> = (0..16).flat_map(|_| (0..16).map(|x| if x < 8 { 128 } else { 255 })).collect();
            let smask = b.stream(
                &format!("{head} /Width 16 /Height 16 /ColorSpace /DeviceGray /BitsPerComponent 8"),
                &alpha,
            );
            b.stream(
                &format!("{head} /Width 16 /Height 16 /ColorSpace /DeviceRGB /BitsPerComponent 8 /SMask {smask} 0 R"),
                &rgb_data(16, 16),
            )
        }
        Img::Stencil => {
            b.stream(&format!("{head} /Width 16 /Height 16 /ImageMask true /BitsPerComponent 1"), &checker_bits())
        }
        Img::Bilevel => b.stream(
            &format!("{head} /Width 16 /Height 16 /ColorSpace /DeviceGray /BitsPerComponent 1"),
            &checker_bits(),
        ),
    }
}

/// A one-page 200 × 200 pt document of `f`; with `solid`, its footprint (see the module doc).
pub fn build(f: &Fixture, solid: bool) -> Vec<u8> {
    let fill = |s: &str| {
        let (im, tr) = if solid { ("0 g 0 0 1 1 re f", "3 Tr") } else { ("/Im Do", "0 Tr") };
        s.replace("{IM}", im).replace("{TR}", tr)
    };
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let font = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    let image = add_image(&mut b, f.image);
    let photo = add_image(&mut b, Img::Rgb(16, 16));
    let mut xobjects = format!("/Im {image} 0 R /Ph {photo} 0 R");
    if let Some(form) = f.form {
        let fm = b.stream(
            &format!(
                "/Type /XObject /Subtype /Form /BBox [0 0 200 200] /Matrix [1 0 0 1 0 0] /Resources << /XObject << /Im {image} 0 R >> >>"
            ),
            fill(form).as_bytes(),
        );
        xobjects += &format!(" /Fm {fm} 0 R");
    }
    let half = b.stream(
        "/Type /XObject /Subtype /Form /BBox [0 0 200 200] /Group << /S /Transparency /CS /DeviceGray >>",
        b"1 g 0 0 100 200 re f",
    );
    let content = b.stream("", fill(&format!("{TEXT}{}", f.content)).as_bytes());
    let page = b.add(format!(
        "<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 200 200] /Resources << /Font << /F1 {font} 0 R >> /XObject << {xobjects} >> /ExtGState << /Half << /SMask << /Type /Mask /S /Luminosity /G {half} 0 R >> >> >> >> /Contents {content} 0 R >>"
    ));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    b.finish(catalog, "")
}
