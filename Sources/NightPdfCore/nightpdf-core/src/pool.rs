//! The threads that run hayro: a rayon pool, with rayon's default of one thread per core. Every
//! call that interprets page content (tiles, text, search) runs here, so each thread keeps one
//! `Worker` (hayro's single-threaded caches) per open document.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::{Arc, LazyLock};

use futures_channel::oneshot;
use futures_util::future::{AbortHandle, AbortRegistration, Abortable};
use objc2::rc::autoreleasepool;
use parking_lot::Mutex;
use rayon::{ThreadPool, ThreadPoolBuilder};

use crate::api::{CoreError, Document, guarded};
use crate::worker::Worker;

pub static POOL: LazyLock<ThreadPool> = LazyLock::new(|| {
    ThreadPoolBuilder::new()
        .thread_name(|index| format!("hayro-{index}"))
        // hayro recurses into nested forms.
        .stack_size(4 << 20)
        .start_handler(|_| unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0);
        })
        .build()
        .expect("the hayro threads start")
});

thread_local! {
    /// This pool thread's workers, by document id.
    static WORKERS: RefCell<HashMap<u64, Worker>> = RefCell::default();
    /// The tile this pool thread is drawing. Kept for the next one: a fresh buffer would fault in
    /// new pages (1–4 MB) for every tile.
    static PIXELS: RefCell<Vec<u8>> = RefCell::default();
}

/// Runs `body` with this pool thread's worker for the document, made on first use. A panic in it
/// resets the worker and comes back as `Failed`. In an autorelease pool, as the threads never end.
pub fn with_worker<T>(document: &Document, body: impl FnOnce(&mut Worker) -> T) -> Result<T, CoreError> {
    autoreleasepool(|_| {
        WORKERS.with_borrow_mut(|workers| {
            let worker = workers.entry(document.id).or_insert_with(|| Worker::new(document.inner.clone()));
            worker.guarded(body).map_err(|message| CoreError::Failed { message })
        })
    })
}

/// Runs `body` with `len` bytes of this pool thread's pixel buffer.
pub fn with_pixels<T>(len: usize, body: impl FnOnce(&mut [u8]) -> T) -> T {
    PIXELS.with_borrow_mut(|pixels| {
        if pixels.len() < len {
            pixels.resize(len, 0);
        }
        body(&mut pixels[..len])
    })
}

/// Runs `change` on every pool thread's workers, by document id, once each is done with what it
/// is doing now, and frees its pixel buffer: a document closed or was trimmed. Never blocks.
pub fn change_workers(change: impl Fn(&mut HashMap<u64, Worker>) + Send + Sync + 'static) {
    POOL.spawn_broadcast(move |_| {
        PIXELS.take();
        autoreleasepool(|_| WORKERS.with_borrow_mut(&change));
    });
}

/// Runs `body` on the pool, unless the future is dropped before a thread gets to it.
pub async fn run<T: Send + 'static>(
    body: impl FnOnce() -> Result<T, CoreError> + Send + 'static,
) -> Result<T, CoreError> {
    let (sender, receiver) = oneshot::channel();
    POOL.spawn(move || {
        if !sender.is_canceled() {
            let _ = sender.send(guarded(body));
        }
    });
    receiver.await.unwrap_or(Err(CoreError::Cancelled))
}

/// Cancels one async call: Swift calls `cancel()` from `withTaskCancellationHandler`, since
/// UniFFI does not pass Swift task cancellation on to Rust futures.
#[derive(uniffi::Object)]
pub struct CancelToken {
    handle: AbortHandle,
    /// Taken by the call.
    registration: Mutex<Option<AbortRegistration>>,
}

#[uniffi::export]
impl CancelToken {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        let (handle, registration) = AbortHandle::new_pair();
        Arc::new(Self { handle, registration: Mutex::new(Some(registration)) })
    }

    /// Completes the call made with this token with `Cancelled`, at once.
    pub fn cancel(&self) {
        self.handle.abort();
    }
}

impl CancelToken {
    /// `call`'s result, or `Cancelled` as soon as `cancel()` is called.
    pub async fn guard<T>(&self, call: impl Future<Output = Result<T, CoreError>>) -> Result<T, CoreError> {
        let registration = self.registration.lock().take();
        let registration = registration.ok_or(CoreError::Failed { message: "a cancel token is for one call".into() })?;
        Abortable::new(call, registration).await.unwrap_or(Err(CoreError::Cancelled))
    }
}
