//! The pool that runs hayro (src/pool.rs): lanes, the reserved thread, on-demand threads,
//! control messages, cancellation, worker lifetimes, failure paths and thread settings.

mod api_support;

use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use api_support::*;
use nightpdf_core::api::{CoreError, Tile, render_tile, trim_all_workers};
use nightpdf_core::pool::{CancelToken, Lane, Pool, Receiver, pool};
use nightpdf_core::testing;

/// Tests that flood or inspect the app's pool run one at a time.
static GLOBAL: Mutex<()> = Mutex::new(());

fn global() -> std::sync::MutexGuard<'static, ()> {
    GLOBAL.lock().unwrap_or_else(|e| e.into_inner())
}

/// Holds jobs until opened.
#[derive(Default)]
struct Gate {
    open: Mutex<bool>,
    changed: Condvar,
}

impl Gate {
    fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    fn wait(&self) {
        let mut open = self.open.lock().unwrap();
        while !*open {
            open = self.changed.wait(open).unwrap();
        }
    }

    fn open(&self) {
        *self.open.lock().unwrap() = true;
        self.changed.notify_all();
    }
}

/// A job that waits for `gate`; returns once a thread has taken it, and the index of that thread.
fn hold(pool: &Pool, lane: Lane, gate: &Arc<Gate>) -> (Receiver<usize>, usize) {
    let taken = Arc::new((Mutex::new(None), Condvar::new()));
    let (gate, signal) = (gate.clone(), taken.clone());
    let job = pool.run_async(lane, None, move |ts| {
        *signal.0.lock().unwrap() = Some(ts.index());
        signal.1.notify_all();
        gate.wait();
        Ok(ts.index())
    });
    let mut index = taken.0.lock().unwrap();
    let deadline = Instant::now() + Duration::from_secs(5);
    while index.is_none() {
        assert!(Instant::now() < deadline, "no thread took the job");
        index = taken.1.wait_timeout(index, Duration::from_millis(10)).unwrap().0;
    }
    let index = (*index).unwrap();
    (job, index)
}

#[test]
fn lanes_run_in_strict_priority_then_first_in_first_out() {
    let pool = Pool::new(2);
    let (first, second) = (Gate::new(), Gate::new());
    let (a, on_a) = hold(&pool, Lane::Visible, &first);
    let (b, on_b) = hold(&pool, Lane::Thumbnail, &second);
    assert_eq!((on_a, on_b), (0, 1));
    let order = Log::new();
    let jobs: Vec<_> = [
        (Lane::Search, "s1"),
        (Lane::Thumbnail, "t1"),
        (Lane::Interactive, "i1"),
        (Lane::Visible, "v1"),
        (Lane::Search, "s2"),
        (Lane::Visible, "v2"),
        (Lane::Interactive, "i2"),
    ]
    .into_iter()
    .map(|(lane, name)| {
        let order = order.clone();
        pool.run_async(lane, None, move |ts| {
            order.push((name, ts.index()));
            Ok(())
        })
    })
    .collect();
    assert_eq!(pool.started_threads(), 2);
    second.open();
    for job in jobs {
        block_on(job).unwrap();
    }
    let names: Vec<&str> = order.all().iter().map(|(name, _)| *name).collect();
    assert_eq!(names, ["i1", "i2", "v1", "v2", "t1", "s1", "s2"]);
    assert!(order.all().iter().all(|&(_, index)| index == 1), "thread 0 was held");
    first.open();
    assert_eq!((block_on(a), block_on(b)), (Ok(0), Ok(1)));
}

/// A press or drag waits for one page's text, not for the tiles queued before it: with both
/// threads busy and 20 tiles of 50 ms queued, the text comes after the running tiles, not after
/// all of them (≈ 500 ms).
#[test]
fn text_for_a_press_does_not_wait_behind_queued_tiles() {
    let pool = Pool::new(2);
    let gate = Gate::new();
    let held: Vec<_> = (0..2).map(|_| hold(&pool, Lane::Visible, &gate).0).collect();
    let tiles: Vec<_> = (0..20)
        .map(|_| {
            pool.run_async(Lane::Visible, None, |_| {
                std::thread::sleep(Duration::from_millis(50));
                Ok(())
            })
        })
        .collect();
    assert_eq!(pool.queued_jobs(), 20);
    let start = Instant::now();
    let opener = {
        let gate = gate.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            gate.open();
        })
    };
    let text = pool.run_blocking(Lane::Interactive, |_| Ok(()));
    let waited = start.elapsed();
    assert_eq!(text, Ok(()));
    assert!(waited < Duration::from_millis(150), "the text waited {waited:?}");
    assert!(pool.queued_jobs() >= 15, "it went ahead of the tiles");
    opener.join().unwrap();
    for job in held.into_iter() {
        assert!(block_on(job).is_ok());
    }
    for tile in tiles {
        assert_eq!(block_on(tile), Ok(()));
    }
}

