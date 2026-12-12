mod support;

use nightpdf_core::*;
use support::pdf::PdfBuilder;
use support::*;

/// PDFKit's links on sample.pdf (scratch script over TestAssets/sample.pdf): page, rect, then
/// either (target page, x, y) or a URL.
const SAMPLE_LINKS: [(u32, [f32; 4], Result<(i32, f32, f32), &str>); 16] = [
    (0, [71.00, 538.75, 158.53, 548.32], Ok((1, 72.000, 720.000))),
    (0, [87.37, 523.08, 171.30, 534.77], Ok((1, 72.000, 301.474))),
    (0, [87.37, 511.66, 166.57, 521.10], Ok((2, 72.000, 393.572))),
    (0, [71.00, 487.20, 132.46, 496.76], Ok((3, 72.000, 582.087))),
    (0, [87.37, 473.65, 147.69, 483.22], Ok((4, 72.000, 637.458))),
    (0, [71.00, 447.07, 129.85, 458.76], Ok((5, 72.000, 720.000))),
    (0, [71.00, 424.73, 149.37, 434.30], Ok((6, 72.000, 514.341))),
    (0, [212.93, 409.06, 220.38, 420.75], Ok((5, 72.000, 720.000))),
    (0, [261.68, 409.06, 269.13, 420.75], Ok((5, 220.530, 605.499))),
    (0, [431.78, 409.06, 439.23, 420.75], Ok((6, 72.000, 514.341))),
    (0, [485.65, 409.06, 541.00, 420.75], Err("https://www.apple.com")),
    (0, [71.00, 397.63, 90.88, 407.20], Err("https://www.apple.com")),
    (1, [534.27, 315.74, 541.00, 328.95], Ok((1, 88.588, 84.117))),
    (1, [240.73, 68.88, 247.33, 81.83], Ok((6, 72.000, 514.341))),
    (6, [144.88, 471.06, 205.69, 482.75], Ok((1, 72.000, 720.000))),
    (6, [308.41, 471.06, 315.86, 482.75], Ok((5, 220.530, 605.499))),
];

#[test]
fn sample_links_match_pdfkit() {
    let doc = open(sample()).unwrap();
    let mut all = Vec::new();
    for page in 0..doc.page_count() {
        for l in doc.links(page) {
            all.push((page, l));
        }
    }
    assert_eq!(all.len(), SAMPLE_LINKS.len());
    for ((page, l), (want_page, rect, target)) in all.iter().zip(SAMPLE_LINKS) {
        assert_eq!(*page, want_page);
        let r = l.link.rect;
        for (got, want) in [r.x0, r.y0, r.x1, r.y1].iter().zip(rect) {
            assert!((got - want).abs() <= 0.1, "{l:?} vs {rect:?}");
        }
        assert!(l.quads.is_empty());
        let a = l.link.action;
        match target {
            Ok((p, x, y)) => {
                assert_eq!(a.kind, NPC_ACTION_GOTO);
                assert_eq!(a.dest.page, p);
                assert_eq!(a.dest.fit, NPC_FIT_XYZ);
                assert_eq!(a.dest.flags as u32, NPC_DEST_HAS_LEFT | NPC_DEST_HAS_TOP);
                assert!((a.dest.left - x).abs() < 0.01 && (a.dest.top - y).abs() < 0.01, "{a:?}");
            }
            Err(uri) => {
                assert_eq!(a.kind, NPC_ACTION_URI);
                assert_eq!(l.uri, uri);
            }
        }
    }
}

#[test]
fn sample_outline_matches_pdfkit() {
    let doc = open(sample()).unwrap();
    let expected = [
        (0, "Introduction", true, 1, 72.000, 720.000),
        (1, "Background", false, 1, 72.000, 301.474),
        (1, "Motivation", false, 2, 72.000, 393.572),
        (0, "Method", true, 3, 72.000, 582.087),
        (1, "Details", false, 4, 72.000, 637.458),
        (0, "Figures", false, 5, 72.000, 720.000),
        (0, "Conclusion", false, 6, 72.000, 514.341),
    ];
    let outline = doc.outline();
    assert_eq!(outline.len(), expected.len());
    for ((item, title), (depth, t, open, page, x, y)) in outline.iter().zip(expected) {
        assert_eq!((item.depth, title.as_str(), item.has_title, item.is_open == 1), (depth, t, 1, open));
        assert_eq!(item.action.kind, NPC_ACTION_GOTO);
        let d = item.action.dest;
        assert_eq!(d.page, page);
        assert!((d.left - x).abs() < 0.01 && (d.top - y).abs() < 0.01, "{title}: {d:?}");
    }
}

