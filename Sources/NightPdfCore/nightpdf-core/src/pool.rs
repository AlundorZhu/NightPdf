//! The threads that run hayro. Every call that interprets page content (tiles, thumbnails,
//! text) runs here, so each thread keeps one `Worker` (hayro's single-threaded caches) per
//! document, and visible tiles never wait behind search.
//!
//! Jobs run in strict lane priority, first in first out within a lane: `Interactive` (text a
//! user's press or drag is waiting for, one page at a time) before `Visible` (tiles, which
//! Core Animation keeps queueing while it scrolls), then `Thumbnail`, then `Search`. Thread 0
//! takes only `Interactive` and `Visible` jobs, so a search flood can never hold up a tile.
//! Threads start on demand (one more while the queued jobs a thread could take outnumber the
//! idle threads that could take them), with 4 MiB stacks at user-initiated QoS. A job
//! completes through a one-shot slot that is waited on (blocking calls) or awaited (async
//! calls); a cancelled job is taken out of its queue at once, so what it holds (a closed
//! document, its bytes) goes with it. No lock here panics when poisoned, and a thread that
//! fails to start is not fatal.

use std::collections::{HashMap, VecDeque};
use std::future::Future;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::pin::Pin;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, PoisonError, mpsc};
use std::task::{Context, Poll, Waker};

use crate::api::CoreError;
use crate::doc::Document;
use crate::log;
use crate::worker::{Worker, panic_message};

/// What a job is for, which decides when it runs (module comment).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, uniffi::Enum)]
pub enum Lane {
    /// Tiles on screen.
    Visible,
    /// Text a user is waiting for: a press, a drag, a copy, the pages on screen.
    Interactive,
    Thumbnail,
    Search,
}

const LANES: usize = 4;
const STACK_SIZE: usize = 4 << 20;

/// What one pool thread owns: its workers, by document id. Touched by that thread only.
pub struct ThreadState {
    index: usize,
    workers: HashMap<u64, Worker>,
}

impl ThreadState {
    /// The thread's index; 0 is the thread reserved for `Visible` and `Interactive` jobs.
    pub fn index(&self) -> usize {
        self.index
    }

    /// The document's worker on this thread, made on first use.
    pub fn worker(&mut self, id: u64, doc: &Arc<Document>) -> &mut Worker {
        self.workers.entry(id).or_insert_with(|| Worker::new(doc.clone()))
    }

    /// The documents this thread holds a worker for.
    pub fn worker_ids(&self) -> Vec<u64> {
        self.workers.keys().copied().collect()
    }

    pub fn existing_worker(&self, id: u64) -> Option<&Worker> {
        self.workers.get(&id)
    }
}

type Control = Arc<dyn Fn(&mut ThreadState) + Send + Sync>;
type Run = Box<dyn FnOnce(&mut ThreadState) + Send>;

struct Job {
    id: u64,
    run: Run,
}

struct Thread {
    control: VecDeque<Control>,
    idle: bool,
}

#[derive(Default)]
struct State {
    queues: [VecDeque<Job>; LANES],
    /// The started threads, by index.
    threads: Vec<Thread>,
}

struct Shared {
    state: Mutex<State>,
    wake: Condvar,
    limit: usize,
    next_job: AtomicU64,
}

impl Shared {
    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Takes a queued job out; the caller drops it outside the lock.
    fn remove(&self, lane: Lane, id: u64) -> Option<Job> {
        let mut state = self.lock();
        let queue = &mut state.queues[lane as usize];
        let position = queue.iter().position(|job| job.id == id)?;
        queue.remove(position)
    }
}

pub struct Pool {
    shared: Arc<Shared>,
}

thread_local! {
    static ON_POOL: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The app's pool: `clamp(cpus − 1, 2, 6)` threads.
pub fn pool() -> &'static Pool {
    static POOL: OnceLock<Pool> = OnceLock::new();
    POOL.get_or_init(|| {
        let cpus = std::thread::available_parallelism().map_or(4, |n| n.get());
        Pool::new(cpus.saturating_sub(1).clamp(2, 6))
    })
}

/// Whether the calling thread is a pool thread (of any pool).
pub fn on_pool_thread() -> bool {
    ON_POOL.with(|c| c.get())
}

impl Pool {
    /// A pool of up to `limit` threads, none started yet.
    pub fn new(limit: usize) -> Self {
        Self {
            shared: Arc::new(Shared {
                state: Mutex::new(State::default()),
                wake: Condvar::new(),
                limit,
                next_job: AtomicU64::new(1),
            }),
        }
    }

