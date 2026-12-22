//! Search on generated pages: matches across line breaks, case and accents, caps, page order,
//! the page texts kept, and the results list's snippets.

mod api_support;
mod support;

use std::sync::Arc;

use api_support::{block_on, fetched, open, render, tile};
use nightpdf_core::api::{CancelToken, Document, Search, TextRange};
use nightpdf_core::testing;
use proptest::prelude::*;
use support::pdf::{PageSpec, simple};

/// One page per entry, each line of it shown 30 pt below the last in 24 pt Helvetica (WinAnsi:
/// `\351` is é).
fn pages(pages: &[&[&str]]) -> Arc<Document> {
    let specs: Vec<PageSpec> = pages
        .iter()
        .map(|lines| {
            let shown: Vec<String> = lines.iter().map(|line| format!("({line}) Tj 0 -30 Td")).collect();
            PageSpec::new("", &format!("BT /F1 24 Tf 72 700 Td {} ET", shown.join(" ")))
        })
        .collect();
    open(simple(&specs)).unwrap()
}

/// Every match the search hands out, in order, with its page; and whether it was capped.
fn collect(search: &Search) -> (Vec<(u32, TextRange)>, bool) {
    let (mut found, mut capped) = (Vec::new(), false);
    loop {
        let update = block_on(search.next_update()).unwrap();
        for page in update.pages {
            found.extend(page.ranges.into_iter().map(|range| (page.page, range)));
        }
        capped |= update.capped;
        if update.done {
            return (found, capped);
        }
    }
}

fn search(doc: &Arc<Document>, query: &str, start: u32, limit: usize) -> (Vec<(u32, TextRange)>, bool) {
    collect(&testing::search(doc, query, start, limit))
}

fn all(doc: &Arc<Document>, query: &str) -> Vec<(u32, TextRange)> {
    collect(&doc.clone().search(query.into(), 0).unwrap()).0
}

fn substring(utf16: &[u16], range: TextRange) -> String {
    String::from_utf16_lossy(&utf16[range.start as usize..range.end as usize])
}

#[test]
fn phrases_match_across_line_breaks() {
    let doc = pages(&[&["Wear goggles for night", "vision at the lake."]]);
    let found = all(&doc, "night vision");
    assert_eq!(found.len(), 1);
    let (page, range) = found[0];
    let text = doc.text_blocking(page).unwrap();
    assert_eq!(substring(&testing::utf16(&text), range), "night\nvision", "the range is in the page's own text");
    assert_eq!(block_on(doc.clone().snippet(page, range, CancelToken::new())).unwrap().matched, "night vision");

    // However the query is spaced or cased.
    assert_eq!(all(&doc, "  NIGHT \t vision "), found);
    assert_eq!(all(&doc, "night  vision at").len(), 1);
    assert!(all(&doc, "nightvision").is_empty());
}

#[test]
fn ignores_case_and_accents() {
    let doc = pages(&[&["Seats are r\\351serv\\351 tonight."]]);
    for query in ["reserve", "RÉSERVÉ", "TONIGHT", "Night"] {
        assert_eq!(all(&doc, query).len(), 1, "{query}");
    }
}

#[test]
fn matches_do_not_overlap() {
    assert_eq!(testing::find("aaaaa", "aa"), [TextRange { start: 0, end: 2 }, TextRange { start: 2, end: 4 }]);
}

/// Cases checked against `NSString.range(of:options: [.caseInsensitive, .diacriticInsensitive])`:
/// the text, the query and the UTF-16 ranges it found.
#[test]
fn folds_as_nsstring_does() {
    let cases: [(&str, &str, &[(u32, u32)]); 16] = [
        ("Straße", "STRASSE", &[(0, 6)]),
        ("Straße", "ss", &[(4, 5)]),
        ("ß", "s", &[]),
        ("ﬁnd", "find", &[(0, 3)]),
        ("ﬁnd", "f", &[]),
        ("e\u{301}x", "é", &[(0, 2)]),
        ("\u{301}ab", "a", &[(1, 2)]),
        ("İstanbul", "istanbul", &[(0, 8)]),
        ("ıi", "I", &[(1, 2)]),
        ("ΣΑΣ", "σας", &[(0, 3)]),
        ("Øre", "ore", &[]),
        ("한국", "한", &[(0, 1)]),
        ("한국", "\u{1112}", &[]),
        ("😀a", "a", &[(2, 3)]),
        ("ᾈ", "ᾀ", &[(0, 1)]),
        ("a\u{a0}b", "a b", &[]),
    ];
    for (text, query, expected) in cases {
        let found: Vec<(u32, u32)> = testing::find(text, query).iter().map(|r| (r.start, r.end)).collect();
        assert_eq!(found, expected, "{text:?} / {query:?}");
    }
}