#[test]
fn thread_zero_takes_only_visible_and_interactive_jobs() {
    let pool = Pool::new(2);
    let gate = Gate::new();
    let (held, on) = hold(&pool, Lane::Search, &gate);
    assert_eq!(on, 1, "a search job starts a second thread");
    // Thread 0 is idle, but must leave this one for thread 1.
    let ran = Arc::new(AtomicBool::new(false));
    let flag = ran.clone();
    let waiting = pool.run_async(Lane::Thumbnail, None, move |ts| {
        flag.store(true, Ordering::SeqCst);
        Ok(ts.index())
    });
    let tile = pool.run_blocking(Lane::Visible, |ts| Ok(ts.index()));
    assert_eq!(tile, Ok(0));
    std::thread::sleep(Duration::from_millis(100));
    assert!(!ran.load(Ordering::SeqCst));
    gate.open();
    assert_eq!(block_on(waiting), Ok(1));
    assert_eq!(block_on(held), Ok(1));
}

#[test]
fn threads_start_on_demand() {
    let pool = Pool::new(6);
    assert_eq!(pool.started_threads(), 0);
    let one_at_a_time = |pool: &Pool| {
        for _ in 0..20 {
            pool.run_blocking(Lane::Visible, |_| Ok(())).unwrap();
            within(Duration::from_secs(5), || pool.idle_threads() == pool.started_threads()).unwrap();
        }
    };
    one_at_a_time(&pool);
    assert_eq!(pool.started_threads(), 1, "one job at a time needs one thread");
    let gate = Gate::new();
    let held: Vec<_> = (0..3).map(|_| hold(&pool, Lane::Interactive, &gate).0).collect();
    assert_eq!(pool.started_threads(), 3, "three jobs at once start three threads");
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
    within(Duration::from_secs(5), || pool.idle_threads() == 3).unwrap();
    one_at_a_time(&pool);
    assert_eq!(pool.started_threads(), 3);
}

#[test]
fn control_messages_reach_only_started_threads() {
    let pool = Pool::new(6);
    pool.run_blocking(Lane::Visible, |_| Ok(())).unwrap();
    let ran = Arc::new(AtomicUsize::new(0));
    for _ in 0..1000 {
        pool.release(7);
        let ran = ran.clone();
        pool.broadcast(move |_| {
            ran.fetch_add(1, Ordering::SeqCst);
        });
    }
    let answers = pool.on_every_thread(|ts| ts.index()).unwrap();
    assert_eq!(answers, [0]);
    assert_eq!(ran.load(Ordering::SeqCst), 1000, "every control ran before the probe");
    assert_eq!(pool.started_threads(), 1);
    assert_eq!(pool.queued_jobs(), 0);
}

#[test]
fn every_started_thread_answers_a_broadcast() {
    let pool = Pool::new(4);
    let gate = Gate::new();
    let held: Vec<_> = (0..4).map(|_| hold(&pool, Lane::Visible, &gate).0).collect();
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
    let mut answers = pool.on_every_thread(|ts| ts.index()).unwrap();
    answers.sort();
    assert_eq!(answers, [0, 1, 2, 3]);
}

/// Something a job holds, like a document; records when it is dropped.
struct Held(Arc<Mutex<Option<Instant>>>);

impl Drop for Held {
    fn drop(&mut self) {
        *self.0.lock().unwrap() = Some(Instant::now());
    }
}

