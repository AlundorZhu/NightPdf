//! Helpers for the UniFFI API tests: a `ByteSource` the way Swift gives one, and a minimal
//! executor for the async exports.
#![allow(dead_code)]

use std::future::Future;
use std::pin::pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll, Wake, Waker};
use std::thread::{self, Thread};
use std::time::{Duration, Instant};

use nightpdf_core::api::{ByteSource, CoreError, Document, Output, Tile};

/// Bytes owned outside Rust, with a flag that says when Rust let go of them.
pub struct Bytes {
    data: Vec<u8>,
    pub released: Arc<AtomicBool>,
}

impl ByteSource for Bytes {
    fn address(&self) -> u64 {
        self.data.as_ptr() as u64
    }

    fn length(&self) -> u64 {
        self.data.len() as u64
    }
}

impl Drop for Bytes {
    fn drop(&mut self) {
        self.released.store(true, Ordering::SeqCst);
    }
}

pub fn open(data: Vec<u8>) -> Result<Arc<Document>, CoreError> {
    open_tracked(data).0
}

/// Opens `data`, and the flag that turns true once Rust released the bytes.
pub fn open_tracked(data: Vec<u8>) -> (Result<Arc<Document>, CoreError>, Arc<AtomicBool>) {
    let released = Arc::new(AtomicBool::new(false));
    let source = Arc::new(Bytes { data, released: released.clone() });
    (Document::open(source), released)
}

/// Waits up to `limit` for `condition`; the time it took, or None.
pub fn within(limit: Duration, condition: impl Fn() -> bool) -> Option<Duration> {
    let start = Instant::now();
    loop {
        if condition() {
            return Some(start.elapsed());
        }
        if start.elapsed() > limit {
            return None;
        }
        thread::sleep(Duration::from_millis(1));
    }
}

struct Unpark(Thread);

impl Wake for Unpark {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

/// Runs a future to completion on this thread.
pub fn block_on<F: Future>(future: F) -> F::Output {
    let waker = Waker::from(Arc::new(Unpark(thread::current())));
    let mut cx = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        if let Poll::Ready(value) = future.as_mut().poll(&mut cx) {
            return value;
        }
        thread::park();
    }
}

/// Polls a future once: its value if it is ready now.
pub fn ready_now<F: Future + Unpin>(future: &mut F) -> Option<F::Output> {
    let waker = Waker::noop();
    let mut cx = Context::from_waker(waker);
    match std::pin::Pin::new(future).poll(&mut cx) {
        Poll::Ready(value) => Some(value),
        Poll::Pending => None,
    }
}

pub fn sample() -> Vec<u8> {
    std::fs::read(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../Tests/Assets/sample.pdf")).expect("Tests/Assets/sample.pdf")
}

pub fn fixture(name: &str) -> Vec<u8> {
    std::fs::read(format!("{}/tests/fixtures/{name}", env!("CARGO_MANIFEST_DIR"))).expect(name)
}

pub fn tile(page: u32, scale: f64, x: f64, y: f64, width: u32, height: u32) -> Tile {
    Tile { page, scale, origin_x: x, origin_y: y, width, height, night: false, output: Output::Screen }
}

/// Renders the tile into a fresh buffer.
pub fn render(document: &Arc<Document>, tile: Tile) -> Result<Vec<u8>, CoreError> {
    let mut pixels = vec![7u8; tile.width as usize * tile.height as usize * 4];
    nightpdf_core::api::render_tile(document.clone(), tile, &mut pixels).map(|()| pixels)
}

/// Collects values from other threads.
pub struct Log<T>(pub Mutex<Vec<T>>);

impl<T: Clone> Log<T> {
    pub fn new() -> Arc<Self> {
        Arc::new(Self(Mutex::new(Vec::new())))
    }

    pub fn push(&self, value: T) {
        self.0.lock().unwrap().push(value);
    }

    pub fn all(&self) -> Vec<T> {
        self.0.lock().unwrap().clone()
    }
}
