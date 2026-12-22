//! The pool that runs hayro (src/pool.rs), with documents: one thread per core, tiles ahead of
//! searches, cancellation, worker lifetimes and trims.

mod api_support;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use api_support::*;
use nightpdf_core::api::{CancelToken, CoreError, Tile, render_tile, trim_all_workers, worker_count};
use nightpdf_core::testing;

#[test]
fn one_thread_per_core() {
    assert_eq!(worker_count() as usize, std::thread::available_parallelism().unwrap().get());
}

#[test]
fn a_cancelled_call_answers_at_once() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let token = CancelToken::new();
    let mut text = Box::pin(doc.clone().text(0, token.clone()));
    token.cancel();
    assert!(matches!(ready_now(&mut text), Some(Err(CoreError::Cancelled))));
    let search = doc.clone().search("trace".into(), 0).unwrap();
    search.cancel();
    while let Ok(update) = block_on(search.next_update()) {
        assert!(!update.done);
    }
}

#[test]
fn closing_a_document_drops_its_workers_on_every_thread() {
    let (doc, released) = open_tracked(fetched("tracemonkey"));
    let doc = doc.unwrap();
    assert_eq!(testing::make_workers(&doc), worker_count() as usize);
    assert!(!released.load(Ordering::SeqCst));
    drop(doc);
    assert!(within(Duration::from_secs(5), || released.load(Ordering::SeqCst)).is_some());
}

#[test]
fn trim_reaches_every_thread() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let threads = testing::make_workers(&doc);
    std::thread::scope(|s| {
        for page in 0..doc.page_count() {
            let doc = &doc;
            s.spawn(move || render(doc, tile(page, 3.0, 0.0, 0.0, 512, 512)).unwrap());
        }
    });
    assert!(testing::glyph_cache_bytes(&doc).iter().any(|&b| b > 0));
    doc.trim();
    assert_eq!(testing::glyph_cache_bytes(&doc), vec![0; threads]);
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
