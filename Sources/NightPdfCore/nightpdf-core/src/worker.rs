//! A per-thread worker: hayro's caches are `Rc`-based and borrow the `Pdf`, so each thread
//! keeps its own, tied to an `Arc` of the parse they were built from.

use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::Arc;

use hayro::RenderCache;
use hayro::hayro_interpret::InterpreterCache;
use hayro::hayro_syntax::Pdf;
use hayro::vello_cpu::{RenderContext, Resources};
use self_cell::self_cell;

use crate::doc::Document;
use crate::render;
use crate::text::{self, TextPage};

pub struct Caches<'a> {
    pub render: RenderCache<'a>,
    /// `RenderCache`'s own interpreter cache is crate-private, so text extraction keeps one.
    pub text: InterpreterCache<'a>,
}

self_cell!(
    pub struct WorkerCell {
        owner: Arc<Pdf>,
        #[not_covariant]
        dependent: Caches,
    }
);

/// Distinct render scales a cell may see before it is rebuilt: hayro's glyph, outline and
/// hinting caches keep every scale they were used at and cannot be cleared.
const MAX_SCALES: usize = 4;
/// Glyph bitmaps and outlines a cell may hold before it is rebuilt. hayro caches glyphs of up to
/// 128 px at four subpixel phases, as RGBA: body text at 2–3 px/pt takes about 0.5 MB a page, a
/// page of 128 px glyphs (or of CJK) can take tens of MB at one scale. There is one cell per
/// executor thread per document, so this bounds the glyph memory of all of them.
pub const GLYPH_BUDGET: usize = 4 << 20;
/// Renders or extractions a cell may serve before it is rebuilt.
const MAX_USES: u32 = 4096;

pub struct Worker {
    pub doc: Arc<Document>,
    cell: Option<WorkerCell>,
    generation: u64,
    ctx: RenderContext,
    resources: Resources,
    scales: Vec<u64>,
    uses: u32,
}

impl Worker {
    pub fn new(doc: Arc<Document>) -> Self {
        Self {
            doc,
            cell: None,
            generation: 0,
            ctx: RenderContext::new(1, 1),
            resources: Resources::default(),
            scales: Vec::with_capacity(MAX_SCALES),
            uses: 0,
        }
    }

    /// Gives back everything the worker holds: the cell (caches and its `Pdf`) and vello's render
    /// buffers, which keep the capacity of the largest tile drawn. The next call rebuilds them.
    pub fn trim(&mut self) {
        self.drop_cell();
        self.ctx = RenderContext::new(1, 1);
        self.resources = Resources::default();
    }

    /// After a caught panic: vello's state may be half-built, so start over.
    pub fn reset_after_panic(&mut self) {
        self.trim();
    }

    /// Runs `body`; a panic in it resets the worker and comes back as `Err` with its message.
    pub fn guarded<T>(&mut self, body: impl FnOnce(&mut Self) -> T) -> Result<T, String> {
        catch_unwind(AssertUnwindSafe(|| body(self))).map_err(|panic| {
            let _ = catch_unwind(AssertUnwindSafe(|| self.reset_after_panic()));
            panic_message(panic.as_ref())
        })
    }

    /// The page's text; its decoded content counts towards the document's `DECODED_BUDGET`.
    /// None when `page` is out of range.
    pub fn text(&mut self, page: u32) -> Option<TextPage> {
        let (cell, _, _) = self.prepare(None);
        let (text, decoded) = cell.with_dependent(|pdf, caches| {
            pdf.pages().get(page as usize).map(|p| (text::extract_page(p, &caches.text), render::decoded_len(p)))
        })?;
        self.note_decoded(page, decoded);
        Some(text)
    }

    /// The page's decoded content is now held by the parse this worker renders from.
    pub fn note_decoded(&self, page: u32, bytes: usize) {
        self.doc.note_decoded(self.generation, page, bytes);
    }

    fn drop_cell(&mut self) {
        self.cell = None;
        self.scales.clear();
        self.uses = 0;
    }

    pub fn glyph_cache_bytes(&self) -> usize {
        self.cell.as_ref().map_or(0, |cell| cell.with_dependent(|_, caches| caches.render.glyph_cache_bytes()))
    }

    /// Rebuilds the cell when the document was trimmed, on a new scale past `MAX_SCALES`, once
    /// its glyphs pass `GLYPH_BUDGET`, or after `MAX_USES` calls; then returns it with the
    /// reusable render state.
    pub fn prepare(&mut self, scale: Option<f64>) -> (&WorkerCell, &mut RenderContext, &mut Resources) {
        let new_scale = scale.map(f64::to_bits).filter(|bits| !self.scales.contains(bits));
        if (self.cell.is_some() && self.doc.generation() != self.generation)
            || self.uses >= MAX_USES
            || (new_scale.is_some() && self.scales.len() == MAX_SCALES)
            || self.glyph_cache_bytes() > GLYPH_BUDGET
        {
            self.drop_cell();
        }
        if let Some(bits) = new_scale {
            self.scales.push(bits);
        }
        self.uses += 1;
        if self.cell.is_none() {
            let (pdf, generation) = self.doc.current();
            self.generation = generation;
            self.cell = Some(WorkerCell::new(pdf, |_| Caches { render: RenderCache::new(), text: InterpreterCache::new() }));
        }
        (self.cell.as_ref().unwrap(), &mut self.ctx, &mut self.resources)
    }
}

/// What a caught panic says, for the log and the error.
pub fn panic_message(panic: &(dyn std::any::Any + Send)) -> String {
    if let Some(s) = panic.downcast_ref::<&str>() {
        (*s).to_owned()
    } else if let Some(s) = panic.downcast_ref::<String>() {
        s.clone()
    } else {
        "panic".to_owned()
    }
}