#[test]
fn cancelling_drops_a_queued_job_at_once() {
    let pool = Pool::new(2);
    let gate = Gate::new();
    let (held, _) = hold(&pool, Lane::Thumbnail, &gate);
    let dropped = Arc::new(Mutex::new(None));
    let token = CancelToken::new();
    let held_value = Held(dropped.clone());
    let ran = Arc::new(AtomicBool::new(false));
    let flag = ran.clone();
    let mut job = pool.run_async(Lane::Thumbnail, Some(token.clone()), move |_| {
        let _ = &held_value;
        flag.store(true, Ordering::SeqCst);
        Ok(())
    });
    assert!(ready_now(&mut job).is_none());
    assert_eq!(pool.queued_jobs(), 1);
    let cancelled = Instant::now();
    token.cancel();
    assert_eq!(ready_now(&mut job), Some(Err(CoreError::Cancelled)));
    let at = dropped.lock().unwrap().expect("the job's closure was dropped at cancel time");
    assert!(at - cancelled < Duration::from_millis(5));
    assert_eq!(pool.queued_jobs(), 0);
    gate.open();
    block_on(held).unwrap();
    assert!(!ran.load(Ordering::SeqCst));

    // A token cancelled before the call: the job never runs.
    let token = CancelToken::new();
    token.cancel();
    let flag = ran.clone();
    let job = pool.run_async(Lane::Search, Some(token), move |_| {
        flag.store(true, Ordering::SeqCst);
        Ok(())
    });
    assert_eq!(block_on(job), Err(CoreError::Cancelled));
    pool.run_blocking(Lane::Visible, |_| Ok(())).unwrap();
    assert!(!ran.load(Ordering::SeqCst));
}

#[test]
fn cancelling_a_running_job_answers_at_once() {
    let pool = Pool::new(2);
    let gate = Gate::new();
    let token = CancelToken::new();
    let started = Arc::new(AtomicBool::new(false));
    let (flag, inner_gate) = (started.clone(), gate.clone());
    let mut job = pool.run_async(Lane::Interactive, Some(token.clone()), move |_| {
        flag.store(true, Ordering::SeqCst);
        inner_gate.wait();
        Ok(42)
    });
    within(Duration::from_secs(5), || started.load(Ordering::SeqCst)).expect("the job started");
    token.cancel();
    assert_eq!(ready_now(&mut job), Some(Err(CoreError::Cancelled)));
    gate.open();
    assert_eq!(pool.run_blocking(Lane::Interactive, |_| Ok(1)), Ok(1));
}

#[test]
fn blocking_on_the_pool_is_refused() {
    let pool = Arc::new(Pool::new(2));
    let inner = pool.clone();
    let nested = pool.run_blocking(Lane::Visible, move |_| {
        Ok((inner.run_blocking(Lane::Visible, |_| Ok(())), inner.on_every_thread(|_| ()).err()))
    });
    assert_eq!(nested, Ok((Err(CoreError::BlockingOnPool), Some(CoreError::BlockingOnPool))));
}

#[test]
fn no_thread_means_failed_not_a_hang() {
    let none = Pool::new(0);
    assert!(matches!(none.run_blocking(Lane::Visible, |_| Ok(())), Err(CoreError::Failed { .. })));
    let mut job = none.run_async(Lane::Search, None, |_| Ok(()));
    assert!(matches!(ready_now(&mut job), Some(Err(CoreError::Failed { .. }))));
    assert_eq!(none.started_threads(), 0);
    assert_eq!(none.queued_jobs(), 0);

    // One thread is the reserved one: it never takes thumbnails or search.
    let one = Pool::new(1);
    assert_eq!(one.run_blocking(Lane::Interactive, |ts| Ok(ts.index())), Ok(0));
    let mut job = one.run_async(Lane::Thumbnail, None, |_| Ok(()));
    assert!(matches!(ready_now(&mut job), Some(Err(CoreError::Failed { .. }))));
    assert_eq!(one.queued_jobs(), 0);
}

#[test]
fn a_panicking_job_fails_alone() {
    let pool = Pool::new(2);
    let failed = pool.run_blocking(Lane::Visible, |_| -> Result<(), CoreError> { panic!("boom") });
    assert_eq!(failed, Err(CoreError::Failed { message: "boom".into() }));
    let failed = block_on(pool.run_async(Lane::Search, None, |_| -> Result<(), CoreError> { panic!("boom") }));
    assert_eq!(failed, Err(CoreError::Failed { message: "boom".into() }));
    let panicked = Arc::new(AtomicBool::new(false));
    let flag = panicked.clone();
    pool.broadcast(move |_| {
        flag.store(true, Ordering::SeqCst);
        panic!("boom in a control message");
    });
    assert!(pool.run_blocking(Lane::Visible, |ts| Ok(ts.index())).is_ok());
    assert!(panicked.load(Ordering::SeqCst));
    assert_eq!(pool.on_every_thread(|ts| ts.index()).map(|a| a.len()), Ok(pool.started_threads()));
}

