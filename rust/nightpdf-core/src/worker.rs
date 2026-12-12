//! A per-thread worker: hayro's caches are `Rc`-based and borrow the `Pdf`, so each thread
//! keeps its own, tied to an `Arc` of the parse they were built from.

use std::sync::Arc;
use std::thread::{self, ThreadId};

use hayro::RenderCache;
use hayro::hayro_interpret::InterpreterCache;
use hayro::hayro_syntax::Pdf;
use hayro::vello_cpu::{RenderContext, Resources};
use self_cell::self_cell;

use crate::doc::Document;
use crate::ffi::NPC_ERR_WRONG_THREAD;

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

/// Distinct render scales a cell may see before it is rebuilt (the glyph cache keeps every
/// scale's rasterised glyphs and cannot be cleared). Near 16× each scale costs ~10 MB: 4 keeps
/// a worker under ~60 MB in tests/cache.rs, where 6 peaked at 77–84 MB.
const MAX_SCALES: usize = 4;
/// Renders or extractions a cell may serve before it is rebuilt.
const MAX_USES: u32 = 4096;

pub struct Worker {
    pub doc: Arc<Document>,
    cell: Option<WorkerCell>,
    generation: u64,
    thread: ThreadId,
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
            thread: thread::current().id(),
            ctx: RenderContext::new(1, 1),
            resources: Resources::default(),
            scales: Vec::with_capacity(MAX_SCALES),
            uses: 0,
        }
    }

    pub fn on_own_thread(&self) -> bool {
        thread::current().id() == self.thread
    }

    pub fn check_thread(&self) -> Result<(), i32> {
        if self.on_own_thread() { Ok(()) } else { Err(NPC_ERR_WRONG_THREAD) }
    }

    /// Drops the cell (caches and its `Pdf`); the next call rebuilds it from the current parse.
    pub fn trim(&mut self) {
        self.cell = None;
        self.scales.clear();
        self.uses = 0;
    }

    /// After a caught panic: vello's state may be half-built, so start over.
    pub fn reset_after_panic(&mut self) {
        self.trim();
        self.ctx = RenderContext::new(1, 1);
        self.resources = Resources::default();
    }

    /// Rebuilds the cell when the document was trimmed, on a new scale past `MAX_SCALES`, or
    /// after `MAX_USES` calls; then returns it with the reusable render state.
    pub fn prepare(&mut self, scale: Option<f64>) -> (&WorkerCell, &mut RenderContext, &mut Resources) {
        let new_scale = scale.map(f64::to_bits).filter(|bits| !self.scales.contains(bits));
        if (self.cell.is_some() && self.doc.generation() != self.generation)
            || self.uses >= MAX_USES
            || (new_scale.is_some() && self.scales.len() == MAX_SCALES)
        {
            self.trim();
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
