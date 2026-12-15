//! PDF bytes borrowed from Swift without a copy.

use std::sync::Arc;

/// The PDF's bytes, owned by Swift (a memory-mapped `NSData`), never copied. Rust reads the
/// address and length once, at open, and holds the object for as long as the document or any
/// of its workers lives. Called on the opening thread only; must not block or call the core.
#[uniffi::export(with_foreign)]
pub trait ByteSource: Send + Sync {
    /// The first byte's address; the bytes stay valid and unchanged while this object lives.
    fn address(&self) -> u64;
    fn length(&self) -> u64;
}

/// `ByteSource`'s bytes, borrowed for as long as this lives.
pub struct Borrowed {
    _source: Arc<dyn ByteSource>,
    ptr: *const u8,
    len: usize,
}

// SAFETY: the bytes are immutable and stay valid while `_source` lives (the trait's contract),
// and the source itself is Send + Sync.
unsafe impl Send for Borrowed {}
unsafe impl Sync for Borrowed {}

impl Borrowed {
    /// None for an empty source or a null address.
    pub fn new(source: Arc<dyn ByteSource>) -> Option<Self> {
        let (address, length) = (source.address(), source.length());
        let (Ok(address), Ok(len)) = (usize::try_from(address), usize::try_from(length)) else { return None };
        let ptr = address as *const u8;
        (!ptr.is_null() && len > 0 && len <= isize::MAX as usize).then_some(Self { _source: source, ptr, len })
    }
}

impl AsRef<[u8]> for Borrowed {
    fn as_ref(&self) -> &[u8] {
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }
}
