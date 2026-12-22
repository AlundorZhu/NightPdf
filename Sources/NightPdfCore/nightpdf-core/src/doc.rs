//! An open document: the bytes, the current parse (swapped by trim) and what is computed at open.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, OnceLock};

use hayro::hayro_syntax::object::ObjectIdentifier;
use hayro::hayro_syntax::page::Rotation;
use hayro::hayro_syntax::{Pdf, PdfData};
use parking_lot::Mutex;

use crate::api::{CoreError, PageBox, Rect, Transform};
use crate::nav::NameTarget;

/// Decoded page content a parse may hold before the document re-parses. hayro keeps every page's
/// decoded content stream for the life of its parse (about 31 KB for a page of text, megabytes
/// for a drawing), so without a limit the parse grows with every page read. A re-parse takes
/// ~1.3 ms for 1,500 pages of text; the workers rebuild their caches from the new one on their
/// next call.
pub const DECODED_BUDGET: usize = 8 << 20;

pub struct Document {
    bytes: PdfData,
    parse: Mutex<Parse>,
    pub pages: Vec<PageBox>,
    /// Page object → index; object ids are the same in every parse of the same bytes.
    pub page_by_obj: HashMap<ObjectIdentifier, u32>,
    /// The `/Names /Dests` tree, flattened on first use; values are resolved on lookup.
    pub names: OnceLock<HashMap<Vec<u8>, NameTarget>>,
}

/// The current parse, and the decoded content it holds (pages counted once each).
struct Parse {
    pdf: Arc<Pdf>,
    pages_read: HashSet<u32>,
    decoded_bytes: usize,
}

impl Parse {
    fn new(bytes: &PdfData) -> Result<Self, CoreError> {
        let pdf = Arc::new(Pdf::new(bytes.clone()).map_err(|_| CoreError::Invalid)?);
        Ok(Self { pdf, pages_read: HashSet::new(), decoded_bytes: 0 })
    }
}

impl Document {
    pub fn open(bytes: PdfData) -> Result<Self, CoreError> {
        let data: &[u8] = bytes.as_ref();
        let tail = data.len().saturating_sub(1024);
        let eof = data[tail..].windows(5).rposition(|w| w == b"%%EOF").map(|i| tail + i).ok_or(CoreError::Invalid)?;
        let xref = data[..eof]
            .windows(9)
            .rposition(|w| w == b"startxref")
            .and_then(|at| std::str::from_utf8(&data[at + 9..eof]).ok()?.trim().parse::<usize>().ok());
        if !matches!(xref, Some(offset) if offset > 0 && offset < data.len()) {
            return Err(CoreError::Invalid);
        }
        let parse = Parse::new(&bytes)?;
        let pages = parse.pdf.pages();
        if pages.is_empty() {
            return Err(CoreError::NoPages);
        }
        let boxes = pages
            .iter()
            .map(|page| {
                let crop = page.intersected_crop_box();
                let (width, height) = page.render_dimensions();
                let [a, b, c, d, tx, ty] = page.initial_transform(true).as_coeffs();
                PageBox {
                    crop: Rect { x0: crop.x0, y0: crop.y0, x1: crop.x1, y1: crop.y1 },
                    rotation: match page.rotation() {
                        Rotation::None => 0,
                        Rotation::Horizontal => 90,
                        Rotation::Flipped => 180,
                        Rotation::FlippedHorizontal => 270,
                    },
                    width: width as f64,
                    height: height as f64,
                    to_display: Transform { a, b, c, d, tx, ty },
                }
            })
            .collect();
        let mut page_by_obj = HashMap::with_capacity(pages.len());
        for (i, page) in pages.iter().enumerate() {
            if let Some(id) = page.raw().obj_id() {
                page_by_obj.entry(id).or_insert(i as u32);
            }
        }
        Ok(Self { bytes, parse: Mutex::new(parse), pages: boxes, page_by_obj, names: OnceLock::new() })
    }

    pub fn page_count(&self) -> u32 {
        self.pages.len() as u32
    }

    pub fn pdf(&self) -> Arc<Pdf> {
        self.parse.lock().pdf.clone()
    }

    /// Re-parses from the same bytes, which drops the decoded page content the old parse holds
    /// once every worker has let go of it.
    pub fn trim(&self) {
        if let Ok(fresh) = Parse::new(&self.bytes) {
            *self.parse.lock() = fresh;
        }
    }

    /// A worker read `page` (`bytes` of decoded content) from `pdf`. Past `DECODED_BUDGET` the
    /// document re-parses.
    pub fn note_decoded(&self, pdf: &Arc<Pdf>, page: u32, bytes: usize) {
        let mut parse = self.parse.lock();
        if !Arc::ptr_eq(&parse.pdf, pdf) || !parse.pages_read.insert(page) {
            return;
        }
        parse.decoded_bytes += bytes;
        let over = parse.decoded_bytes > DECODED_BUDGET;
        drop(parse);
        if over {
            self.trim();
        }
    }

    /// Decoded content the current parse holds, in bytes (for tests).
    pub fn decoded_bytes(&self) -> usize {
        self.parse.lock().decoded_bytes
    }
}