#[test]
fn pages_without_links_and_bad_arguments() {
    let doc = open(sample()).unwrap();
    let mut out = unsafe { std::mem::zeroed::<npc_links>() };
    assert_eq!(unsafe { npc_doc_links(doc.0, 3, &mut out) }, NPC_OK);
    assert_eq!(out.count, 0);
    assert!(out.links.is_null() && out.blob.is_null());
    assert_eq!(unsafe { npc_doc_links(doc.0, 9, &mut out) }, NPC_ERR_PAGE_RANGE);
    assert_eq!(unsafe { npc_doc_links(std::ptr::null(), 0, &mut out) }, NPC_ERR_ARGUMENT);
    assert_eq!(unsafe { npc_doc_links(doc.0, 0, std::ptr::null_mut()) }, NPC_ERR_ARGUMENT);
    let mut outline = unsafe { std::mem::zeroed::<npc_outline>() };
    assert_eq!(unsafe { npc_doc_outline(std::ptr::null(), &mut outline) }, NPC_ERR_ARGUMENT);
    let plain = open(support::pdf::simple(&[support::pdf::PageSpec::new("", "")])).unwrap();
    assert!(plain.outline().is_empty());
}

fn utf16be_hex(s: &str) -> String {
    let mut hex = String::from("FEFF");
    for u in s.encode_utf16() {
        hex += &format!("{u:04X}");
    }
    hex
}

/// Every destination type, a `/Dests` dict with `/D`, a two-level `/Names` tree with a dangling
/// entry and a `/Kids` loop, UTF-16 and PDFDocEncoding titles, a closed node and an outline cycle.
fn nav_fixture() -> Vec<u8> {
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let pages: Vec<u32> = (0..4).map(|_| b.reserve()).collect();
    let p = |i: usize| format!("{} 0 R", pages[i]);
    let annots: Vec<String> = vec![
        format!("/Rect [72 686 200 702] /Dest [{} /FitH 500]", p(2)),
        "/Rect [200 702 72 686] /Dest /chap2".into(),
        "/Rect [0 0 10 10] /A << /S /GoTo /D (sec.deep) >>".into(),
        "/Rect [0 0 10 10] /A << /S /URI /URI (https://example.com/a?b=1) >>".into(),
        "/Rect [0 0 10 10] /A << /S /Named /N /NextPage >>".into(),
        format!(
            "/Rect [72 620 300 650] /QuadPoints [72 650 300 650 72 640 300 640 72 630 300 630 72 620 300 620] /Dest [{} /FitR 70 550 300 730]",
            p(3)
        ),
        "/Rect [0 0 10 10] /A << /S /GoToR /F (other.pdf) /D [0 /Fit] >>".into(),
        "/Rect [0 0 10 10] /Dest (missing-name)".into(),
        format!("/Rect [0 0 10 10] /F 2 /Dest [{} /Fit]", p(1)),
        "/Rect [0 0 10 10]".into(),
        "/Rect [0 0 10 10] /A << /S /Launch /F (calc.app) >>".into(),
        "/Rect [0 0 10 10] /A << /S /Named /N /Weird >>".into(),
        format!("/Rect [0 0 10 10] /Dest [{} /XYZ null 700 0]", p(1)),
        "/Rect [0 0 10 10] /Dest [2 /XYZ 10 20 0]".into(),
        format!("/Rect [0 0 10 10] /Dest [{} /FitV 33]", p(0)),
        format!("/Rect [0 0 10 10] /Dest [{} /FitBV 44]", p(0)),
        format!("/Rect [0 0 10 10] /Dest [{} /FitB]", p(0)),
        "/Rect [0 0 10 10] /Dest [99 /Fit]".into(),
        "/Rect [0 0 10 10] /A << /S /GoTo /D (alpha) >>".into(),
        "/Rect [0 0 10 10] /A << /S /GoTo /D /beta >>".into(),
        "/Rect [0 0 10 10] /A << /S /GoTo /D (dangling) >>".into(),
        "/Rect [0 0 10 10] /A << /S /GoTo /D (zed) >>".into(),
        "/Rect [0 0 10 10] /A << /S /JavaScript /JS (app.alert(1)) >>".into(),
    ];
    let mut annot_ids: Vec<String> =
        annots.iter().map(|a| format!("{} 0 R", b.add(format!("<< /Type /Annot /Subtype /Link {a} >>")))).collect();
    annot_ids.insert(3, format!("{} 0 R", b.add("<< /Type /Annot /Subtype /Square /Rect [0 0 5 5] >>")));
    let contents = b.stream("", b"");
    for (i, &id) in pages.iter().enumerate() {
        let extra = if i == 0 { format!("/Annots [{}]", annot_ids.join(" ")) } else { String::new() };
        b.set(id, format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 612 792] /Contents {contents} 0 R {extra} >>"));
    }
    b.set(tree, format!("<< /Type /Pages /Kids [{}] /Count 4 >>", (0..4).map(p).collect::<Vec<_>>().join(" ")));

    let deep = b.add(format!("[{} /FitBH 300]", p(3)));
    let zed = b.add(format!("[{} /Fit]", p(2)));
    let names_root = b.reserve();
    let kid1 = b.add(format!("<< /Names [(alpha) [{} /XYZ 1 2 null] (beta) << /D [{} /Fit] >> (dangling) 999 0 R] >>", p(0), p(1)));
    let kid2 = b.add(format!("<< /Names [(zed) {zed} 0 R (sec.deep) {deep} 0 R] /Kids [{names_root} 0 R] >>"));
    b.set(names_root, format!("<< /Kids [{kid1} 0 R {kid2} 0 R] >>"));

    let outlines = b.reserve();
    let o: Vec<u32> = (0..6).map(|_| b.reserve()).collect();
    let r = |i: usize| format!("{} 0 R", o[i]);
    b.set(o[0], format!(
        "<< /Title <{}> /Parent {outlines} 0 R /Count 2 /Dest [{} /XYZ 0 792 null] /First {} /Last {} /Next {} >>",
        utf16be_hex("Über Kapitel ✓ 日本"), p(0), r(1), r(2), r(4)
    ));
    // PDFDocEncoding: 0x93 is "ﬁ", 0x84 an em dash.
    let mut o1 = format!("<< /Title (PDFDoc ").into_bytes();
    o1.extend_from_slice(b"\x93nal \x84 dash)");
    o1.extend_from_slice(format!(" /Parent {} /A << /S /GoTo /D /beta >> /Next {} >>", r(0), r(2)).as_bytes());
    b.set(o[1], o1);
    b.set(o[2], format!("<< /Title (Closed with kids) /Parent {} /Count -1 /Dest (sec.deep) /First {} /Last {} >>", r(0), r(3), r(3)));
    b.set(o[3], format!("<< /Title (Grandchild URI) /Parent {} /A << /S /URI /URI (https://example.org) >> >>", r(2)));
    b.set(o[4], format!("<< /Parent {outlines} 0 R /A << /S /Named /N /LastPage >> /Next {} >>", r(5)));
    b.set(o[5], format!("<< /Title (No destination) /Parent {outlines} 0 R /Next {} >>", r(0)));
    b.set(outlines, format!("<< /Type /Outlines /First {} /Last {} /Count 4 >>", r(0), r(5)));

    let dests = b.add(format!("<< /chap2 << /D [{} /Fit] >> >>", p(1)));
    b.set(
        catalog,
        format!("<< /Type /Catalog /Pages {tree} 0 R /Dests {dests} 0 R /Names << /Dests {names_root} 0 R >> /Outlines {outlines} 0 R >>"),
    );
    b.finish(catalog, "")
}