#[cfg(target_vendor = "apple")]
#[test]
fn threads_are_named_user_initiated_with_4_mib_stacks() {
    unsafe extern "C" {
        fn pthread_self() -> usize;
        fn pthread_get_qos_class_np(thread: usize, qos_class: *mut u32, relative_priority: *mut i32) -> i32;
        fn pthread_get_stacksize_np(thread: usize) -> usize;
    }
    let pool = Pool::new(3);
    let gate = Gate::new();
    let held: Vec<_> =
        [Lane::Visible, Lane::Search, Lane::Search].into_iter().map(|lane| hold(&pool, lane, &gate).0).collect();
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
    let answers = pool
        .on_every_thread(|ts| {
            let (mut qos, mut relative) = (0u32, 0i32);
            let thread = unsafe { pthread_self() };
            assert_eq!(unsafe { pthread_get_qos_class_np(thread, &mut qos, &mut relative) }, 0);
            let name = std::thread::current().name().map(str::to_owned);
            (ts.index(), name, qos, unsafe { pthread_get_stacksize_np(thread) })
        })
        .unwrap();
    assert_eq!(answers.len(), 3);
    for (index, name, qos, stack) in answers {
        assert_eq!(name.as_deref(), Some(format!("hayro-{index}").as_str()));
        assert_eq!(qos, 0x19, "QOS_CLASS_USER_INITIATED");
        // std adds a guard page or two to the size asked for.
        assert!((4 << 20..(4 << 20) + (64 << 10)).contains(&stack), "{stack}");
    }
}

// ---------------------------------------------------------------- the app's pool, with documents

/// Fills every thread that takes thumbnails with a job that waits for the gate.
fn busy_low_lanes(gate: &Arc<Gate>) -> Vec<Receiver<usize>> {
    let pool = pool();
    let mut held = Vec::new();
    for _ in 1..pool.thread_count() {
        let (job, index) = hold(pool, Lane::Thumbnail, gate);
        assert_ne!(index, 0);
        held.push(job);
    }
    held
}

fn start_every_thread() {
    let gate = Gate::new();
    let held = busy_low_lanes(&gate);
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
}

#[test]
fn a_cancelled_thumbnail_frees_its_document_while_the_lane_is_busy() {
    let _global = global();
    let gate = Gate::new();
    let held = busy_low_lanes(&gate);
    let (doc, released) = open_tracked(fetched("tracemonkey"));
    let doc = doc.unwrap();
    let token = CancelToken::new();
    let mut thumbnail = Box::pin(doc.thumbnail(tile(0, 0.5, 0.0, 0.0, 306, 396), Some(token.clone())));
    assert!(ready_now(&mut thumbnail).is_none());
    token.cancel();
    assert_eq!(ready_now(&mut thumbnail), Some(Err(CoreError::Cancelled)));
    drop(thumbnail);
    let dropped = Instant::now();
    drop(doc);
    let freed = within(Duration::from_millis(500), || released.load(Ordering::SeqCst));
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
    let freed = freed.expect("the bytes were held until the lane drained");
    assert!(freed < Duration::from_millis(50), "bytes freed {freed:?} after the drop ({:?})", dropped.elapsed());
}