    /// The most threads this pool runs.
    pub fn thread_count(&self) -> usize {
        self.shared.limit
    }

    /// The threads started so far.
    pub fn started_threads(&self) -> usize {
        self.shared.lock().threads.len()
    }

    /// Jobs waiting for a thread.
    pub fn queued_jobs(&self) -> usize {
        self.shared.lock().queues.iter().map(VecDeque::len).sum()
    }

    pub fn idle_threads(&self) -> usize {
        self.shared.lock().threads.iter().filter(|t| t.idle).count()
    }

    /// Runs `body` on a pool thread and blocks until it returns. Refused on a pool thread,
    /// where it could wait for itself.
    pub fn run_blocking<T: Send + 'static>(
        &self,
        lane: Lane,
        body: impl FnOnce(&mut ThreadState) -> Result<T, CoreError> + Send + 'static,
    ) -> Result<T, CoreError> {
        if on_pool_thread() {
            return Err(CoreError::BlockingOnPool);
        }
        let (sender, receiver) = channel();
        match self.submit(lane, Box::new(move |ts| sender.send(guarded(ts, body)))) {
            Ok(_) => receiver.wait(),
            Err(job) => {
                drop(job);
                Err(no_thread())
            }
        }
    }

    /// Runs `body` on a pool thread; the future completes with its result, or with
    /// `Cancelled` as soon as `cancel` is cancelled. A job cancelled before it started never
    /// runs and is dropped at once; a running one finishes and its result is dropped.
    pub fn run_async<T: Send + 'static>(
        &self,
        lane: Lane,
        cancel: Option<Arc<CancelToken>>,
        body: impl FnOnce(&mut ThreadState) -> Result<T, CoreError> + Send + 'static,
    ) -> Receiver<T> {
        let (sender, receiver) = channel();
        let slot = receiver.0.clone();
        let token = cancel.clone();
        let run: Run = Box::new(move |ts| {
            if !token.is_some_and(|t| t.is_cancelled()) {
                sender.send(guarded(ts, body));
            }
        });
        match self.submit(lane, run) {
            Ok(id) => {
                if let Some(token) = cancel {
                    let shared = self.shared.clone();
                    token.on_cancel(Box::new(move || {
                        drop(shared.remove(lane, id));
                        slot.complete(Err(CoreError::Cancelled));
                    }));
                }
            }
            Err(job) => {
                slot.complete(Err(no_thread()));
                drop(job);
            }
        }
        receiver
    }

    /// Runs `control` once on every started thread, after what each is doing now and before
    /// its next job. Threads that never started hold no workers, so they get nothing.
    pub fn broadcast(&self, control: impl Fn(&mut ThreadState) + Send + Sync + 'static) {
        let control: Control = Arc::new(control);
        let mut state = self.shared.lock();
        for thread in &mut state.threads {
            thread.control.push_back(control.clone());
        }
        drop(state);
        self.shared.wake.notify_all();
    }

    /// Drops the document's workers, each on its own thread. Never blocks.
    pub fn release(&self, id: u64) {
        self.broadcast(move |ts| drop(ts.workers.remove(&id)));
    }

    /// Lets every thread give back what the document's worker holds.
    pub fn trim(&self, id: u64) {
        self.broadcast(move |ts| {
            if let Some(worker) = ts.workers.get_mut(&id) {
                worker.trim();
            }
        });
    }

    /// Lets every thread give back what all its workers hold, without re-parsing any
    /// document (for tests that settle memory with a document open).
    pub fn trim_all(&self) {
        self.broadcast(|ts| {
            for worker in ts.workers.values_mut() {
                worker.trim();
            }
        });
    }

    /// Runs `probe` on every started thread and collects the answers, blocking (for tests and
    /// diagnostics; refused on a pool thread).
    pub fn on_every_thread<T: Send + 'static>(
        &self,
        probe: impl Fn(&mut ThreadState) -> T + Send + Sync + 'static,
    ) -> Result<Vec<T>, CoreError> {
        if on_pool_thread() {
            return Err(CoreError::BlockingOnPool);
        }
        let (sender, answers) = mpsc::channel();
        let sender = Mutex::new(sender);
        let control: Control = Arc::new(move |ts| {
            let answer = probe(ts);
            let _ = sender.lock().unwrap_or_else(PoisonError::into_inner).send(answer);
        });
        let mut state = self.shared.lock();
        let count = state.threads.len();
        for thread in &mut state.threads {
            thread.control.push_back(control.clone());
        }
        drop(state);
        drop(control);
        self.shared.wake.notify_all();
        Ok(answers.iter().take(count).collect())
    }

    /// Queues the job and starts a thread if it needs one; gives the job back when no started
    /// thread may run it.
    fn submit(&self, lane: Lane, run: Run) -> Result<u64, Job> {
        let id = self.shared.next_job.fetch_add(1, Ordering::Relaxed);
        let mut state = self.shared.lock();
        state.queues[lane as usize].push_back(Job { id, run });
        self.start_threads_if_needed(&mut state);
        let runnable = match lane {
            Lane::Visible | Lane::Interactive => !state.threads.is_empty(),
            Lane::Thumbnail | Lane::Search => state.threads.len() > 1,
        };
        if !runnable {
            let job = state.queues[lane as usize].pop_back();
            drop(state);
            return Err(job.expect("the job just queued"));
        }
        drop(state);
        self.shared.wake.notify_all();
        Ok(id)
    }

    /// Starts threads while the queued jobs outnumber the idle threads that may take them.
    fn start_threads_if_needed(&self, state: &mut State) {
        while state.threads.len() < self.shared.limit {
            let queued = |lane: Lane| state.queues[lane as usize].len();
            let high = queued(Lane::Visible) + queued(Lane::Interactive);
            let low = queued(Lane::Thumbnail) + queued(Lane::Search);
            let idle_first = state.threads.first().is_some_and(|t| t.idle) as usize;
            let idle_others = state.threads.iter().skip(1).filter(|t| t.idle).count();
            if !(state.threads.is_empty() || low > idle_others || high + low > idle_first + idle_others) {
                return;
            }
            let index = state.threads.len();
            let shared = self.shared.clone();
            let spawned = std::thread::Builder::new()
                .name(format!("hayro-{index}"))
                .stack_size(STACK_SIZE)
                .spawn(move || run(shared, index));
            if let Err(error) = spawned {
                log::error(&format!("could not start hayro thread {index}: {error}"));
                return;
            }
            // A new thread counts as idle until it takes something, so one job starts one thread.
            state.threads.push(Thread { control: VecDeque::new(), idle: true });
        }
    }
}

