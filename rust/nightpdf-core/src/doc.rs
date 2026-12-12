//! An open document: the bytes, the current parse (swapped by trim) and what is computed at open.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock, PoisonError, RwLock};

use hayro::hayro_syntax::object::{Dict, Name, ObjectIdentifier};
use hayro::hayro_syntax::page::Rotation;
use hayro::hayro_syntax::{DecryptionError, LoadPdfError, Pdf, PdfData};

use crate::bytes::SwiftBytes;
use crate::ffi::{
    NPC_DOC_ENCRYPTED, NPC_DOC_NO_COPY, NPC_DOC_NO_PRINT, NPC_ERR_INVALID_PDF, NPC_ERR_NO_PAGES, NPC_ERR_PASSWORD,
    npc_page_info,
};
use crate::nav::NameTarget;

pub struct Document {
    bytes: Arc<SwiftBytes>,
    pdf: RwLock<Arc<Pdf>>,
    generation: AtomicU64,
    pub infos: Vec<npc_page_info>,
    /// Page object → index; object ids are the same in every parse of the same bytes.
    pub page_by_obj: HashMap<ObjectIdentifier, u32>,
    /// The `/Names /Dests` tree, flattened on first use; values are resolved on lookup.
    pub names: OnceLock<HashMap<Vec<u8>, NameTarget>>,
    pub flags: u32,
}

fn parse(bytes: &Arc<SwiftBytes>) -> Result<Pdf, LoadPdfError> {
    Pdf::new(PdfData::from(bytes.clone()))
}

impl Document {
    pub fn open(bytes: Arc<SwiftBytes>) -> Result<Self, i32> {
        let pdf = parse(&bytes).map_err(|e| match e {
            LoadPdfError::Decryption(DecryptionError::PasswordProtected) => NPC_ERR_PASSWORD,
            _ => NPC_ERR_INVALID_PDF,
        })?;
        let pages = pdf.pages();
        if pages.is_empty() {
            return Err(NPC_ERR_NO_PAGES);
        }
        let mut infos = Vec::with_capacity(pages.len());
        let mut page_by_obj = HashMap::with_capacity(pages.len());
        for (i, page) in pages.iter().enumerate() {
            infos.push(page_info(page));
            if let Some(id) = page.raw().obj_id() {
                page_by_obj.entry(id).or_insert(i as u32);
            }
        }
        let flags = permission_flags(&pdf, bytes.as_ref().as_ref());
        Ok(Self {
            bytes,
            pdf: RwLock::new(Arc::new(pdf)),
            generation: AtomicU64::new(0),
            infos,
            page_by_obj,
            names: OnceLock::new(),
            flags,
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
        self.generation.fetch_add(1, Ordering::AcqRel);
    }
}

fn page_info(page: &hayro::hayro_syntax::page::Page<'_>) -> npc_page_info {
    let crop = page.intersected_crop_box();
    let (width, height) = page.render_dimensions();
    npc_page_info {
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
        reserved: 0,
    }
}

/// hayro has no permissions API. An encrypted file names `/Encrypt` in a trailer or xref-stream
/// dictionary, which is never encrypted or compressed, so a byte search rules out almost every
/// file cheaply; only then are the objects scanned for the standard security handler's dict.
fn permission_flags(pdf: &Pdf, bytes: &[u8]) -> u32 {
    if memchr::memmem::find(bytes, b"/Encrypt").is_none() {
        return 0;
    }
    for object in pdf.objects() {
        let Some(dict) = object.into_dict() else { continue };
        if !is_standard_security_handler(&dict) {
            continue;
        }
        let p = dict.get::<i64>(b"P").unwrap_or(-1) as i32 as u32;
        let mut flags = NPC_DOC_ENCRYPTED;
        if p & (1 << 4) == 0 {
            flags |= NPC_DOC_NO_COPY;
        }
        if p & (1 << 2) == 0 {
            flags |= NPC_DOC_NO_PRINT;
        }
        return flags;
    }
    0
}

fn is_standard_security_handler(dict: &Dict<'_>) -> bool {
    dict.get::<Name<'_>>(b"Filter").as_deref() == Some(b"Standard".as_slice())
        && dict.contains_key(b"O")
        && dict.contains_key(b"U")
}
