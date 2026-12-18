mod support;

use support::pdf::PdfBuilder;
use support::*;

fn golden(page: u32) -> String {
    let path = format!("{}/tests/golden/sample-p{page}.txt", env!("CARGO_MANIFEST_DIR"));
    std::fs::read_to_string(&path).expect(&path)
}

#[test]
fn sample_pages_equal_their_golden_text() {
    let doc = open(sample()).unwrap();
    let w = doc.worker();
    for page in 1..=7 {
        let text = w.text(page).string();
        let expected = golden(page);
        if text != expected {
            let at = text.chars().zip(expected.chars()).position(|(a, b)| a != b).unwrap_or(text.len().min(expected.len()));
            let ctx = |s: &str| s.chars().skip(at.saturating_sub(40)).take(80).collect::<String>();
            panic!("page {page} differs at char {at}:\ngot     : {:?}\nexpected: {:?}", ctx(&text), ctx(&expected));
        }
    }
}

#[test]
fn sample_toc_keeps_reading_order() {
    let doc = open(sample()).unwrap();
    let text = doc.worker().text(0).string();
    let background = text.find("5.1 Mitigation Measures").expect("5.1 Mitigation Measures");
    let motivation = text.find("5.2 Unavoidable Adverse Impacts").expect("5.2 Unavoidable Adverse Impacts");
    assert!(background < motivation);
}

#[test]
fn offsets_lines_and_characters_are_consistent() {
    let doc = open(sample()).unwrap();
    let w = doc.worker();
    for page in 0..doc.page_count() {
        let t = w.text(page);
        let (units, items, lines) = (t.utf16(), t.items(), t.lines());
        assert!(!units.contains(&0xFFFD), "page {page} has U+FFFD");
        let mut next = 0;
        for it in &items {
            assert_eq!(it.utf16_start, next, "page {page}: offsets not consecutive");
            assert!(it.utf16_len == 1 || it.utf16_len == 2);
            next += it.utf16_len as u32;
        }
        assert_eq!(next as usize, units.len());
        let mut first = 0;
        for (i, l) in lines.iter().enumerate() {
            assert_eq!(l.item_first, first);
            for it in &items[l.item_first as usize..(l.item_first + l.item_count) as usize] {
                assert_eq!(it.line as usize, i);
            }
            first += l.item_count;
        }
        assert_eq!(first as usize, items.len());
        for it in &items {
            let ch = units[it.utf16_start as usize];
            assert_eq!(ch == u16::from(b'\n'), it.flags as u32 & ITEM_NEWLINE != 0);
        }
    }
}

fn find(t: &Text, needle: &str) -> (u32, u32) {
    let s = t.utf16();
    let n: Vec<u16> = needle.encode_utf16().collect();
    let at = s.windows(n.len()).position(|w| w == n.as_slice()).expect(needle) as u32;
    (at, at + n.len() as u32)
}

#[test]
fn lorem_ipsum_rect() {
    let doc = open(sample()).unwrap();
    let t = doc.worker().text(1);
    let (s, e) = find(&t, "The management");
    let rects = t.rects(s, e);
    assert_eq!(rects.len(), 1);
    let (x0, y0, x1, y1) = quad_bounds(&rects[0]);
    // (108.0, 630.7, 190.9, 642.4). Glyph boxes use fixed ascent/descent, so y is ±0.6.
    for (got, want, tol) in [(x0, 108.0, 0.1), (x1, 190.9, 0.1), (y0, 630.7, 0.6), (y1, 642.4, 0.65)] {
        assert!((got - want).abs() <= tol, "{rects:?}");
    }
}

#[test]
fn drag_selection_gives_the_lines_between_the_points() {
    let doc = open(sample()).unwrap();
    let t = doc.worker().text(1);
    let a = t.hit(150.0, 623.0, true).unwrap();
    let b = t.hit(300.0, 595.0, true).unwrap();
    assert_eq!(
        t.substring(a, b),
        "LCS Fishery, are not likely to have significant adverse ecological impacts to\ntarget and non-target species. All issues considered are either predicted to result in neutral or\npositive ecological impacts. The preferred alter"
    );
    // Line rects: (147.4,617,513.3,628.6), (72,603.2,519.9,614.8), (72,589.4,301.8,601).
    let rects = t.rects(a, b);
    assert_eq!(rects.len(), 3);
    let expected = [(147.4, 513.3), (72.0, 519.9), (72.0, 301.8)];
    for (q, (x0, x1)) in rects.iter().zip(expected) {
        let b = quad_bounds(q);
        assert!((b.0 - x0).abs() < 0.15 && (b.2 - x1).abs() < 0.15, "{b:?} vs {x0} {x1}");
    }
}