proptest! {
    /// Every match, folded, is the folded query; matches are in order, don't overlap and don't
    /// split a character.
    #[test]
    fn every_match_folds_to_the_query(
        text in proptest::collection::vec(proptest::sample::select(ALPHABET.to_vec()), 0..40),
        query in proptest::collection::vec(proptest::sample::select(ALPHABET.to_vec()), 1..5),
    ) {
        let text: String = text.concat();
        let query: String = query.concat();
        let utf16: Vec<u16> = text.encode_utf16().collect();
        let mut end = 0;
        for range in testing::find(&text, &query) {
            prop_assert!(range.start >= end && range.start < range.end && range.end as usize <= utf16.len());
            let matched = String::from_utf16(&utf16[range.start as usize..range.end as usize]);
            prop_assert!(matched.is_ok(), "{:?} splits a character", range);
            prop_assert_eq!(testing::folded(&matched.unwrap()), testing::folded_query(&query));
            end = range.end;
        }
    }

    /// In plain ASCII, a search finds what a case-insensitive scan finds.
    #[test]
    fn ascii_matches_are_a_case_insensitive_scan(text in "[aAbB \n]{0,40}", query in "[aAbB]{1,4}") {
        let (haystack, needle) = (text.to_ascii_lowercase().replace('\n', " "), query.to_ascii_lowercase());
        let mut expected = Vec::new();
        let mut from = 0;
        while let Some(at) = haystack[from..].find(&needle) {
            expected.push(TextRange { start: (from + at) as u32, end: (from + at + needle.len()) as u32 });
            from += at + needle.len();
        }
        prop_assert_eq!(testing::find(&text, &query), expected);
    }
}

const ALPHABET: [&str; 22] = [
    "a", "A", "á", "e", "E", "é", "É", "\u{301}", "s", "S", "ß", "ẞ", "f", "i", "ﬁ", "I", "İ", "ı", " ", "\n", "😀", "σ",
];

#[test]
fn stops_at_the_limit_and_says_so() {
    let doc = pages(&[&["night night night"], &["night night"]]);
    let (found, capped) = search(&doc, "night", 0, testing::MAX_RESULTS);
    assert!(found.len() == 5 && !capped);
    let (found, capped) = search(&doc, "night", 0, 5);
    assert!(found.len() == 5 && !capped);
    let (found, capped) = search(&doc, "night", 0, 4);
    assert!(found.len() == 4 && capped);
    assert_eq!(found.iter().map(|f| f.0).collect::<Vec<_>>(), [0, 0, 0, 1]);
}

/// Pages are searched several at a time; results still come in page order, and every page's
/// text is kept for the next query until search lets go of it.
#[test]
fn results_come_in_page_order() {
    let counts: Vec<usize> = (0..40).map(|page| page % 3).collect();
    let lines: Vec<String> = counts.iter().map(|&count| format!("{}end", "night ".repeat(count))).collect();
    let page_lines: Vec<[&str; 1]> = lines.iter().map(|line| [line.as_str()]).collect();
    let page_refs: Vec<&[&str]> = page_lines.iter().map(|line| &line[..]).collect();
    let doc = pages(&page_refs);
    let found = all(&doc, "night");
    assert_eq!(found.len(), counts.iter().sum::<usize>());
    let order: Vec<(u32, u32)> = found.iter().map(|(page, range)| (*page, range.start)).collect();
    assert!(order.is_sorted());
    assert_eq!((0..40).map(|page| found.iter().filter(|f| f.0 == page).count()).collect::<Vec<_>>(), counts);
    assert_eq!(testing::search_texts(&doc).0, 40);
    doc.drop_search_texts();
    assert_eq!(testing::search_texts(&doc), (0, 0));
}

/// With every thread searching, a tile is drawn between two pages, not after the last one.
#[test]
fn a_tile_does_not_wait_for_a_search() {
    let lines = vec!["Wear goggles for night vision."; 20];
    let doc = pages(&vec![&lines[..]; 3_000]);
    let search = doc.clone().search("night".into(), 0).unwrap();
    assert!(render(&doc, tile(0, 1.0, 0.0, 0.0, 256, 256)).is_ok());
    assert!(testing::search_texts(&doc).0 < 3_000, "the search was over before the tile");
    assert_eq!(collect(&search).0.len(), 60_000);
}

