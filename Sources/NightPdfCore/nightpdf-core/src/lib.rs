//! hayro for NightPdf. `api` is the Swift-facing API, exported with UniFFI; `pool` runs it.
//! Every export catches panics, so a malformed PDF can never unwind into Swift (which would
//! abort the app).

mod annots;
pub mod api;
mod bytes;
mod doc;
mod geometry;
mod log;
mod nav;
pub mod night;
mod pool;
mod render;
mod results;
mod search;
mod selection;
#[doc(hidden)]
pub mod testing;
mod text;
mod types;
mod viewport;
mod worker;

uniffi::setup_scaffolding!();