fn goto(page: i32, fit: u8, left: Option<f32>, top: Option<f32>) -> npc_action {
    let flags = left.map_or(0, |_| NPC_DEST_HAS_LEFT) | top.map_or(0, |_| NPC_DEST_HAS_TOP);
    npc_action {
        kind: NPC_ACTION_GOTO,
        dest: npc_dest { page, fit, flags: flags as u8, reserved: 0, left: left.unwrap_or(0.0), top: top.unwrap_or(0.0) },
        ..Default::default()
    }
}

fn kind(kind: u8) -> npc_action {
    npc_action { kind, dest: npc_dest { page: -1, ..Default::default() }, ..Default::default() }
}

#[test]
fn generated_links_cover_every_destination_and_action() {
    let doc = open(nav_fixture()).unwrap();
    let links = doc.links(0);
    let actions: Vec<npc_action> =
        links.iter().map(|l| npc_action { str_off: 0, str_len: 0, ..l.link.action }).collect();
    let named = |n| npc_action { named: n, ..kind(NPC_ACTION_NAMED) };
    let expected = vec![
        goto(2, NPC_FIT_H, None, Some(500.0)),
        goto(1, NPC_FIT_FIT, None, None),
        goto(3, NPC_FIT_BH, None, Some(300.0)),
        kind(NPC_ACTION_URI),
        named(NPC_NAMED_NEXT),
        goto(3, NPC_FIT_R, Some(70.0), Some(730.0)),
        kind(NPC_ACTION_OTHER), // GoToR
        kind(NPC_ACTION_OTHER), // unknown name
        // (hidden link skipped)
        kind(NPC_ACTION_NONE),
        kind(NPC_ACTION_OTHER), // Launch
        kind(NPC_ACTION_OTHER), // unknown named action
        goto(1, NPC_FIT_XYZ, None, Some(700.0)),
        goto(2, NPC_FIT_XYZ, Some(10.0), Some(20.0)),
        goto(0, NPC_FIT_V, Some(33.0), None),
        goto(0, NPC_FIT_BV, Some(44.0), None),
        goto(0, NPC_FIT_B, None, None),
        kind(NPC_ACTION_OTHER), // page index out of range
        goto(0, NPC_FIT_XYZ, Some(1.0), Some(2.0)),
        goto(1, NPC_FIT_FIT, None, None),
        kind(NPC_ACTION_OTHER), // dangling name-tree entry
        goto(2, NPC_FIT_FIT, None, None),
        kind(NPC_ACTION_OTHER), // JavaScript
    ];
    assert_eq!(actions.len(), expected.len());
    for (i, (got, want)) in actions.iter().zip(&expected).enumerate() {
        assert_eq!(got, want, "link {i}");
    }
    assert_eq!(links[3].uri, "https://example.com/a?b=1");
    // The reversed /Rect is normalised.
    let r = links[1].link.rect;
    assert_eq!([r.x0, r.y0, r.x1, r.y1], [72.0, 686.0, 200.0, 702.0]);
    // QuadPoints in Acrobat's order (tl tr bl br) come out bl br tr tl.
    let q = &links[5].quads;
    assert_eq!(q.len(), 2);
    assert_eq!([q[0].x0, q[0].y0, q[0].x1, q[0].y1, q[0].x2, q[0].y2, q[0].x3, q[0].y3], [
        72.0, 640.0, 300.0, 640.0, 300.0, 650.0, 72.0, 650.0
    ]);
    assert_eq!([q[1].x0, q[1].y0, q[1].x2, q[1].y2], [72.0, 620.0, 300.0, 630.0]);
}

