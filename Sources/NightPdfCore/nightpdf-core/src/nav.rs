//! Links, destinations and the outline, hand-written on hayro-syntax (hayro has no API for
//! them). Everything is shallow: no content stream is interpreted.

use std::collections::{HashMap, HashSet};

use hayro::hayro_interpret::util::RectExt;
use hayro::hayro_syntax::Pdf;
use hayro::hayro_syntax::object::{
    Array, Dict, MaybeRef, Name, Object, ObjectIdentifier, Rect, String as PdfString,
};

use crate::doc::Document;
use crate::api::{Action, Destination, Link, NamedAction, OutlineEntry, Point, Quad};

/// Nesting limit for outline and name-tree walks.
const MAX_DEPTH: u32 = 64;
const MAX_OUTLINE_ITEMS: usize = 100_000;

/// A `/Names /Dests` value, kept unresolved until it is looked up.
pub enum NameTarget {
    Ref(ObjectIdentifier),
    Direct(Destination),
}

// ---------------------------------------------------------------- text strings

const PDFDOC_18_1F: [char; 8] = ['\u{02D8}', '\u{02C7}', '\u{02C6}', '\u{02D9}', '\u{02DD}', '\u{02DB}', '\u{02DA}', '\u{02DC}'];
const PDFDOC_80_A0: [char; 33] = [
    '\u{2022}', '\u{2020}', '\u{2021}', '\u{2026}', '\u{2014}', '\u{2013}', '\u{0192}', '\u{2044}', '\u{2039}', '\u{203A}',
    '\u{2212}', '\u{2030}', '\u{201E}', '\u{201C}', '\u{201D}', '\u{2018}', '\u{2019}', '\u{201A}', '\u{2122}', '\u{FB01}',
    '\u{FB02}', '\u{0141}', '\u{0152}', '\u{0160}', '\u{0178}', '\u{017D}', '\u{0131}', '\u{0142}', '\u{0153}', '\u{0161}',
    '\u{017E}', '\u{FFFD}', '\u{20AC}',
];

/// A PDF "text string": UTF-16BE (BOM FE FF), UTF-16LE (FF FE, seen in the wild), UTF-8 (BOM
/// EF BB BF, PDF 2.0) or PDFDocEncoding.
fn decode_text_string(b: &[u8]) -> String {
    let utf16 = |bytes: &[u8], unit: fn([u8; 2]) -> u16| {
        String::from_utf16_lossy(&bytes.chunks_exact(2).map(|c| unit([c[0], c[1]])).collect::<Vec<_>>())
    };
    if let Some(rest) = b.strip_prefix(&[0xFE, 0xFF]) {
        return utf16(rest, u16::from_be_bytes);
    }
    if let Some(rest) = b.strip_prefix(&[0xFF, 0xFE]) {
        return utf16(rest, u16::from_le_bytes);
    }
    if let Some(rest) = b.strip_prefix(&[0xEF, 0xBB, 0xBF]) {
        return String::from_utf8_lossy(rest).into_owned();
    }
    b.iter()
        .map(|&c| match c {
            0x18..=0x1F => PDFDOC_18_1F[(c - 0x18) as usize],
            0x80..=0xA0 => PDFDOC_80_A0[(c - 0x80) as usize],
            0xAD => '\u{FFFD}',
            _ => c as char,
        })
        .collect()
}

fn key_bytes(o: &Object<'_>) -> Option<Vec<u8>> {
    match o {
        Object::String(s) => Some(s.as_bytes().to_vec()),
        Object::Name(n) => Some(n.as_ref().to_vec()),
        _ => None,
    }
}

fn number(o: Option<Object<'_>>) -> Option<f64> {
    match o? {
        Object::Number(n) => Some(n.as_f64()).filter(|v| v.is_finite()),
        _ => None, // null: "unchanged"
    }
}

fn goto(destination: Option<Destination>) -> Action {
    destination.map_or(Action::Unsupported, |destination| Action::GoTo { destination })
}

pub struct Nav<'a> {
    doc: &'a Document,
    pdf: &'a Pdf,
    catalog: Option<Dict<'a>>,
}