fn no_thread() -> CoreError {
    CoreError::Failed { message: "no hayro thread could start".into() }
}

fn run(shared: Arc<Shared>, index: usize) {
    ON_POOL.with(|c| c.set(true));
    qos::set_user_initiated();
    let mut ts = ThreadState { index, workers: HashMap::new() };
    let mut state = shared.lock();
    loop {
        if let Some(control) = state.threads[index].control.pop_front() {
            state.threads[index].idle = false;
            drop(state);
            objc::autoreleased(|| {
                let _ = catch_unwind(AssertUnwindSafe(|| control(&mut ts)));
            });
            drop(control);
            state = shared.lock();
        } else if let Some(job) = next_job(&mut state, index) {
            state.threads[index].idle = false;
            drop(state);
            objc::autoreleased(|| (job.run)(&mut ts));
            state = shared.lock();
        } else {
            state.threads[index].idle = true;
            state = shared.wake.wait(state).unwrap_or_else(PoisonError::into_inner);
        }
    }
}

fn next_job(state: &mut State, index: usize) -> Option<Job> {
    let lanes: &[Lane] = if index == 0 {
        &[Lane::Interactive, Lane::Visible]
    } else {
        &[Lane::Interactive, Lane::Visible, Lane::Thumbnail, Lane::Search]
    };
    lanes.iter().find_map(|&lane| state.queues[lane as usize].pop_front())
}

/// A panic in a job comes back as `Failed`; hayro's or vello's state may be half-built, so
/// the thread drops every worker it holds.
fn guarded<T>(
    ts: &mut ThreadState,
    body: impl FnOnce(&mut ThreadState) -> Result<T, CoreError>,
) -> Result<T, CoreError> {
    match catch_unwind(AssertUnwindSafe(|| body(ts))) {
        Ok(result) => result,
        Err(panic) => {
            let _ = catch_unwind(AssertUnwindSafe(|| ts.workers.clear()));
            Err(CoreError::Failed { message: panic_message(panic.as_ref()) })
        }
    }
}

// ---------------------------------------------------------------- one-shot slot

struct Slot<T> {
    state: Mutex<(Option<Result<T, CoreError>>, Option<Waker>)>,
    done: Condvar,
}

impl<T> Slot<T> {
    fn lock(&self) -> MutexGuard<'_, (Option<Result<T, CoreError>>, Option<Waker>)> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The first value wins; later ones are dropped.
    fn complete(&self, value: Result<T, CoreError>) {
        let waker = {
            let mut state = self.lock();
            if state.0.is_some() {
                return;
            }
            state.0 = Some(value);
            state.1.take()
        };
        self.done.notify_all();
        if let Some(waker) = waker {
            waker.wake();
        }
    }
}

