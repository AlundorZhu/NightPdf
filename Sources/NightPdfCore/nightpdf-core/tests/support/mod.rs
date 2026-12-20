//! Shared helpers: documents opened through the API, their internal results (nightpdf_core::testing)
//! and workers on the calling thread, which render with any `RENDER_*` flags.
#![allow(dead_code, unused_imports)]

pub mod images;
pub mod pdf;

use std::cell::RefCell;
use std::path::PathBuf;
use std::sync::Arc;

use nightpdf_core::api::{self, ByteSource, CoreError, PageText};
use nightpdf_core::testing;
pub use nightpdf_core::testing::{
    ACTION_GOTO, ACTION_NAMED, ACTION_NONE, ACTION_OTHER, ACTION_URI, DEST_HAS_LEFT, DEST_HAS_TOP, ERR_ARGUMENT,
    ERR_PAGE_RANGE, FIT_B, FIT_BH, FIT_BV, FIT_FIT, FIT_H, FIT_R, FIT_V,
    FIT_XYZ, ITEM_INVISIBLE, ITEM_NEWLINE, ITEM_SYNTHETIC, NAMED_FIRST, NAMED_LAST, NAMED_NEXT, NAMED_PREV, OK,
    PageInfo, QuadF, RENDER_EMBOLDEN, RENDER_NIGHT, RENDER_NO_ANNOTATIONS, RawAction, RawDest, RawLink,
    RawOutlineItem, RectF, TextItem, TextLine, TileRequest,
};

pub fn assets() -> PathBuf {
    PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Tests/Assets"))
}

pub fn fetched(name: &str) -> Vec<u8> {
    let path = assets().join(format!("{name}.pdf"));
    std::fs::read(&path).unwrap_or_else(|_| panic!("{}: run scripts/fetch-test-pdfs.sh", path.display()))
}

pub fn documents() -> Vec<(String, Vec<u8>)> {
    let sums = std::fs::read_to_string(assets().join("SHA256SUMS")).expect("Tests/Assets/SHA256SUMS");
    sums.lines()
        .map(|line| line.rsplit(' ').next().unwrap().trim_end_matches(".pdf"))
        .map(|name| (name.to_string(), fetched(name)))
        .collect()
}

/// Bytes owned outside Rust, as Swift's mapped `Data` is.
struct Bytes(Vec<u8>);

impl ByteSource for Bytes {
    fn address(&self) -> u64 {
        self.0.as_ptr() as u64
    }

    fn length(&self) -> u64 {
        self.0.len() as u64
    }
}

/// A document opened through the API.
pub struct Doc(pub Arc<api::Document>);

/// Opens `bytes` zero-copy, as the app does.
pub fn open(bytes: Vec<u8>) -> Result<Doc, CoreError> {
    api::Document::open(Arc::new(Bytes(bytes))).map(Doc)
}

impl Doc {
    pub fn page_count(&self) -> u32 {
        self.0.page_count()
    }

    pub fn infos(&self) -> Vec<PageInfo> {
        testing::page_infos(&self.0)
    }

    /// The page's links before conversion, each with its quads and URI.
    pub fn links(&self, page: u32) -> Vec<Link> {
        let (links, quads, strings) = testing::links(&self.0, page);
        links
            .into_iter()
            .map(|link| {
                let first = link.quad_first as usize;
                let quads = quads[first..first + link.quad_count as usize].to_vec();
                let uri = string(&strings, link.action.str_off, link.action.str_len);
                Link { link, quads, uri }
            })
            .collect()
    }

    /// The outline before conversion: entries in pre-order with their titles.
    pub fn outline(&self) -> Vec<(RawOutlineItem, String)> {
        let (items, strings) = testing::outline(&self.0);
        items.into_iter().map(|item| (item, string(&strings, item.title_off, item.title_len))).collect()
    }

    /// A worker of this document on the calling thread.
    pub fn worker(&self) -> Worker {
        Worker(RefCell::new(testing::Worker::new(&self.0)))
    }
}

pub fn string(strings: &[u8], off: u32, len: u32) -> String {
    String::from_utf8(strings[off as usize..(off + len) as usize].to_vec()).unwrap()
}

