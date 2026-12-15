//! Open-time budgets: `Document::open` and `outline` run on the main thread at document open.

mod support;

use std::time::{Duration, Instant};

use nightpdf_core::api::Action;
use support::pdf::PdfBuilder;
use support::*;

const PAGES: usize = 10;
const NAMES: usize = 20_000;
const OUTLINE: usize = 2_000;

/// A hyperref-like book: a 3-level `/Names /Dests` tree (20 × 20 leaves of 50 names) whose
/// values are references, and a two-level outline whose items all use named GoTo actions.
fn named_dests_book() -> Vec<u8> {
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let pages: Vec<u32> = (0..PAGES).map(|_| b.reserve()).collect();
    let contents = b.stream("", b"");
    for &p in &pages {
        b.set(p, format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Contents {contents} 0 R >>"));
    }
    let kids: Vec<String> = pages.iter().map(|p| format!("{p} 0 R")).collect();
    b.set(tree, format!("<< /Type /Pages /Kids [{}] /Count {PAGES} >>", kids.join(" ")));

    let name = |i: usize| format!("name.{i:05}");
    let dests: Vec<u32> =
        (0..NAMES).map(|i| b.add(format!("[{} 0 R /XYZ 72 {} null]", pages[i % PAGES], 700 - i % 500))).collect();
    let mut mids = Vec::new();
    for m in 0..20 {
        let mut leaves = Vec::new();
        for l in 0..20 {
            let first = (m * 20 + l) * 50;
            let entries: Vec<String> = (first..first + 50).map(|i| format!("({}) {} 0 R", name(i), dests[i])).collect();
            leaves.push(b.add(format!(
                "<< /Limits [({}) ({})] /Names [{}] >>",
                name(first),
                name(first + 49),
                entries.join(" ")
            )));
        }
        let leaf_refs: Vec<String> = leaves.iter().map(|l| format!("{l} 0 R")).collect();
        mids.push(b.add(format!(
            "<< /Limits [({}) ({})] /Kids [{}] >>",
            name(m * 1000),
            name(m * 1000 + 999),
            leaf_refs.join(" ")
        )));
    }
    let mid_refs: Vec<String> = mids.iter().map(|m| format!("{m} 0 R")).collect();
    let names_root = b.add(format!("<< /Kids [{}] >>", mid_refs.join(" ")));

    // 100 chapters with 19 sections each.
    let outlines = b.reserve();
    let items: Vec<u32> = (0..OUTLINE).map(|_| b.reserve()).collect();
    for c in 0..100 {
        let chapter = c * 20;
        for s in 0..20 {
            let i = chapter + s;
            let parent = if s == 0 { outlines } else { items[chapter] };
            let mut d = format!(
                "<< /Title (Item {i}) /Parent {parent} 0 R /A << /S /GoTo /D ({}) >>",
                name(i * NAMES / OUTLINE)
            );
            if s == 0 {
                d += &format!(" /First {} 0 R /Last {} 0 R /Count -19", items[chapter + 1], items[chapter + 19]);
                if c + 1 < 100 {
                    d += &format!(" /Next {} 0 R", items[chapter + 20]);
                }
            } else if s < 19 {
                d += &format!(" /Next {} 0 R", items[i + 1]);
            }
            b.set(items[i], d + " >>");
        }
    }
    b.set(outlines, format!("<< /First {} 0 R /Last {} 0 R /Count 100 >>", items[0], items[OUTLINE - 20]));
    b.set(
        catalog,
        format!("<< /Type /Catalog /Pages {tree} 0 R /Names << /Dests {names_root} 0 R >> /Outlines {outlines} 0 R >>"),
    );
    b.finish(catalog, "")
}

fn median(mut v: Vec<Duration>) -> Duration {
    v.sort();
    v[v.len() / 2]
}

#[test]
fn open_and_outline_of_a_book_with_20000_named_destinations() {
    let bytes = named_dests_book();
    let mut times = Vec::new();
    for _ in 0..5 {
        let copy = bytes.clone();
        let start = Instant::now();
        let doc = open(copy).unwrap();
        let outline = doc.0.outline().unwrap();
        times.push(start.elapsed());
        // 100 chapters of 1 + 19 items, in pre-order.
        assert_eq!(outline.len(), OUTLINE / 20);
        let items = outline.iter().flat_map(|chapter| std::iter::once(chapter).chain(&chapter.children));
        let mut count = 0;
        for (i, item) in items.enumerate() {
            assert_eq!(item.title.as_deref(), Some(format!("Item {i}").as_str()));
            assert_eq!(item.children.len(), if i % 20 == 0 { 19 } else { 0 });
            let n = i * NAMES / OUTLINE;
            let Action::GoTo { destination } = &item.action else { panic!("item {i}: {:?}", item.action) };
            assert_eq!(destination.page, (n % PAGES) as u32);
            assert_eq!(destination.top, Some((700 - n % 500) as f64));
            count += 1;
        }
        assert_eq!(count, OUTLINE);
    }
    let m = median(times);
    eprintln!("open + outline, {} KB, 20 000 names, 2 000 items: median {m:?}", bytes.len() >> 10);
    assert!(m <= Duration::from_millis(15), "median {m:?}");
}

#[test]
fn open_large_pdf() {
    let bytes = std::fs::read(assets().join("large.pdf")).expect("Tests/Assets/large.pdf");
    let mut times = Vec::new();
    for _ in 0..5 {
        let copy = bytes.clone();
        let start = Instant::now();
        let doc = open(copy).unwrap();
        times.push(start.elapsed());
        assert_eq!(doc.page_count(), 1500);
    }
    let m = median(times);
    eprintln!("open large.pdf: median {m:?}");
    assert!(m <= Duration::from_millis(5), "median {m:?}");
}
