mod support;

use nightpdf_core::*;
use support::pdf::PdfBuilder;
use support::*;

/// Opens `bytes` and, if that works, exercises every entry point on every page. Returns false
/// if any call reported a caught panic.
fn exercise(bytes: Vec<u8>) -> bool {
    let doc = match open(bytes) {
        Ok(doc) => doc,
        Err(code) => return code != NPC_ERR_PANIC,
    };
    let mut ok = true;
    let infos = doc.infos();
    let mut outline = unsafe { std::mem::zeroed::<npc_outline>() };
    ok &= unsafe { npc_doc_outline(doc.0, &mut outline) } != NPC_ERR_PANIC;
    unsafe { npc_blob_free(outline.blob) };
    let w = doc.worker();
    for (page, info) in infos.iter().enumerate() {
        let page = page as u32;
        let mut links = unsafe { std::mem::zeroed::<npc_links>() };
        ok &= unsafe { npc_doc_links(doc.0, page, &mut links) } != NPC_ERR_PANIC;
        unsafe { npc_blob_free(links.blob) };
        let mut err = 0;
        let text = unsafe { npc_text_extract(w.0, page, &mut err) };
        ok &= err != NPC_ERR_PANIC;
        if !text.is_null() {
            let mut off = 0;
            ok &= unsafe { npc_text_hit(text, 100.0, 100.0, NPC_HIT_NEAREST, &mut off) } != NPC_ERR_PANIC;
            unsafe { npc_text_free(text) };
        }
        let scale = 256.0 / info.width.max(info.height).max(1.0);
        let t = tile(page, NPC_RENDER_NIGHT, scale, 0.0, 0.0, 256, 256);
        ok &= w.render(t).0 != NPC_ERR_PANIC;
    }
    ok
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
    let name_loop = open(cases.iter().find(|c| c.0 == "name-tree loop").unwrap().1.clone()).unwrap();
    assert_eq!(name_loop.links(0)[0].link.action.kind, NPC_ACTION_OTHER);
}
