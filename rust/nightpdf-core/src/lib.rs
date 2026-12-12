//! C ABI over hayro for NightPdf (include/nightpdf_core.h). Every exported function catches
//! panics, so a malformed PDF can never unwind into Swift (which would abort the app).

mod annots;
mod bytes;
mod doc;
pub mod ffi;
mod log;
mod nav;
pub mod night;
mod render;
mod text;
mod worker;

pub use ffi::*;