/// The search starts at the given page, goes on to the last one, then from the first page
/// back round to it.
#[test]
fn searches_from_the_start_page_and_wraps_round() {
    let lines: Vec<[String; 1]> = (0..5).map(|page| [format!("night {page}")]).collect();
    let line_refs: Vec<[&str; 1]> = lines.iter().map(|[line]| [line.as_str()]).collect();
    let page_refs: Vec<&[&str]> = line_refs.iter().map(|line| &line[..]).collect();
    let doc = pages(&page_refs);
    let (found, _) = search(&doc, "night", 3, testing::MAX_RESULTS);
    assert_eq!(found.iter().map(|f| f.0).collect::<Vec<_>>(), [3, 4, 0, 1, 2]);
    let (found, capped) = search(&doc, "night", 3, 3);
    assert!(capped);
    assert_eq!(found.iter().map(|f| f.0).collect::<Vec<_>>(), [3, 4, 0]);
}

/// However long the document, the kept texts stay within their budget; pages past it are read
/// again by the next query.
#[test]
fn page_texts_stay_within_budget() {
    let texts = testing::Texts::default();
    let page: Arc<[u16]> = "night vision ".repeat(400).encode_utf16().collect();   // 10.4 KB of UTF-16
    for index in 0..2_000 {
        texts.insert(index, page.clone());
    }
    let (count, bytes) = texts.size();
    assert!(bytes <= testing::TEXT_BUDGET);
    assert_eq!(count, testing::TEXT_BUDGET / (page.len() * 2));
    assert!(texts.get(0).is_some() && texts.get(1_999).is_none());
    texts.clear();
    assert_eq!(texts.size(), (0, 0));
}

/// The results list makes a match's snippet from the page's text as searched, or reads it
/// again once search let go of it.
#[test]
fn snippets_are_made_for_results() {
    let doc = open(fetched("tracemonkey")).unwrap();
    let (page, range) = all(&doc, "tracemonkey")[0];
    let snippet = block_on(doc.clone().snippet(page, range, CancelToken::new())).unwrap();
    assert_eq!(snippet.matched.to_lowercase(), "tracemonkey");
    doc.drop_search_texts();
    assert_eq!(block_on(doc.clone().snippet(page, range, CancelToken::new())).unwrap(), snippet);
}

fn snippet(text: &str, matched: &str, occurrence: usize) -> (String, String, String) {
    let at = text.match_indices(matched).nth(occurrence).unwrap().0;
    let start = text[..at].encode_utf16().count() as u32;
    let range = TextRange { start, end: start + matched.encode_utf16().count() as u32 };
    let snippet = testing::snippet(text, range);
    (snippet.head, snippet.matched, snippet.tail)
}

#[test]
fn snippet_of_a_short_text_is_whole() {
    let (head, matched, tail) = snippet("Hello brave world  ", "brave", 0);
    assert_eq!((head.as_str(), matched.as_str()), ("Hello ", "brave"));
    assert_eq!(tail, " world", "trailing space at the end of the page is dropped");
}

#[test]
fn snippet_cuts_at_words_in_long_text() {
    let text = (0..60).map(|n| format!("word{n}")).collect::<Vec<_>>().join(" ");
    let (head, matched, tail) = snippet(&text, "word30", 0);
    assert_eq!(matched, "word30");
    assert!(head.starts_with("…word") && head.ends_with(' '), "the partial word at the start is dropped");
    assert!(text.contains(head.trim_start_matches('…')));
    assert!(tail.starts_with(" word31") && tail.ends_with('…') && !tail.ends_with(" …"));
    assert!(text.contains(tail.trim_end_matches('…')), "the partial word at the end is dropped");
}

#[test]
fn snippet_collapses_whitespace_and_bolds_the_matched_occurrence() {
    assert_eq!(snippet("one\n\n  two\tthree", "two", 0), ("one ".into(), "two".into(), " three".into()));
    assert_eq!(snippet("cat dog cat", "cat", 1), ("cat dog ".into(), "cat".into(), String::new()));
    let past = testing::snippet("short", TextRange { start: 5, end: 15 });
    assert!(past.head.is_empty() && past.matched.is_empty() && past.tail.is_empty());
}
