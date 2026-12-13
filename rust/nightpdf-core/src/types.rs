//! Plain data the modules hand each other: page infos, destinations and actions, link and text
//! geometry, tile requests, and the status codes of opening and rendering. Internal: api.rs turns
//! them into the exported records and `CoreError`.

pub const OK: i32 = 0;
pub const ERR_ARGUMENT: i32 = -1;
pub const ERR_INVALID_PDF: i32 = -2;
pub const ERR_PASSWORD: i32 = -3;
pub const ERR_NO_PAGES: i32 = -4;
pub const ERR_PAGE_RANGE: i32 = -5;

pub const DOC_ENCRYPTED: u32 = 1;
pub const DOC_NO_COPY: u32 = 2;
pub const DOC_NO_PRINT: u32 = 4;

pub const FIT_XYZ: u8 = 0;
pub const FIT_FIT: u8 = 1;
pub const FIT_H: u8 = 2;
pub const FIT_V: u8 = 3;
pub const FIT_R: u8 = 4;
pub const FIT_B: u8 = 5;
pub const FIT_BH: u8 = 6;
pub const FIT_BV: u8 = 7;
pub const DEST_HAS_LEFT: u32 = 1;
pub const DEST_HAS_TOP: u32 = 2;

pub const ACTION_NONE: u8 = 0;
pub const ACTION_GOTO: u8 = 1;
pub const ACTION_URI: u8 = 2;
pub const ACTION_NAMED: u8 = 3;
pub const ACTION_OTHER: u8 = 4;
pub const NAMED_NEXT: u8 = 1;
pub const NAMED_PREV: u8 = 2;
pub const NAMED_FIRST: u8 = 3;
pub const NAMED_LAST: u8 = 4;

/// Dark pages: the night transform over the whole tile.
pub const RENDER_NIGHT: u32 = 1;
pub const RENDER_NO_ANNOTATIONS: u32 = 2;
/// Glyphs grown to the weight of the Mac's font smoothing (`render::MAC_EMBOLDEN`).
pub const RENDER_EMBOLDEN: u32 = 4;
/// Annotations as printed (the Print flag), not as shown on screen.
pub const RENDER_PRINT: u32 = 8;

pub const ITEM_SYNTHETIC: u32 = 1;
pub const ITEM_NEWLINE: u32 = 2;
pub const ITEM_INVISIBLE: u32 = 4;

/// A page's crop box (intersected with its media box), display size, display transform (user
/// space to a top-left origin, rotation applied) and `/Rotate` in degrees.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct PageInfo {
    pub crop_x0: f64,
    pub crop_y0: f64,
    pub crop_x1: f64,
    pub crop_y1: f64,
    pub width: f64,
    pub height: f64,
    pub transform: [f64; 6],
    pub rotation: i32,
}

/// A resolved destination; `page` is -1 when there is none. `left` and `top` count only with
/// their `DEST_HAS_*` flag.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RawDest {
    pub page: i32,
    pub fit: u8,
    pub flags: u8,
    pub left: f32,
    pub top: f32,
}

/// An `ACTION_*` kind; a URI is `str_off..str_off + str_len` of its result's string table.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RawAction {
    pub kind: u8,
    pub named: u8,
    pub dest: RawDest,
    pub str_off: u32,
    pub str_len: u32,
}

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

/// A link annotation; its `/QuadPoints` are `quad_first..quad_first + quad_count` of its
/// result's quads.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RawLink {
    pub rect: RectF,
    pub quad_first: u32,
    pub quad_count: u32,
    pub action: RawAction,
}

/// One outline entry of the pre-order list; its title is `title_off..title_off + title_len` of
/// the result's string table.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct RawOutlineItem {
    pub depth: u32,
    pub title_off: u32,
    pub title_len: u32,
    pub has_title: u8,
    pub is_open: u8,
    pub action: RawAction,
}

/// A tile in device pixels of the page laid out at `scale` pixels per display point, with
/// `RENDER_*` flags.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct TileRequest {
    pub page: u32,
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
