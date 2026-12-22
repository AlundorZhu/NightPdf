//! Plain data the modules hand each other: tile requests and the text's geometry. Internal: api.rs
//! turns it into the exported records.

/// Dark pages: the night transform over the whole tile.
pub const RENDER_NIGHT: u32 = 1;
pub const RENDER_NO_ANNOTATIONS: u32 = 2;
/// Glyphs grown to the weight of the Mac's font smoothing (`render::MAC_EMBOLDEN`).
pub const RENDER_EMBOLDEN: u32 = 4;

pub const ITEM_SYNTHETIC: u32 = 1;
pub const ITEM_NEWLINE: u32 = 2;
pub const ITEM_INVISIBLE: u32 = 4;

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RectF {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
}

/// bl, br, tr, tl.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct QuadF {
    pub x0: f32,
    pub y0: f32,
    pub x1: f32,
    pub y1: f32,
    pub x2: f32,
    pub y2: f32,
    pub x3: f32,
    pub y3: f32,
}

/// A tile in device pixels of the page laid out at `scale` pixels per display point, with
/// `RENDER_*` flags.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct TileRequest {
    pub page: usize,
    pub flags: u32,
    pub scale: f64,
    pub origin_x: f64,
    pub origin_y: f64,
    pub width: u32,
    pub height: u32,
}

/// One character of a page's text: its UTF-16 range, `ITEM_*` flags, line and quad.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct TextItem {
    pub utf16_start: u32,
    pub utf16_len: u16,
    pub flags: u16,
    pub line: u32,
    pub quad: QuadF,
}

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct TextLine {
    pub item_first: u32,
    pub item_count: u32,
    pub bounds: RectF,
}
