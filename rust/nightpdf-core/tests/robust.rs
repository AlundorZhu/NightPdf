mod support;

use std::cell::Cell;
use std::sync::Once;

use nightpdf_core::api::{Action, CoreError};
use support::pdf::PdfBuilder;
use support::*;

thread_local! {
    /// Panics on this thread, caught or not.
    static PANICS: Cell<usize> = const { Cell::new(0) };
}

/// Opens `bytes` and, if that works, exercises every entry point on every page, all on this
/// thread: the API's own (open, outline, links, text queries) and a worker's (text, render), as
/// a pool thread runs them. Returns false if anything panicked, caught or not.
fn exercise(bytes: Vec<u8>) -> bool {
    static HOOK: Once = Once::new();
    HOOK.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            PANICS.set(PANICS.get() + 1);
            previous(info);
        }));
    });
    let before = PANICS.get();
    fn failed<T>(r: &Result<T, CoreError>) -> bool {
        matches!(r, Err(CoreError::Failed { .. }))
    }
    let doc = match open(bytes) {
        Ok(doc) => doc,
        Err(error) => return !matches!(error, CoreError::Failed { .. }) && PANICS.get() == before,
    };
    let mut ok = !failed(&doc.0.outline());
    let w = doc.worker();
    for (page, info) in doc.infos().iter().enumerate() {
        let page = page as u32;
        ok &= !failed(&doc.0.links(page));
        match w.0.borrow_mut().text(page) {
            Ok(Some(text)) => {
                let _ = text.hit(100.0, 100.0, true);
                let _ = text.quads(0, 64);
            }
            Ok(None) => ok = false,
            Err(_) => ok = false,
        }
        let scale = 256.0 / info.width.max(info.height).max(1.0);
        let mut pixels = vec![0; 256 * 256 * 4];
        ok &= w.0.borrow_mut().render(&tile(page, RENDER_NIGHT, scale, 0.0, 0.0, 256, 256), &mut pixels).is_ok();
    }
    ok && PANICS.get() == before
}

#[test]
fn truncated_and_corrupted_samples_never_panic() {
    let sample = sample();
    let mut failures = Vec::new();
    for pct in 1..100 {
        let cut = sample.len() * pct / 100;
        if !exercise(sample[..cut].to_vec()) {
            failures.push(format!("truncated at {pct}%"));
        }
    }
    let mut rng = Rng(0xC0FF_EE12_3456_789B);
    for i in 0..500 {
        let mut bytes = sample.clone();
        for _ in 0..1 + rng.below(8) {
            let at = rng.below(bytes.len() as u64) as usize;
            bytes[at] = rng.next() as u8;
        }
        if !exercise(bytes) {
            failures.push(format!("byte flip mutant {i}"));
        }
    }
    assert!(failures.is_empty(), "caught panics: {failures:?}");
}

