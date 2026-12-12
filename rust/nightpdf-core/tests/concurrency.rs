mod support;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use nightpdf_core::*;
use support::*;

#[test]
fn eight_workers_render_and_extract_while_the_document_is_trimmed() {
    let doc = Arc::new(open(sample()).unwrap());
    let pages = doc.page_count();
    let reference: Vec<(Vec<u8>, String)> = {
        let w = doc.worker();
        (0..pages).map(|p| (w.render(tile(p, 0, 0.5, 10.0, 20.0, 200, 300)).1, w.text(p).string())).collect()
    };
    let reference = Arc::new(reference);
    let done = Arc::new(AtomicBool::new(false));

    let trimmer = {
        let (doc, done) = (doc.clone(), done.clone());
        std::thread::spawn(move || {
            for _ in 0..50 {
                unsafe { npc_doc_trim(doc.0) };
                std::thread::sleep(std::time::Duration::from_millis(2));
            }
            done.store(true, Ordering::SeqCst);
        })
    };
    let workers: Vec<_> = (0..8)
        .map(|i| {
            let (doc, reference, done) = (doc.clone(), reference.clone(), done.clone());
            std::thread::Builder::new()
                .stack_size(4 << 20)
                .spawn(move || {
                    let w = doc.worker();
                    let mut rounds = 0;
                    while !done.load(Ordering::SeqCst) || rounds < 3 {
                        for k in 0..pages {
                            let p = (k + i) % pages;
                            let flags = if (p + i) % 2 == 0 { NPC_RENDER_NIGHT } else { 0 };
                            let (rc, buf) = w.render(tile(p, flags, 0.5, 10.0, 20.0, 200, 300));
                            assert_eq!(rc, NPC_OK);
                            let mut expected = reference[p as usize].0.clone();
                            if flags != 0 {
                                night::apply_hybrid(&mut expected);
                            }
                            assert!(buf == expected, "thread {i}: page {p} render differs");
                            assert_eq!(w.text(p).string(), reference[p as usize].1, "thread {i}: page {p} text");
                        }
                        if rounds % 4 == i % 4 {
                            w.trim();
                        }
                        rounds += 1;
                    }
                    rounds
                })
                .unwrap()
        })
        .collect();
    trimmer.join().unwrap();
    for w in workers {
        assert!(w.join().unwrap() >= 3);
    }
}

#[test]
fn text_is_readable_from_many_threads_at_once() {
    let doc = open(sample()).unwrap();
    let t = Arc::new(doc.worker().text(1));
    let expected = t.string();
    let readers: Vec<_> = (0..8)
        .map(|_| {
            let t = t.clone();
            std::thread::spawn(move || {
                let s = t.string();
                let len = t.utf16().len() as u32;
                let mut words = 0;
                for o in (0..len).step_by(7) {
                    let (a, b) = t.word(o);
                    assert!(a <= o.min(len - 1) && b > a);
                    words += 1;
                    let _ = t.rects(a, b);
                    let _ = t.line_range(o);
                }
                (s, words)
            })
        })
        .collect();
    for r in readers {
        let (s, words) = r.join().unwrap();
        assert_eq!(s, expected);
        assert!(words > 100);
    }
}
