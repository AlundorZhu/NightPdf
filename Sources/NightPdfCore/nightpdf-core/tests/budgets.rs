//! Byte budgets of the caches that would otherwise grow with pages read or scales drawn. Alone in
//! their own binary, away from the peak-RSS test in cache.rs.

mod support;

use nightpdf_core::*;
use support::pdf::PdfBuilder;
use support::*;

/// `pages` pages that all draw the same `content` stream: a small file whose decoded page content
/// is `pages` × `content.len()`, as each page decodes its own copy.
fn shared_content(pages: usize, content: &[u8]) -> Vec<u8> {
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let font = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    let stream = b.stream("", content);
    let ids: Vec<u32> = (0..pages)
        .map(|_| {
            b.add(format!(
                "<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 {font} 0 R >> >> /Contents {stream} 0 R >>"
            ))
        })
        .collect();
    let kids: Vec<String> = ids.iter().map(|id| format!("{id} 0 R")).collect();
    b.set(tree, format!("<< /Type /Pages /Kids [{}] /Count {} >>", kids.join(" "), ids.len()));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    b.finish(catalog, "")
}

#[test]
fn reading_every_page_keeps_decoded_content_within_budget() {
    // 400 pages × 128 KB = 50 MB of decoded content if the parse kept every page it read.
    let mut content = b"BT /F1 12 Tf 72 720 Td (Decoded content budget) Tj ET\n".to_vec();
    while content.len() < 128 << 10 {
        content.extend_from_slice(b"0.5 g 72 72 1 1 re f\n");
    }
    let doc = open(shared_content(400, &content)).unwrap();
    let (renderer, reader) = (doc.worker(), doc.worker());
    let mut most = 0;
    for page in 0..doc.page_count() {
        assert_eq!(renderer.render(tile(page, 0, 1.0, 0.0, 0.0, 64, 64)).0, OK);
        assert!(!reader.text(page).string().is_empty());
        most = most.max(testing::decoded_bytes(&doc.0));
    }
    assert!(most <= testing::DECODED_BUDGET, "decoded content reached {} KB", most >> 10);
    assert!(most > testing::DECODED_BUDGET / 2, "the budget was never approached: {} KB", most >> 10);
}

#[test]
fn many_glyph_sizes_keep_the_glyph_cache_within_budget() {
    // Each page shows the alphabet at two sizes no other page uses; unbounded, the cache would
    // keep every one (about 150 MB over these pages).
    let alphabet: String = (b'!'..=b'~').filter(|c| !b"()\\".contains(c)).map(char::from).collect();
    let pages: Vec<_> = (0..50)
        .map(|k| {
            let (a, b) = (20.0 + k as f64 * 2.0, 21.0 + k as f64 * 2.0);
            let mut text = String::new();
            for (row, size) in [a, b, a, b].into_iter().enumerate() {
                text += &support::pdf::text_content(4.0, 700.0 - 150.0 * row as f64, size, &alphabet);
                text += "\n";
            }
            support::pdf::PageSpec::new("", &text)
        })
        .collect();
    let doc = open(support::pdf::simple(&pages)).unwrap();
    for flags in [0, RENDER_EMBOLDEN] {
        let w = doc.worker();
        let (mut most, mut page_most, mut drops) = (0, 0, 0);
        for page in 0..doc.page_count() {
            let before = w.glyph_cache_bytes();
            assert_eq!(w.render(tile(page, flags, 1.0, 0.0, 0.0, 612, 792)).0, OK);
            let after = w.glyph_cache_bytes();
            // The budget is checked before each render: past it, the cache starts over.
            if before > testing::GLYPH_BUDGET {
                assert!(after < before, "page {page}: {} KB kept past the budget", before >> 10);
                drops += 1;
            }
            let added = if after < before { after } else { after - before };
            page_most = page_most.max(added);
            most = most.max(after);
        }
        assert!(drops > 0, "the glyph cache was never dropped");
        assert!(
            most <= testing::GLYPH_BUDGET + page_most,
            "glyph cache reached {} KB (one page adds up to {} KB)",
            most >> 10,
            page_most >> 10
        );
    }
}
