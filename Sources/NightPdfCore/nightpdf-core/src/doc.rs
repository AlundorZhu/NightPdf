//! An open document: the bytes, the current parse (swapped by trim) and what is computed at open.

use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, PoisonError, RwLock};

use hayro::hayro_syntax::object::ObjectIdentifier;
use hayro::hayro_syntax::page::Rotation;
use hayro::hayro_syntax::{LoadPdfError, Pdf, PdfData};

use crate::types::{ERR_INVALID_PDF, ERR_NO_PAGES, PageInfo};
use crate::nav::NameTarget;

/// Decoded page content a parse may hold before the document re-parses. hayro keeps every page's
/// decoded content stream for the life of its parse (about 31 KB for a page of text, megabytes
/// for a drawing), so without a limit the parse grows with every page read. A re-parse takes
/// ~1.3 ms for 1,500 pages of text; the workers rebuild their caches from the new one on their
/// next call.
pub const DECODED_BUDGET: usize = 8 << 20;

pub struct Document {
    bytes: PdfData,
    pdf: RwLock<Arc<Pdf>>,
    generation: AtomicU64,
    /// Decoded content held by the current parse (pages counted once each).
    decoded: Mutex<Decoded>,
    pub infos: Vec<PageInfo>,
    /// Page object → index; object ids are the same in every parse of the same bytes.
    pub page_by_obj: HashMap<ObjectIdentifier, u32>,
    /// The `/Names /Dests` tree, flattened on first use; values are resolved on lookup.
    pub names: OnceLock<HashMap<Vec<u8>, NameTarget>>,
}

fn parse(bytes: &PdfData) -> Result<Pdf, LoadPdfError> {
    Pdf::new(bytes.clone())
}

impl Document {
    pub fn open(bytes: PdfData) -> Result<Self, i32> {
        let data: &[u8] = bytes.as_ref();
        let tail = data.len().saturating_sub(1024);
        let eof = data[tail..].windows(5).rposition(|w| w == b"%%EOF").map(|i| tail + i).ok_or(ERR_INVALID_PDF)?;
        let xref = data[..eof]
            .windows(9)
            .rposition(|w| w == b"startxref")
            .and_then(|at| std::str::from_utf8(&data[at + 9..eof]).ok()?.trim().parse::<usize>().ok());
        if !matches!(xref, Some(offset) if offset > 0 && offset < data.len()) {
            return Err(ERR_INVALID_PDF);
        }
        let pdf = parse(&bytes).map_err(|_| ERR_INVALID_PDF)?;
        let pages = pdf.pages();
        if pages.is_empty() {
            return Err(ERR_NO_PAGES);
        }
        let infos = pages
            .iter()
            .map(|page| {
                let crop = page.intersected_crop_box();
                let (width, height) = page.render_dimensions();
                PageInfo {
                    crop_x0: crop.x0,
                    crop_y0: crop.y0,
                    crop_x1: crop.x1,
                    crop_y1: crop.y1,
                    width: width as f64,
                    height: height as f64,
                    transform: page.initial_transform(true).as_coeffs(),
                    rotation: match page.rotation() {
                        Rotation::None => 0,
                        Rotation::Horizontal => 90,
                        Rotation::Flipped => 180,
                        Rotation::FlippedHorizontal => 270,
                    },
                }
            })
            .collect();
        let mut page_by_obj = HashMap::with_capacity(pages.len());
        for (i, page) in pages.iter().enumerate() {
            if let Some(id) = page.raw().obj_id() {
                page_by_obj.entry(id).or_insert(i as u32);
            }
        }
        Ok(Self {
            bytes,
            pdf: RwLock::new(Arc::new(pdf)),
            generation: AtomicU64::new(0),
            decoded: Mutex::new(Decoded::default()),
            infos,
            page_by_obj,
            names: OnceLock::new(),
        })
    }

    pub fn page_count(&self) -> u32 {
        self.infos.len() as u32
    }

    pub fn pdf(&self) -> Arc<Pdf> {
        self.pdf.read().unwrap_or_else(PoisonError::into_inner).clone()
    }

    /// The current parse and its generation, read together.
    pub fn current(&self) -> (Arc<Pdf>, u64) {
        let pdf = self.pdf.read().unwrap_or_else(PoisonError::into_inner);
        (pdf.clone(), self.generation.load(Ordering::Acquire))
    }

    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    /// Re-parses from the same bytes, which drops the decoded page content the old parse holds
    /// once every worker has let go of it.
    pub fn trim(&self) {
        let Ok(fresh) = parse(&self.bytes) else { return };
        let mut pdf = self.pdf.write().unwrap_or_else(PoisonError::into_inner);
        *pdf = Arc::new(fresh);
        let generation = self.generation.fetch_add(1, Ordering::AcqRel) + 1;
        *self.decoded.lock().unwrap_or_else(PoisonError::into_inner) = Decoded { generation, ..Decoded::default() };
    }

    /// A worker read `page` (`bytes` of decoded content) from the parse of `generation`. Past
    /// `DECODED_BUDGET` the document re-parses.
    pub fn note_decoded(&self, generation: u64, page: u32, bytes: usize) {
        let over = {
            let mut decoded = self.decoded.lock().unwrap_or_else(PoisonError::into_inner);
            if decoded.generation != generation || !decoded.pages.insert(page) {
                return;
            }
            decoded.bytes += bytes;
            decoded.bytes > DECODED_BUDGET
        };
        if over {
            self.trim();
        }
    }

    /// Decoded content the current parse holds, in bytes (for tests).
    pub fn decoded_bytes(&self) -> usize {
        self.decoded.lock().unwrap_or_else(PoisonError::into_inner).bytes
    }
}

#[derive(Default)]
struct Decoded {
    generation: u64,
    bytes: usize,
    pages: HashSet<u32>,
}