#[test]
fn queued_thumbnails_cancel_at_once_and_tiles_still_render() {
    let _global = global();
    let gate = Gate::new();
    let held = busy_low_lanes(&gate);
    let doc = open(fetched("tracemonkey")).unwrap();
    let token = CancelToken::new();
    let mut thumbnails: Vec<_> = (0..300)
        .map(|i| Box::pin(doc.thumbnail(tile(i % 7, 0.25, 0.0, 0.0, 153, 198), Some(token.clone()))))
        .collect();
    let started = Instant::now();
    let pixels = render(&doc, tile(0, 2.0, 0.0, 0.0, 512, 512));
    let tile_time = started.elapsed();
    assert!(pixels.is_ok());
    assert!(tile_time < Duration::from_secs(1), "a tile waited {tile_time:?} behind thumbnails");
    let started = Instant::now();
    token.cancel();
    for thumbnail in &mut thumbnails {
        assert_eq!(ready_now(thumbnail), Some(Err(CoreError::Cancelled)));
    }
    let cancel_time = started.elapsed();
    assert!(cancel_time < Duration::from_millis(50), "{cancel_time:?}");
    gate.open();
    for job in held {
        block_on(job).unwrap();
    }
}

#[test]
fn closing_a_document_drops_its_workers_on_every_thread() {
    let _global = global();
    let doc = open(fetched("tracemonkey")).unwrap();
    let id = testing::id(&doc);
    // Workers on several threads: concurrent text and tiles.
    std::thread::scope(|s| {
        for page in 0..doc.page_count() {
            let doc = &doc;
            s.spawn(move || {
                doc.text_blocking(page).unwrap();
                render(doc, tile(page, 1.0, 0.0, 0.0, 128, 128)).unwrap();
            });
        }
    });
    block_on(doc.thumbnail(tile(0, 0.25, 0.0, 0.0, 64, 64), None)).unwrap();
    let threads = testing::make_workers(&doc);
    let holding = pool().on_every_thread(move |ts| ts.worker_ids().contains(&id)).unwrap();
    assert_eq!(holding.iter().filter(|&&h| h).count(), threads);
    assert!(threads >= 2);
    drop(doc);
    std::thread::sleep(Duration::from_millis(100));
    let holding = pool().on_every_thread(move |ts| ts.worker_ids().contains(&id)).unwrap();
    assert!(holding.iter().all(|&h| !h), "a worker outlived its document");
}

#[test]
fn a_panic_resets_only_that_threads_workers() {
    let _global = global();
    start_every_thread();
    let doc = open(fetched("tracemonkey")).unwrap();
    let id = testing::id(&doc);
    let threads = testing::make_workers(&doc);
    assert!(threads >= 2);
    let panicked_on = Arc::new(Mutex::new(None));
    let record = panicked_on.clone();
    let failed = pool().run_blocking(Lane::Visible, move |ts| -> Result<(), CoreError> {
        *record.lock().unwrap() = Some(ts.index());
        panic!("boom with workers");
    });
    assert!(matches!(failed, Err(CoreError::Failed { .. })));
    let panicked_on = panicked_on.lock().unwrap().unwrap();
    let holding = pool().on_every_thread(move |ts| (ts.index(), ts.worker_ids().contains(&id))).unwrap();
    for (index, holds) in holding {
        assert_eq!(holds, index != panicked_on, "thread {index}");
    }
    assert!(render(&doc, tile(0, 1.0, 0.0, 0.0, 64, 64)).is_ok());
}

#[test]
fn trim_reaches_every_thread() {
    let _global = global();
    start_every_thread();
    let doc = open(fetched("tracemonkey")).unwrap();
    let threads = testing::make_workers(&doc);
    std::thread::scope(|s| {
        for page in 0..doc.page_count() {
            let doc = &doc;
            s.spawn(move || render(doc, tile(page, 3.0, 0.0, 0.0, 512, 512)).unwrap());
        }
    });
    let mut thumbnails = Vec::new();
    for page in 0..doc.page_count() {
        thumbnails.push(doc.thumbnail(tile(page, 0.5, 0.0, 0.0, 306, 396), None));
    }
    for thumbnail in thumbnails {
        block_on(thumbnail).unwrap();
    }
    assert!(testing::glyph_cache_bytes(&doc).iter().filter(|&&b| b > 0).count() >= 2);
    doc.trim();
    let bytes = testing::glyph_cache_bytes(&doc);
    assert_eq!(bytes.len(), threads);
    assert!(bytes.iter().all(|&b| b == 0), "{bytes:?}");
}