impl<'a> Nav<'a> {
    pub fn new(doc: &'a Document, pdf: &'a Pdf) -> Self {
        let xref = pdf.xref();
        Self { doc, pdf, catalog: xref.get::<Dict<'a>>(xref.root_id()) }
    }

    fn resolve(&self, m: MaybeRef<Object<'a>>) -> Option<Object<'a>> {
        match m {
            MaybeRef::Ref(r) => self.pdf.xref().get::<Object<'a>>(r.into()),
            MaybeRef::NotRef(o) => Some(o),
        }
    }

    // ------------------------------------------------------------ destinations

    /// `[page /XYZ l t z]` and the other fit types. The page is read unresolved: a reference
    /// to a page object, or (remote/broken files) an index.
    fn explicit_dest(&self, arr: &Array<'a>) -> Option<Destination> {
        let mut it = arr.raw_iter();
        let page = match it.next()? {
            MaybeRef::Ref(r) => *self.doc.page_by_obj.get(&ObjectIdentifier::from(r))?,
            MaybeRef::NotRef(Object::Number(n)) => {
                usize::try_from(n.as_i64()).ok().filter(|&page| page < self.doc.pages.len())?
            }
            _ => return None,
        };
        let kind = match it.next().and_then(|m| self.resolve(m)) {
            Some(Object::Name(n)) => n.as_ref().to_vec(),
            _ => b"XYZ".to_vec(),
        };
        let mut next = || number(it.next().and_then(|m| self.resolve(m)));
        let (left, top) = match kind.as_slice() {
            b"XYZ" => (next(), next()),
            b"FitH" | b"FitBH" => (None, next()),
            b"FitV" | b"FitBV" => (next(), None),
            b"FitR" => {
                let (left, _bottom, _right, top) = (next(), next(), next(), next());
                (left, top)
            }
            _ => (None, None),
        };
        Some(Destination { page, left, top, across: None })
    }

    /// A destination value: an array, or a dict with `/D` (as in `/Dests` and name trees).
    fn dest_value(&self, o: &Object<'a>) -> Option<Destination> {
        match o {
            Object::Array(a) => self.explicit_dest(a),
            Object::Dict(d) => self.explicit_dest(&d.get::<Array<'a>>(b"D")?),
            _ => None,
        }
    }

    fn names(&self) -> &'a HashMap<Vec<u8>, NameTarget> {
        self.doc.names.get_or_init(|| {
            let mut map = HashMap::new();
            if let Some(root) =
                self.catalog.as_ref().and_then(|c| c.get::<Dict<'a>>(b"Names")).and_then(|n| n.get::<Dict<'a>>(b"Dests"))
            {
                self.walk_name_tree(&root, &mut map, &mut HashSet::new(), 0);
            }
            map
        })
    }

    /// Flattens a name tree. Only `/Kids` and `/Names` are read, values stay references, so this
    /// costs one object read per tree node. `/Names` is read with `raw_iter`: `Array::iter`
    /// stops at the first entry that fails to resolve, which would shift the key/value pairing.
    fn walk_name_tree(
        &self,
        node: &Dict<'a>,
        out: &mut HashMap<Vec<u8>, NameTarget>,
        seen: &mut HashSet<ObjectIdentifier>,
        depth: u32,
    ) {
        if depth > MAX_DEPTH {
            return;
        }
        if let Some(id) = node.obj_id()
            && !seen.insert(id)
        {
            return;
        }
        if let Some(names) = node.get::<Array<'a>>(b"Names") {
            let entries: Vec<MaybeRef<Object<'a>>> = names.raw_iter().collect();
            for pair in entries.chunks_exact(2) {
                let key = match &pair[0] {
                    MaybeRef::NotRef(o) => key_bytes(o),
                    MaybeRef::Ref(r) => self.pdf.xref().get::<Object<'a>>((*r).into()).as_ref().and_then(key_bytes),
                };
                let Some(key) = key else { continue };
                let target = match &pair[1] {
                    MaybeRef::Ref(r) => NameTarget::Ref((*r).into()),
                    MaybeRef::NotRef(o) => match self.dest_value(o) {
                        Some(d) => NameTarget::Direct(d),
                        None => continue,
                    },
                };
                out.entry(key).or_insert(target);
            }
        }
        if let Some(kids) = node.get::<Array<'a>>(b"Kids") {
            for kid in kids.raw_iter() {
                if let Some(Object::Dict(kid)) = self.resolve(kid) {
                    self.walk_name_tree(&kid, out, seen, depth + 1);
                }
            }
        }
    }