#[derive(Debug)]
pub struct Link {
    pub link: RawLink,
    pub quads: Vec<QuadF>,
    pub uri: String,
}

pub struct Worker(pub RefCell<testing::Worker>);

impl Worker {
    /// The status code and the pixels; a caught panic fails the test.
    pub fn render(&self, tile: TileRequest) -> (i32, Vec<u8>) {
        let mut buf = vec![7u8; tile.width as usize * tile.height as usize * 4];
        let rc = self.0.borrow_mut().render(&tile, &mut buf).expect("render panicked");
        (rc, buf)
    }

    /// The whole page at `scale`, one tile.
    pub fn render_page(&self, doc: &Doc, page: u32, scale: f64, flags: u32) -> (u32, u32, Vec<u8>) {
        let info = doc.infos()[page as usize];
        let (w, h) = ((info.width * scale).ceil() as u32, (info.height * scale).ceil() as u32);
        let (rc, buf) = self.render(tile(page, flags, scale, 0.0, 0.0, w, h));
        assert_eq!(rc, OK);
        (w, h, buf)
    }

    pub fn text(&self, page: u32) -> Text {
        let text = self.0.borrow_mut().text(page).expect("text extraction panicked");
        Text(text.unwrap_or_else(|| panic!("text of page {page}")))
    }

    pub fn trim(&self) {
        self.0.borrow_mut().trim();
    }

    pub fn glyph_cache_bytes(&self) -> usize {
        self.0.borrow().glyph_cache_bytes()
    }
}

pub fn tile(page: u32, flags: u32, scale: f64, x: f64, y: f64, w: u32, h: u32) -> TileRequest {
    TileRequest { page, flags, scale, origin_x: x, origin_y: y, width: w, height: h }
}

/// A page's text, queried through the API (`hit`, `word`, `line`, `quads`) as Swift does, with
/// its internal units, items and lines.
pub struct Text(pub Arc<PageText>);

impl Text {
    pub fn utf16(&self) -> Vec<u16> {
        testing::utf16(&self.0)
    }

    pub fn string(&self) -> String {
        self.0.string()
    }

    pub fn items(&self) -> Vec<TextItem> {
        testing::items(&self.0)
    }

    pub fn lines(&self) -> Vec<TextLine> {
        testing::lines(&self.0)
    }

    /// The caret offset at a point; `Err` when there is none.
    pub fn hit(&self, x: f32, y: f32, nearest: bool) -> Result<u32, ()> {
        self.0.hit(x as f64, y as f64, nearest).ok_or(())
    }

    pub fn word(&self, offset: u32) -> (u32, u32) {
        let r = self.0.word(offset);
        (r.start, r.end)
    }

    pub fn line_range(&self, offset: u32) -> (u32, u32) {
        let r = self.0.line(offset);
        (r.start, r.end)
    }

    /// One quad per line of the range; the API's `f64` quads are the internal `f32` ones.
    pub fn rects(&self, start: u32, end: u32) -> Vec<QuadF> {
        let f = |v: f64| v as f32;
        let quads = self.0.quads(start, end);
        quads
            .iter()
            .map(|q| QuadF { x0: f(q.x0), y0: f(q.y0), x1: f(q.x1), y1: f(q.y1), x2: f(q.x2), y2: f(q.y2), x3: f(q.x3), y3: f(q.y3) })
            .collect()
    }

    pub fn substring(&self, start: u32, end: u32) -> String {
        String::from_utf16(&self.utf16()[start as usize..end as usize]).unwrap()
    }
}

pub fn quad_bounds(q: &QuadF) -> (f32, f32, f32, f32) {
    (
        q.x0.min(q.x1).min(q.x2).min(q.x3),
        q.y0.min(q.y1).min(q.y2).min(q.y3),
        q.x0.max(q.x1).max(q.x2).max(q.x3),
        q.y0.max(q.y1).max(q.y2).max(q.y3),
    )
}

/// A seeded xorshift, so tests are deterministic without a rand crate.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }

    pub fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}