#[test]
fn a_tile_into_a_buffer_kept_by_the_caller() {
    // The caller's buffer is written in place: a pooled buffer can be handed in and reused.
    let doc = open(fetched("tracemonkey")).unwrap();
    let mut buffer = vec![0u8; 64 * 64 * 4];
    let address = buffer.as_ptr();
    let t = Tile { night: true, ..tile(0, 1.0, 0.0, 0.0, 64, 64) };
    render_tile(doc.clone(), t, &mut buffer).unwrap();
    assert_eq!(buffer.as_ptr(), address);
    assert_eq!(&buffer[..4], &[25, 25, 25, 255]);
    render_tile(doc.clone(), tile(0, 1.0, 0.0, 0.0, 64, 64), &mut buffer).unwrap();
    assert_eq!(&buffer[..4], &[255, 255, 255, 255]);
}

#[test]
fn trimming_all_workers_reaches_every_document_on_every_thread() {
    let _global = global();
    let docs = [open(fetched("tracemonkey")).unwrap(), open(fetched("tracemonkey")).unwrap()];
    for doc in &docs {
        testing::make_workers(doc);
        std::thread::scope(|s| {
            for page in 0..3 {
                s.spawn(move || render(doc, tile(page, 3.0, 0.0, 0.0, 512, 512)).unwrap());
            }
        });
        assert!(testing::glyph_cache_bytes(doc).iter().any(|&b| b > 0));
    }
    let parse = testing::current_pdf(&docs[0]);
    trim_all_workers();
    for doc in &docs {
        let bytes = testing::glyph_cache_bytes(doc);
        assert!(bytes.iter().all(|&b| b == 0), "{bytes:?}");
    }
    assert!(parse.upgrade().is_some(), "no re-parse");
}

#[test]
fn renders_and_texts_from_many_threads_survive_trims() {
    let _serial = global();
    let doc = open(fetched("tracemonkey")).unwrap();
    let pages = doc.page_count();
    let piece = |page, night| Tile { night, ..tile(page, 0.5, 10.0, 20.0, 200, 300) };
    let reference: Arc<Vec<_>> = Arc::new(
        (0..pages)
            .map(|p| {
                let text = doc.text_blocking(p).unwrap().string();
                (render(&doc, piece(p, false)).unwrap(), render(&doc, piece(p, true)).unwrap(), text)
            })
            .collect(),
    );
    let done = Arc::new(AtomicBool::new(false));
    let trimmer = {
        let (doc, done) = (doc.clone(), done.clone());
        std::thread::spawn(move || {
            for _ in 0..50 {
                doc.trim();
                std::thread::sleep(Duration::from_millis(2));
            }
            done.store(true, Ordering::SeqCst);
        })
    };
    let callers: Vec<_> = (0..8)
        .map(|i| {
            let (doc, reference, done) = (doc.clone(), reference.clone(), done.clone());
            std::thread::spawn(move || {
                let mut rounds = 0;
                while !done.load(Ordering::SeqCst) || rounds < 3 {
                    for k in 0..pages {
                        let p = (k + i) % pages;
                        let night = (p + i) % 2 == 0;
                        let (day_pixels, night_pixels, text) = &reference[p as usize];
                        let pixels = render(&doc, piece(p, night)).unwrap();
                        assert!(&pixels == if night { night_pixels } else { day_pixels }, "caller {i}: page {p} differs");
                        assert_eq!(&doc.text_blocking(p).unwrap().string(), text, "caller {i}: page {p} text");
                    }
                    rounds += 1;
                }
                rounds
            })
        })
        .collect();
    trimmer.join().unwrap();
    for caller in callers {
        assert!(caller.join().unwrap() >= 3);
    }
}

#[test]
fn a_page_text_is_read_from_many_threads_at_once() {
    let text = open(fetched("tracemonkey")).unwrap().text_blocking(1).unwrap();
    let expected = text.string();
    let len = expected.encode_utf16().count() as u32;
    let readers: Vec<_> = (0..8)
        .map(|_| {
            let text = text.clone();
            std::thread::spawn(move || {
                let mut words = 0;
                for o in (0..len).step_by(7) {
                    let word = text.word(o);
                    assert!(word.start <= o.min(len - 1) && word.end > word.start);
                    let _ = text.quads(word.start, word.end);
                    let _ = text.line(o);
                    words += 1;
                }
                (text.string(), words)
            })
        })
        .collect();
    for reader in readers {
        let (string, words) = reader.join().unwrap();
        assert_eq!(string, expected);
        assert!(words > 100);
    }
}
