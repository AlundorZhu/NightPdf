//! Shared helpers: RAII wrappers over the C ABI, the way Swift uses it.
#![allow(dead_code)]

pub mod pdf;

use std::ffi::c_void;
use std::path::PathBuf;
use std::ptr;

use nightpdf_core::*;

pub fn assets() -> PathBuf {
    PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/../../TestAssets"))
}

pub fn sample() -> Vec<u8> {
    std::fs::read(assets().join("sample.pdf")).expect("TestAssets/sample.pdf")
}

pub fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(PathBuf::from(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures")).join(name)).expect(name)
}

unsafe extern "C" fn release_vec(owner: *mut c_void) {
    drop(unsafe { Box::from_raw(owner as *mut Vec<u8>) });
}

pub struct Doc(pub *mut npc_doc);
unsafe impl Send for Doc {}
unsafe impl Sync for Doc {}

impl Drop for Doc {
    fn drop(&mut self) {
        unsafe { npc_doc_free(self.0) };
    }
}

/// Opens `bytes` zero-copy; Rust releases the boxed Vec through the callback.
pub fn open(bytes: Vec<u8>) -> Result<Doc, i32> {
    let owner = Box::into_raw(Box::new(bytes));
    let (ptr, len) = unsafe { ((*owner).as_ptr(), (*owner).len()) };
    let mut err = 12345;
    let doc = unsafe { npc_doc_open(ptr, len, owner as *mut c_void, Some(release_vec), &mut err) };
    if doc.is_null() {
        assert_ne!(err, NPC_OK);
        Err(err)
    } else {
        assert_eq!(err, NPC_OK);
        Ok(Doc(doc))
    }
}

impl Doc {
    pub fn page_count(&self) -> u32 {
        unsafe { npc_doc_page_count(self.0) }
    }

    pub fn infos(&self) -> Vec<npc_page_info> {
        let n = self.page_count();
        let mut out = vec![npc_page_info::default(); n as usize];
        assert_eq!(unsafe { npc_doc_page_infos(self.0, 0, n, out.as_mut_ptr()) }, NPC_OK);
        out
    }

    pub fn links(&self, page: u32) -> Vec<Link> {
        let mut out = unsafe { std::mem::zeroed::<npc_links>() };
        assert_eq!(unsafe { npc_doc_links(self.0, page, &mut out) }, NPC_OK);
        let mut links = Vec::new();
        for i in 0..out.count as usize {
            let l = unsafe { *out.links.add(i) };
            let quads = (0..l.quad_count as usize).map(|k| unsafe { *out.quads.add(l.quad_first as usize + k) }).collect();
            let uri = string(out.strings, l.action.str_off, l.action.str_len);
            links.push(Link { link: l, quads, uri });
        }
        unsafe { npc_blob_free(out.blob) };
        links
    }

    pub fn outline(&self) -> Vec<(npc_outline_item, String)> {
        let mut out = unsafe { std::mem::zeroed::<npc_outline>() };
        assert_eq!(unsafe { npc_doc_outline(self.0, &mut out) }, NPC_OK);
        let items = (0..out.count as usize)
            .map(|i| {
                let it = unsafe { *out.items.add(i) };
                (it, string(out.strings, it.title_off, it.title_len))
            })
            .collect();
        unsafe { npc_blob_free(out.blob) };
        items
    }

    pub fn worker(&self) -> Worker {
        let mut err = 1;
        let w = unsafe { npc_worker_new(self.0, &mut err) };
        assert_eq!(err, NPC_OK);
        assert!(!w.is_null());
        Worker(w)
    }
}

fn string(strings: *const u8, off: u32, len: u32) -> String {
    if len == 0 {
        return String::new();
    }
    let bytes = unsafe { std::slice::from_raw_parts(strings.add(off as usize), len as usize) };
    String::from_utf8(bytes.to_vec()).unwrap()
}

#[derive(Debug)]
pub struct Link {
    pub link: npc_link,
    pub quads: Vec<npc_quad>,
    pub uri: String,
}

pub struct Worker(pub *mut npc_worker);

impl Drop for Worker {
    fn drop(&mut self) {
        unsafe { npc_worker_free(self.0) };
    }
}

impl Worker {
    pub fn render(&self, tile: npc_tile) -> (i32, Vec<u8>) {
        let mut buf = vec![7u8; tile.width as usize * tile.height as usize * 4];
        let rc = unsafe { npc_render(self.0, &tile, buf.as_mut_ptr(), buf.len()) };
        (rc, buf)
    }

    /// The whole page at `scale`, one tile.
    pub fn render_page(&self, doc: &Doc, page: u32, scale: f64, flags: u32) -> (u32, u32, Vec<u8>) {
        let info = doc.infos()[page as usize];
        let (w, h) = ((info.width * scale).ceil() as u32, (info.height * scale).ceil() as u32);
        let (rc, buf) = self.render(tile(page, flags, scale, 0.0, 0.0, w, h));
        assert_eq!(rc, NPC_OK);
        (w, h, buf)
    }

    pub fn text(&self, page: u32) -> Text {
        let mut err = 1;
        let t = unsafe { npc_text_extract(self.0, page, &mut err) };
        assert_eq!(err, NPC_OK, "text of page {page}");
        Text(t)
    }

    pub fn trim(&self) {
        unsafe { npc_worker_trim(self.0) };
    }
}

pub fn tile(page: u32, flags: u32, scale: f64, x: f64, y: f64, w: u32, h: u32) -> npc_tile {
    npc_tile { page, flags, scale, origin_x: x, origin_y: y, width: w, height: h }
}

pub struct Text(pub *mut npc_text);
unsafe impl Send for Text {}
unsafe impl Sync for Text {}

impl Drop for Text {
    fn drop(&mut self) {
        unsafe { npc_text_free(self.0) };
    }
}

impl Text {
    pub fn utf16(&self) -> Vec<u16> {
        let mut len = 0;
        let p = unsafe { npc_text_utf16(self.0, &mut len) };
        if len == 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(p, len as usize) }.to_vec()
    }

    pub fn string(&self) -> String {
        String::from_utf16(&self.utf16()).unwrap()
    }

    pub fn items(&self) -> Vec<npc_text_item> {
        let mut n = 0;
        let p = unsafe { npc_text_items(self.0, &mut n) };
        if n == 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(p, n as usize) }.to_vec()
    }

    pub fn lines(&self) -> Vec<npc_text_line> {
        let mut n = 0;
        let p = unsafe { npc_text_lines(self.0, &mut n) };
        if n == 0 {
            return Vec::new();
        }
        unsafe { std::slice::from_raw_parts(p, n as usize) }.to_vec()
    }

    pub fn hit(&self, x: f32, y: f32, nearest: bool) -> Result<u32, i32> {
        let mut off = u32::MAX;
        let rc = unsafe { npc_text_hit(self.0, x, y, if nearest { NPC_HIT_NEAREST } else { 0 }, &mut off) };
        if rc == NPC_OK { Ok(off) } else { Err(rc) }
    }

    pub fn word(&self, offset: u32) -> (u32, u32) {
        let (mut s, mut e) = (0, 0);
        unsafe { npc_text_word(self.0, offset, &mut s, &mut e) };
        (s, e)
    }

    pub fn line_range(&self, offset: u32) -> (u32, u32) {
        let (mut s, mut e) = (0, 0);
        unsafe { npc_text_line_range(self.0, offset, &mut s, &mut e) };
        (s, e)
    }

    pub fn rects(&self, start: u32, end: u32) -> Vec<npc_quad> {
        let n = unsafe { npc_text_rects(self.0, start, end, ptr::null_mut(), 0) };
        let mut out = vec![npc_quad::default(); n as usize];
        let m = unsafe { npc_text_rects(self.0, start, end, out.as_mut_ptr(), n) };
        assert_eq!(m, n);
        out
    }

    pub fn substring(&self, start: u32, end: u32) -> String {
        String::from_utf16(&self.utf16()[start as usize..end as usize]).unwrap()
    }
}

pub fn quad_bounds(q: &npc_quad) -> (f32, f32, f32, f32) {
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
