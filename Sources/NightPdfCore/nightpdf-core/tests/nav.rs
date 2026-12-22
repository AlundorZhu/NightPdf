mod support;

use nightpdf_core::api::{Action, Destination, NamedAction, OutlineEntry, PagePoint, Point};
use support::pdf::PdfBuilder;
use support::*;

/// basicapi.pdf's links: page, rect, then either (target page, x, y) or a URL.
const BASICAPI_LINKS: [(usize, [f64; 4], Result<(usize, f64, f64), &str>); 5] = [
    (0, [45.35, 710.87, 115.89, 724.84], Ok((1, 0.000, 841.890))),
    (0, [117.92, 711.52, 549.92, 724.18], Ok((1, 0.000, 841.890))),
    (0, [60.62, 697.08, 141.95, 709.88], Ok((2, 0.000, 841.890))),
    (0, [146.72, 696.52, 549.92, 709.18], Ok((2, 0.000, 841.890))),
    (2, [2.83, 1.00, 19.00, 2.16], Err("http://www.tcpdf.org")),
];

#[test]
fn basicapi_links_and_their_destinations() {
    let doc = open(fetched("basicapi")).unwrap();
    let mut all = Vec::new();
    for page in 0..doc.page_count() {
        for l in doc.0.links(page) {
            all.push((page, l));
        }
    }
    assert_eq!(all.len(), BASICAPI_LINKS.len());
    for ((page, l), (want_page, rect, target)) in all.iter().zip(BASICAPI_LINKS) {
        assert_eq!(*page, want_page);
        let r = l.rect;
        for (got, want) in [r.x0, r.y0, r.x1, r.y1].iter().zip(rect) {
            assert!((got - want).abs() <= 0.1, "{l:?} vs {rect:?}");
        }
        assert!(l.quads.is_empty());
        match (&l.action, target) {
            (Action::GoTo { destination }, Ok((page, x, y))) => {
                assert_eq!(destination.page, page);
                assert!((destination.left.unwrap() - x).abs() < 0.01 && (destination.top.unwrap() - y).abs() < 0.01, "{l:?}");
            }
            (Action::Uri { uri }, Err(want)) => assert_eq!(uri, want),
            _ => panic!("{l:?}"),
        }
    }
}

/// The contents' entries with their depths.
fn flat(entries: Vec<OutlineEntry>) -> Vec<(usize, String, Option<Destination>)> {
    entries.into_iter().map(|entry| (entry.parents.len(), entry.title, entry.destination)).collect()
}

#[test]
fn basicapi_outline_titles_nesting_and_destinations() {
    let doc = open(fetched("basicapi")).unwrap();
    let expected = [(0, "INDEX", 0), (0, "Chapter 1", 1), (1, "Paragraph 1.1", 2)];
    let outline = flat(doc.0.outline());
    assert_eq!(outline.len(), expected.len());
    for ((depth, title, destination), (want_depth, want_title, page)) in outline.into_iter().zip(expected) {
        assert_eq!((depth, title.as_str()), (want_depth, want_title));
        let d = destination.unwrap();
        assert_eq!((d.page, d.left), (page, Some(0.0)));
        assert!((d.top.unwrap() - 841.89).abs() < 0.01, "{want_title}: {d:?}");
    }
}