/// Completes its slot when sent, or with `Cancelled` when dropped unsent (a job removed or
/// dropped before it ran), so no waiter is left waiting.
struct Sender<T>(Option<Arc<Slot<T>>>);

impl<T> Sender<T> {
    fn send(mut self, value: Result<T, CoreError>) {
        if let Some(slot) = self.0.take() {
            slot.complete(value);
        }
    }
}

impl<T> Drop for Sender<T> {
    fn drop(&mut self) {
        if let Some(slot) = self.0.take() {
            slot.complete(Err(CoreError::Cancelled));
        }
    }
}

/// A job's result: waited for, or awaited as a future.
pub struct Receiver<T>(Arc<Slot<T>>);

fn channel<T>() -> (Sender<T>, Receiver<T>) {
    let slot = Arc::new(Slot { state: Mutex::new((None, None)), done: Condvar::new() });
    (Sender(Some(slot.clone())), Receiver(slot))
}

impl<T> Receiver<T> {
    fn wait(self) -> Result<T, CoreError> {
        let mut state = self.0.lock();
        loop {
            if let Some(value) = state.0.take() {
                return value;
            }
            state = self.0.done.wait(state).unwrap_or_else(PoisonError::into_inner);
        }
    }
}

impl<T> Future for Receiver<T> {
    type Output = Result<T, CoreError>;

    fn poll(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Self::Output> {
        let mut state = self.0.lock();
        match state.0.take() {
            Some(value) => Poll::Ready(value),
            None => {
                state.1 = Some(cx.waker().clone());
                Poll::Pending
            }
        }
    }
}

// ---------------------------------------------------------------- cancellation

/// Cancels async calls: Swift calls `cancel()` from `withTaskCancellationHandler`, since
/// UniFFI does not pass Swift task cancellation on to Rust futures.
#[derive(uniffi::Object, Default)]
pub struct CancelToken {
    cancelled: AtomicBool,
    hooks: Mutex<Vec<Box<dyn FnOnce() + Send>>>,
}

#[uniffi::export]
impl CancelToken {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Completes every call made with this token with `Cancelled`, at once.
    pub fn cancel(&self) {
        let hooks = {
            let mut hooks = self.hooks.lock().unwrap_or_else(PoisonError::into_inner);
            self.cancelled.store(true, Ordering::Release);
            std::mem::take(&mut *hooks)
        };
        for hook in hooks {
            let _ = catch_unwind(AssertUnwindSafe(hook));
        }
    }

    pub fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Acquire)
    }
}

impl CancelToken {
    /// Runs `hook` on `cancel()`, or now if that already happened.
    fn on_cancel(&self, hook: Box<dyn FnOnce() + Send>) {
        let mut hooks = self.hooks.lock().unwrap_or_else(PoisonError::into_inner);
        if self.is_cancelled() {
            drop(hooks);
            hook();
        } else {
            hooks.push(hook);
        }
    }
}

// ---------------------------------------------------------------- platform

#[cfg(target_vendor = "apple")]
mod qos {
    /// `QOS_CLASS_USER_INITIATED` from <sys/qos.h>.
    pub const USER_INITIATED: u32 = 0x19;

    unsafe extern "C" {
        fn pthread_set_qos_class_self_np(qos_class: u32, relative_priority: i32) -> i32;
    }

    pub fn set_user_initiated() {
        unsafe { pthread_set_qos_class_self_np(USER_INITIATED, 0) };
    }
}

#[cfg(not(target_vendor = "apple"))]
mod qos {
    pub fn set_user_initiated() {}
}

/// The threads never end, so nothing else would drain what Apple frameworks autorelease on
/// them (a Swift callback, Core Foundation): each job and control task gets its own pool.
#[cfg(target_vendor = "apple")]
mod objc {
    use std::ffi::c_void;

    #[link(name = "objc")]
    unsafe extern "C" {
        fn objc_autoreleasePoolPush() -> *mut c_void;
        fn objc_autoreleasePoolPop(pool: *mut c_void);
    }

    pub fn autoreleased(body: impl FnOnce()) {
        let pool = unsafe { objc_autoreleasePoolPush() };
        body();
        unsafe { objc_autoreleasePoolPop(pool) };
    }
}

#[cfg(not(target_vendor = "apple"))]
mod objc {
    pub fn autoreleased(body: impl FnOnce()) {
        body();
    }
}