#[test]
fn hit_word_and_line() {
    let doc = open(sample()).unwrap();
    let t = doc.worker().text(1);
    let (s, e) = find(&t, "management");
    // Inside the m of "management": the caret goes before or after it by its mid-point.
    let items = t.items();
    let l = items[s as usize].quad;
    let (lx0, ly0, lx1, ly1) = quad_bounds(&l);
    let (cy, quarter) = ((ly0 + ly1) / 2.0, (lx1 - lx0) / 4.0);
    assert_eq!(t.hit(lx0 + quarter, cy, false), Ok(s));
    assert_eq!(t.hit(lx1 - quarter, cy, false), Ok(s + 1));
    // Nothing under a point in the margin, unless the nearest item is asked for.
    assert_eq!(t.hit(20.0, 20.0, false), Err(()));
    assert!(t.hit(20.0, 20.0, true).is_ok());

    assert_eq!(t.word(s + 2), (s, e));
    assert_eq!(t.substring(t.word(e).0, t.word(e).1), " ");
    let (ls, le) = t.line_range(0);
    assert_eq!(t.substring(ls, le), "5.0 MITIGATION AND UNAVOIDABLE IMPACTS");
    let (ls, le) = t.line_range(s + 2);
    assert!(t.substring(ls, le).starts_with("The management measures"));
    assert!(t.substring(ls, le).ends_with("Allowing"));
    // Empty or reversed ranges have no rects.
    assert!(t.rects(5, 5).is_empty());
    assert!(t.rects(9, 3).is_empty());
}

#[test]
fn an_empty_page_has_no_text_and_no_hits() {
    let doc = open(support::pdf::simple(&[support::pdf::PageSpec::new("", "")])).unwrap();
    let t = doc.worker().text(0);
    assert!(t.utf16().is_empty() && t.items().is_empty() && t.lines().is_empty());
    assert_eq!(t.string(), "");
    assert_eq!(t.hit(10.0, 10.0, true), Err(()));
    assert_eq!(t.word(0), (0, 0));
    assert_eq!(t.line_range(3), (0, 0));
    assert!(t.rects(0, 10).is_empty());
}

/// A Helvetica font with 500-unit widths for every code, glyph names that carry no Unicode for
/// 0x41–0x43, and a ToUnicode CMap that maps space, a–z and the given codes (hex → UTF-16BE hex).
fn font_with_cmap(b: &mut PdfBuilder, maps: &[(&str, &str)]) -> u32 {
    let mut cmap = String::from(
        "/CIDInit /ProcSet findresource begin 12 dict begin begincmap /CMapName /Test def\n1 begincodespacerange <00> <FF> endcodespacerange\n",
    );
    cmap += &format!("{} beginbfchar\n<20> <0020>\n", maps.len() + 1);
    for (code, uni) in maps {
        cmap += &format!("<{code}> <{uni}>\n");
    }
    cmap += "endbfchar\n1 beginbfrange <61> <7A> <0061> endbfrange\nendcmap CMapName currentdict /CMap defineresource pop end end";
    let cmap = b.stream("", cmap.as_bytes());
    let widths = vec!["500"; 256].join(" ");
    b.add(format!(
        "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /FirstChar 0 /LastChar 255 /Widths [{widths}] /Encoding << /Differences [65 /g65 /g66 /g67] >> /ToUnicode {cmap} 0 R >>"
    ))
}

fn one_page(content: &str, font_maps: &[(&str, &str)]) -> Vec<u8> {
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let f1 = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    let f2 = font_with_cmap(&mut b, font_maps);
    let contents = b.stream("", content.as_bytes());
    let page = b.add(format!(
        "<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 {f1} 0 R /F2 {f2} 0 R >> >> /Contents {contents} 0 R >>"
    ));
    b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R >>"));
    b.finish(catalog, "")
}

#[test]
fn whitespace_runs_and_tabs_collapse_to_one_space() {
    let pdf = one_page("BT /F2 12 Tf 72 700 Td (mono  spaced\ttab) Tj ET", &[("09", "0009")]);
    let doc = open(pdf).unwrap();
    let t = doc.worker().text(0);
    assert_eq!(t.string(), "mono spaced tab");
    // The collapsed space spans both original spaces.
    let items = t.items();
    let space = items[4].quad;
    let (x0, _, x1, _) = quad_bounds(&space);
    assert!((x1 - x0 - 12.0).abs() < 0.01, "two 6 pt spaces: {space:?}");
}