#[test]
fn pages_without_links_and_bad_arguments() {
    let doc = open(fetched("basicapi")).unwrap();
    for page in [1, 9, usize::MAX] {
        assert_eq!(doc.0.links(page), []);
    }
    let plain = open(support::pdf::simple(&[support::pdf::PageSpec::new("", "")])).unwrap();
    assert_eq!(plain.0.outline(), []);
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

fn at(page: usize, left: Option<f64>, top: Option<f64>) -> Destination {
    Destination { page, left, top, across: None }
}

fn goto(page: usize, left: Option<f64>, top: Option<f64>) -> Action {
    Action::GoTo { destination: at(page, left, top) }
}

fn uri(uri: &str) -> Action {
    Action::Uri { uri: uri.into() }
}

#[test]
fn generated_links_cover_every_destination_and_action() {
    let doc = open(nav_fixture()).unwrap();
    let links = doc.0.links(0);
    let expected = vec![
        goto(2, None, Some(500.0)),
        goto(1, None, None),
        goto(3, None, Some(300.0)),
        uri("https://example.com/a?b=1"),
        Action::Named { action: NamedAction::Next },
        goto(3, Some(70.0), Some(730.0)),
        Action::Unsupported, // GoToR
        Action::Unsupported, // unknown name
        // (hidden link skipped)
        Action::Unsupported,
        Action::Unsupported, // Launch
        Action::Unsupported, // unknown named action
        goto(1, None, Some(700.0)),
        goto(2, Some(10.0), Some(20.0)),
        goto(0, Some(33.0), None),
        goto(0, Some(44.0), None),
        goto(0, None, None),
        Action::Unsupported, // page index out of range
        goto(0, Some(1.0), Some(2.0)),
        goto(1, None, None),
        Action::Unsupported, // dangling name-tree entry
        goto(2, None, None),
        Action::Unsupported, // JavaScript
    ];
    assert_eq!(links.len(), expected.len());
    for (i, (link, want)) in links.iter().zip(&expected).enumerate() {
        assert_eq!(link.action, *want, "link {i}");
    }
    // The reversed /Rect is normalised.
    let r = links[1].rect;
    assert_eq!([r.x0, r.y0, r.x1, r.y1], [72.0, 686.0, 200.0, 702.0]);
    // QuadPoints in Acrobat's order (tl tr bl br) come out bl br tr tl.
    let q = &links[5].quads;
    assert_eq!(q.len(), 2);
    assert_eq!(q[0].corners(), [(72.0, 640.0), (300.0, 640.0), (300.0, 650.0), (72.0, 650.0)].map(Point::from));
    assert_eq!([q[1].p0, q[1].p2], [(72.0, 620.0), (300.0, 630.0)].map(Point::from));

    // Under a point: from 4 pt around the link's areas; the rest of its rectangle doesn't count.
    let under = |x: f64, y: f64| doc.0.link_at(PagePoint { page: 0, point: Point::new(x, y) }).map(|link| link.action);
    assert_eq!(under(100.0, 653.0), Some(goto(3, Some(70.0), Some(730.0))));
    assert_eq!((under(100.0, 655.0), under(100.0, 690.0)), (None, Some(goto(2, None, Some(500.0)))));
}

#[test]
fn actions_resolve_to_pages_and_safe_addresses() {
    let doc = open(nav_fixture()).unwrap();   // four pages
    let named = |action, current| doc.0.resolved(Action::Named { action }, current);
    assert_eq!(named(NamedAction::Next, 1), goto(2, None, None));
    assert_eq!(named(NamedAction::Previous, 1), goto(0, None, None));
    assert_eq!((named(NamedAction::First, 2), named(NamedAction::Last, 0)), (goto(0, None, None), goto(3, None, None)));
    assert_eq!((named(NamedAction::Next, 3), named(NamedAction::Previous, 0)), (Action::Unsupported, Action::Unsupported));
    for address in ["https://example.com/a?b=1", "HTTP://example.com", "mailto:a@example.com", "tel:123"] {
        assert_eq!(doc.0.resolved(uri(&format!(" {address}\n")), 0), uri(address));
    }
    for address in ["file:///etc/passwd", "someapp://x", "no scheme", ""] {
        assert_eq!(doc.0.resolved(uri(address), 0), Action::Unsupported, "{address}");
    }
}

#[test]
fn a_link_is_called_by_its_text_or_where_it_goes() {
    let doc = open(fetched("basicapi")).unwrap();
    let link = doc.0.links(0)[0].clone();
    assert_eq!(doc.0.link_label(link.clone(), 0), "Page 2", "the text isn't loaded");
    doc.0.text_blocking(0).unwrap();
    assert_eq!(doc.0.link_label(link, 0), "Chapter 1");
    assert_eq!(doc.0.link_label(doc.0.links(2)[0].clone(), 2), "www.tcpdf.org");
}

#[test]
fn generated_outline_walks_titles_nesting_and_cycles() {
    let doc = open(nav_fixture()).unwrap();
    let entry = |depth, title: &str, destination| (depth, title.to_owned(), destination);
    let outline = doc.0.outline();
    assert!(outline.iter().map(|entry| entry.id).eq(1..=6));
    assert_eq!(outline.iter().map(|e| e.has_children).collect::<Vec<_>>(), [true, false, true, false, false, false]);
    assert_eq!(outline[3].parents, [1, 3]);
    assert_eq!(flat(outline), vec![
        entry(0, "Über Kapitel ✓ 日本", Some(at(0, Some(0.0), Some(792.0)))),
        entry(1, "PDFDoc ﬁnal — dash", Some(at(1, None, None))),
        entry(1, "Closed with kids", Some(at(3, None, Some(300.0)))),
        entry(2, "Grandchild URI", None),
        entry(0, "Untitled", None),
        entry(0, "No destination", None),
    ]);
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
        assert_eq!(doc.0.outline()[0].title, want, "{raw}");
    }
}