#[test]
fn generated_outline_walks_titles_nesting_and_cycles() {
    let doc = open(nav_fixture()).unwrap();
    let outline = doc.outline();
    let got: Vec<(u32, &str, u8, bool)> =
        outline.iter().map(|(it, t)| (it.depth, t.as_str(), it.has_title, it.is_open == 1)).collect();
    assert_eq!(got, vec![
        (0, "Über Kapitel ✓ 日本", 1, true),
        (1, "PDFDoc ﬁnal — dash", 1, false),
        (1, "Closed with kids", 1, false),
        (2, "Grandchild URI", 1, false),
        (0, "", 0, false),
        (0, "No destination", 1, false),
    ]);
    let actions: Vec<npc_action> = outline.iter().map(|(it, _)| npc_action { str_off: 0, str_len: 0, ..it.action }).collect();
    assert_eq!(actions, vec![
        goto(0, NPC_FIT_XYZ, Some(0.0), Some(792.0)),
        goto(1, NPC_FIT_FIT, None, None),
        goto(3, NPC_FIT_BH, None, Some(300.0)),
        kind(NPC_ACTION_URI),
        npc_action { named: NPC_NAMED_LAST, ..kind(NPC_ACTION_NAMED) },
        kind(NPC_ACTION_NONE),
    ]);
    let uri = outline[3].0.action;
    let mut raw = unsafe { std::mem::zeroed::<npc_outline>() };
    assert_eq!(unsafe { npc_doc_outline(doc.0, &mut raw) }, NPC_OK);
    let s = unsafe { std::slice::from_raw_parts(raw.strings.add(uri.str_off as usize), uri.str_len as usize) };
    assert_eq!(s, b"https://example.org");
    unsafe { npc_blob_free(raw.blob) };
}

#[test]
fn text_strings_decode_every_encoding() {
    // Through the outline, which is where text strings reach the app.
    let titles = [
        ("<FEFF00DC0062>", "Üb"),
        ("<FFFEDC006200>", "Üb"),
        ("<EFBBBFC39C62>", "Üb"),
        ("(\\030\\237\\240)", "\u{02D8}\u{FFFD}\u{20AC}"),
    ];
    for (raw, want) in titles {
        let mut b = PdfBuilder::new();
        let catalog = b.reserve();
        let tree = b.reserve();
        let page = b.add(format!("<< /Type /Page /Parent {tree} 0 R /MediaBox [0 0 100 100] >>"));
        b.set(tree, format!("<< /Type /Pages /Kids [{page} 0 R] /Count 1 >>"));
        let outlines = b.reserve();
        let item = b.add(format!("<< /Title {raw} /Parent {outlines} 0 R >>"));
        b.set(outlines, format!("<< /First {item} 0 R /Last {item} 0 R >>"));
        b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R /Outlines {outlines} 0 R >>"));
        let doc = open(b.finish(catalog, "")).unwrap();
        assert_eq!(doc.outline()[0].1, want, "{raw}");
    }
}