#[test]
fn whitespace_at_line_ends_is_dropped() {
    // "night " and " vision" on two lines, then a line of spaces only, then "  goggles  ".
    let content = "BT /F1 12 Tf 72 700 Td (night ) Tj 0 -14 Td ( vision) Tj 0 -14 Td (   ) Tj 0 -14 Td (  goggles  ) Tj ET";
    let doc = open(one_page(content, &[])).unwrap();
    let t = doc.worker().text(0);
    let text = t.string();
    assert_eq!(text, "night\nvision\ngoggles");
    // Search reads line breaks as spaces (same length): never a double space.
    assert_eq!(text.replace('\n', " "), "night vision goggles");
    let (items, lines) = (t.items(), t.lines());
    assert_eq!(lines.len(), 3);
    assert_eq!(items.iter().filter(|it| it.flags as u32 & ITEM_NEWLINE != 0).count(), 2);
    // The line break sits at the end of "night", not of the dropped space.
    let t_box = quad_bounds(&items[4].quad);
    let newline = quad_bounds(&items[5].quad);
    assert!((newline.0 - t_box.2).abs() < 0.01, "{newline:?} after {t_box:?}");
    // "vision" starts its line.
    assert_eq!(items[6].line, 1);
    assert_eq!(t.substring(items[6].utf16_start, items[6].utf16_start + 6), "vision");
}

#[test]
fn surrogate_pairs_ligatures_unmapped_and_invisible_text() {
    // A → U+1D400 (a surrogate pair), B → U+FB01 "ﬁ"; C has no mapping at all.
    let content = "BT /F2 12 Tf 72 700 Td (AxByCz) Tj ET BT 3 Tr /F1 12 Tf 72 600 Td (ocr) Tj ET";
    let pdf = one_page(content, &[("41", "D835DC00"), ("42", "FB01")]);
    let doc = open(pdf).unwrap();
    let t = doc.worker().text(0);
    // The dropped glyph leaves a half-em gap, which reads as a word break.
    assert_eq!(t.string(), "\u{1D400}xfiy z\nocr");
    let items = t.items();
    assert_eq!(items[0].utf16_len, 2);
    assert_eq!(items[1].utf16_start, 2);
    // "fi" shares the ligature's box evenly.
    let (f, i) = (quad_bounds(&items[2].quad), quad_bounds(&items[3].quad));
    assert!((f.2 - i.0).abs() < 1e-3);
    assert!(((f.2 - f.0) - (i.2 - i.0)).abs() < 1e-3);
    let ocr = &items[items.len() - 3..];
    assert!(ocr.iter().all(|it| it.flags as u32 & ITEM_INVISIBLE != 0));
    assert!(items[0].flags as u32 & ITEM_INVISIBLE == 0);
}

#[test]
fn words_with_apostrophes_and_punctuation() {
    let pdf = one_page("BT /F1 12 Tf 72 700 Td (don't stop, 'quoted') Tj ET", &[]);
    let doc = open(pdf).unwrap();
    let t = doc.worker().text(0);
    assert_eq!(t.string(), "don't stop, 'quoted'");
    let word = |o| {
        let (s, e) = t.word(o);
        t.substring(s, e)
    };
    assert_eq!(word(1), "don't");
    assert_eq!(word(6), "stop");
    assert_eq!(word(10), ",");
    assert_eq!(word(12), "'");
    assert_eq!(word(14), "quoted");
}

#[test]
fn rotated_text_gives_rotated_quads() {
    let pdf = one_page("BT /F1 12 Tf 0.7071 0.7071 -0.7071 0.7071 200 200 Tm (diagonal) Tj ET", &[]);
    let doc = open(pdf).unwrap();
    let t = doc.worker().text(0);
    assert_eq!(t.string(), "diagonal");
    let rects = t.rects(0, 8);
    assert_eq!(rects.len(), 1);
    let q = rects[0];
    // bl → br runs along the 45° baseline.
    assert!(((q.y1 - q.y0) - (q.x1 - q.x0)).abs() < 0.01, "{q:?}");
    assert!(q.x1 - q.x0 > 20.0);
}

/// The text of large.pdf pages 0…199, recorded into `$NIGHTPDF_LARGE_GOLDEN/NNNN.txt`. large.pdf
/// is generated and gitignored, so this is opt-in.
#[test]
#[ignore]
fn large_pdf_equals_its_golden_text() {
    let dir = std::env::var("NIGHTPDF_LARGE_GOLDEN").expect("set NIGHTPDF_LARGE_GOLDEN to the golden directory");
    let doc = open(std::fs::read(assets().join("large.pdf")).expect("Tests/Assets/large.pdf")).unwrap();
    let w = doc.worker();
    let mut checked = 0;
    for page in 0..200u32.min(doc.page_count()) {
        let path = format!("{dir}/{page:04}.txt");
        let expected = std::fs::read_to_string(&path).expect(&path);
        assert_eq!(w.text(page).string(), expected, "large.pdf page {page}");
        checked += 1;
    }
    assert_eq!(checked, 200);
}