    /// The PDF 1.1 `/Dests` dictionary first, then the `/Names` tree.
    fn named_dest(&self, name: &[u8]) -> Option<Destination> {
        if let Some(o) = self.catalog.as_ref().and_then(|c| c.get::<Dict<'a>>(b"Dests")).and_then(|d| d.get::<Object<'a>>(name)) {
            return self.dest_value(&o);
        }
        match self.names().get(name)? {
            NameTarget::Direct(d) => Some(*d),
            NameTarget::Ref(id) => self.dest_value(&self.pdf.xref().get::<Object<'a>>(*id)?),
        }
    }

    /// Any `/Dest` or `/D` value: an array, a name or a string.
    fn dest(&self, o: &Object<'a>) -> Option<Destination> {
        match o {
            Object::Array(a) => self.explicit_dest(a),
            Object::Name(n) => self.named_dest(n.as_ref()),
            Object::String(s) => self.named_dest(s.as_bytes()),
            _ => None,
        }
    }

    fn action(&self, a: &Dict<'a>) -> Action {
        match a.get::<Name<'_>>(b"S").as_deref() {
            Some(b"GoTo") => goto(a.get::<Object<'a>>(b"D").and_then(|d| self.dest(&d))),
            // A 7-bit ASCII byte string, not a text string.
            Some(b"URI") => Action::Uri {
                uri: a.get::<PdfString<'_>>(b"URI").map_or_else(String::new, |s| {
                    String::from_utf8_lossy(s.as_bytes()).into_owned()
                }),
            },
            Some(b"Named") => match a.get::<Name<'_>>(b"N").as_deref() {
                Some(b"NextPage") => Action::Named { action: NamedAction::Next },
                Some(b"PrevPage") => Action::Named { action: NamedAction::Previous },
                Some(b"FirstPage") => Action::Named { action: NamedAction::First },
                Some(b"LastPage") => Action::Named { action: NamedAction::Last },
                _ => Action::Unsupported,
            },
            _ => Action::Unsupported,
        }
    }

    /// `/Dest` first (reported as GoTo), then `/A`.
    fn dest_or_action(&self, d: &Dict<'a>) -> Action {
        if let Some(dest) = d.get::<Object<'a>>(b"Dest") {
            goto(self.dest(&dest))
        } else {
            d.get::<Dict<'a>>(b"A").map_or(Action::Unsupported, |a| self.action(&a))
        }
    }

    // ------------------------------------------------------------ links

    pub fn links(&self, page: usize) -> Vec<Link> {
        let mut links = Vec::new();
        let Some(annots) = self.pdf.pages().get(page).and_then(|page| page.raw().get::<Array<'a>>(b"Annots")) else {
            return links;
        };
        for a in annots.filter_iter::<Dict<'a>>() {
            if a.get::<Name<'_>>(b"Subtype").as_deref() != Some(b"Link".as_slice()) {
                continue;
            }
            if a.get::<i64>(b"F").is_some_and(|f| f & 2 != 0) {
                continue; // Hidden
            }
            let Some(r) = a.get::<Rect>(b"Rect") else { continue };
            let rect = r.to_kurbo().abs();
            if !rect.is_finite() {
                continue;
            }
            let mut quads = Vec::new();
            if let Some(q) = a.get::<Array<'a>>(b"QuadPoints") {
                let v: Vec<f64> = q.iter::<f64>().filter(|v| v.is_finite()).collect();
                // Producers disagree on the corner order: sort the corners counter-clockwise around
                // their centre, from the bottom left one, to get bl, br, tr, tl.
                quads.extend(v.chunks_exact(8).map(|v| {
                    let mut p = [0, 2, 4, 6].map(|i| Point::new(v[i], v[i + 1]));
                    let centre = p[0].midpoint(p[1]).midpoint(p[2].midpoint(p[3]));
                    p.sort_by(|&a, &b| (a - centre).atan2().total_cmp(&(b - centre).atan2()));
                    let start = (0..4).min_by(|&a, &b| (p[a].x + p[a].y).total_cmp(&(p[b].x + p[b].y))).unwrap_or(0);
                    p.rotate_left(start);
                    Quad { p0: p[0], p1: p[1], p2: p[2], p3: p[3] }
                }));
            }
            links.push(Link { rect, quads, action: self.dest_or_action(&a) });
        }
        links
    }

    // ------------------------------------------------------------ outline

    /// In reading order; at most `MAX_DEPTH` levels and `MAX_OUTLINE_ITEMS` entries.
    pub fn outline(&self) -> Vec<OutlineEntry> {
        let mut entries = Vec::new();
        if let Some(outlines) = self.catalog.as_ref().and_then(|c| c.get::<Dict<'a>>(b"Outlines")) {
            self.outline_under(&outlines, &[], &mut HashSet::new(), &mut entries);
        }
        entries
    }

    fn outline_under(
        &self,
        parent: &Dict<'a>,
        parents: &[usize],
        seen: &mut HashSet<ObjectIdentifier>,
        entries: &mut Vec<OutlineEntry>,
    ) {
        let mut current = parent.get::<Dict<'a>>(b"First").filter(|_| parents.len() <= MAX_DEPTH as usize);
        while let Some(item) = current {
            // An entry seen before is a cycle.
            if entries.len() == MAX_OUTLINE_ITEMS || item.obj_id().is_some_and(|id| !seen.insert(id)) {
                return;
            }
            let id = entries.len() + 1;
            let title = item.get::<PdfString<'_>>(b"Title").map(|title| decode_text_string(title.as_bytes()));
            let destination = match self.dest_or_action(&item) {
                Action::GoTo { destination } => Some(destination),
                _ => None,
            };
            entries.push(OutlineEntry {
                id,
                title: title.unwrap_or_else(|| "Untitled".into()),
                destination,
                parents: parents.to_vec(),
                has_children: false,
            });
            self.outline_under(&item, &[parents, &[id]].concat(), seen, entries);
            entries[id - 1].has_children = entries.len() > id;
            current = item.get::<Dict<'a>>(b"Next");
        }
    }
}