fn adversarial() -> Vec<(&'static str, Vec<u8>)> {
    let mut cases = Vec::new();
    let page_with = |b: &mut PdfBuilder, tree: u32, resources: &str, content: &[u8]| {
        let c = b.stream("", content);
        b.add(format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 200 200] /Resources {resources} /Contents {c} 0 R >>"))
    };
    let finish = |mut b: PdfBuilder, catalog: u32, tree: u32, page: u32, extra: &str| {
        b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
        b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R {extra} >>"));
        b.finish(catalog, "")
    };

    // A 300-deep chain of forms, each drawing the next.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let forms: Vec<u32> = (0..300).map(|_| b.reserve()).collect();
    for (i, &f) in forms.iter().enumerate() {
        let (res, body) = match forms.get(i + 1) {
            Some(next) => (format!("/Resources << /XObject << /X {next} 0 R >> >>"), "0 0 5 5 re f /X Do".to_string()),
            None => (String::new(), "0 0 5 5 re f".to_string()),
        };
        b.set(f, format!("<< /Type /XObject /Subtype /Form /BBox [0 0 200 200] {res} /Length {} >>\nstream\n{body}\nendstream", body.len()));
    }
    let page = page_with(&mut b, tree, &format!("<< /XObject << /X {} 0 R >> >>", forms[0]), b"/X Do");
    cases.push(("300-deep form chain", finish(b, catalog, tree, page, "")));

    // A form that draws itself.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let f = b.reserve();
    let body = "0 0 5 5 re f /Me Do";
    b.set(f, format!(
        "<< /Type /XObject /Subtype /Form /BBox [0 0 200 200] /Resources << /XObject << /Me {f} 0 R >> >> /Length {} >>\nstream\n{body}\nendstream",
        body.len()
    ));
    let page = page_with(&mut b, tree, &format!("<< /XObject << /Me {f} 0 R >> >>"), b"/Me Do");
    cases.push(("self-referencing form", finish(b, catalog, tree, page, "")));

    // 100 000 nested `q`, then as many `Q`.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let mut content = "q ".repeat(100_000).into_bytes();
    content.extend_from_slice(b"BT /F1 12 Tf 10 10 Td (deep) Tj ET 0 0 10 10 re f ");
    content.extend_from_slice("Q ".repeat(100_000).as_bytes());
    let font = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>");
    let page = page_with(&mut b, tree, &format!("<< /Font << /F1 {font} 0 R >> >>"), &content);
    cases.push(("100k nested q", finish(b, catalog, tree, page, "")));

    // 200 000 nested arrays as an operand.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let mut content = "[".repeat(200_000).into_bytes();
    content.extend_from_slice("]".repeat(200_000).as_bytes());
    content.extend_from_slice(b" 0 d 0 0 10 10 re f");
    let page = page_with(&mut b, tree, "<< >>", &content);
    cases.push(("200k nested arrays", finish(b, catalog, tree, page, "")));

    // An outline item that is its own first child and next sibling.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let page = page_with(&mut b, tree, "<< >>", b"");
    let item = b.reserve();
    let outlines = b.add(format!("<< /First {item} 0 R /Last {item} 0 R >>"));
    b.set(item, format!("<< /Title (Loop) /Parent {outlines} 0 R /First {item} 0 R /Next {item} 0 R /Dest [{page} 0 R /Fit] >>"));
    cases.push(("outline self-loop", finish(b, catalog, tree, page, &format!("/Outlines {outlines} 0 R"))));

    // A name tree whose kid is its own root, plus a link that looks a name up in it.
    let mut b = PdfBuilder::new();
    let (catalog, tree) = (b.reserve(), b.reserve());
    let root = b.reserve();
    b.set(root, format!("<< /Kids [{root} 0 R] /Names [(a) [0 /Fit]] >>"));
    let annot = b.add("<< /Type /Annot /Subtype /Link /Rect [0 0 10 10] /A << /S /GoTo /D (missing) >> >>");
    let c = b.stream("", b"");
    let page = b.add(format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 200 200] /Contents {c} 0 R /Annots [{annot} 0 R] >>"));
    cases.push(("name-tree loop", finish(b, catalog, tree, page, &format!("/Names << /Dests {root} 0 R >>"))));

    // A page tree whose kid is its parent.
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let c = b.stream("", b"0 0 10 10 re f");
    let page = b.add(format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 200 200] /Contents {c} 0 R >>"));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R {tree} 0 R] /Count 99999999 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    cases.push(("page-tree cycle", b.finish(catalog, "")));
    cases
}

#[test]
fn adversarial_files_on_a_256_kib_stack() {
    let cases = adversarial();
    let results = std::thread::Builder::new()
        .stack_size(256 << 10)
        .spawn(move || cases.into_iter().map(|(name, bytes)| (name, exercise(bytes))).collect::<Vec<_>>())
        .unwrap()
        .join()
        .expect("no stack overflow");
    for (name, ok) in results {
        assert!(ok, "{name}: caught panic");
    }
    // The loops above terminate with something sensible.
    let cases = adversarial();
    let outline_loop = open(cases.iter().find(|c| c.0 == "outline self-loop").unwrap().1.clone()).unwrap();
    assert_eq!(outline_loop.outline().len(), 1);
    let tree = outline_loop.0.outline().unwrap();
    assert!(tree.len() == 1 && tree[0].children.is_empty(), "{tree:?}");
    let name_loop = open(cases.iter().find(|c| c.0 == "name-tree loop").unwrap().1.clone()).unwrap();
    assert_eq!(name_loop.links(0)[0].link.action.kind, ACTION_OTHER);
    assert_eq!(name_loop.0.links(0).unwrap()[0].action, Action::Unsupported);
}
