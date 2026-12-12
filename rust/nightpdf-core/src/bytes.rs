//! PDF bytes borrowed from Swift without a copy.

use std::ffi::c_void;

pub type ReleaseFn = unsafe extern "C" fn(owner: *mut c_void);

/// `ptr[0..len)` stays valid until `release(owner)`, which runs exactly once, on drop.
pub struct SwiftBytes {
    ptr: *const u8,
    len: usize,
    owner: *mut c_void,
    release: Option<ReleaseFn>,
}

// The bytes are immutable while borrowed and the owner may be released from any thread
// (the header says so), so sharing across threads is fine.
unsafe impl Send for SwiftBytes {}
unsafe impl Sync for SwiftBytes {}

impl SwiftBytes {
    /// # Safety
    /// `ptr` must be readable for `len` bytes until `release(owner)` is called (or forever when
    /// `release` is `None`).
    pub unsafe fn new(ptr: *const u8, len: usize, owner: *mut c_void, release: Option<ReleaseFn>) -> Self {
        Self { ptr, len, owner, release }
    }
}

impl AsRef<[u8]> for SwiftBytes {
    fn as_ref(&self) -> &[u8] {
        if self.ptr.is_null() || self.len == 0 {
            return &[];
        }
        unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
    }
}

impl Drop for SwiftBytes {
    fn drop(&mut self) {
        if let Some(release) = self.release.take() {
            unsafe { release(self.owner) };
        }
    }
}
