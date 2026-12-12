//! Links, destinations and the outline, hand-written on hayro-syntax (hayro has no API for
//! them). Everything is shallow: no content stream is interpreted.

use std::collections::{HashMap, HashSet};

use hayro::hayro_syntax::Pdf;
use hayro::hayro_syntax::object::{Array, Dict, MaybeRef, Name, Object, ObjectIdentifier, Rect};

use crate::doc::Document;
use crate::ffi::{
    NPC_ACTION_GOTO, NPC_ACTION_NAMED, NPC_ACTION_NONE, NPC_ACTION_OTHER, NPC_ACTION_URI, NPC_DEST_HAS_LEFT,
    NPC_DEST_HAS_TOP, NPC_FIT_B, NPC_FIT_BH, NPC_FIT_BV, NPC_FIT_FIT, NPC_FIT_H, NPC_FIT_R, NPC_FIT_V, NPC_FIT_XYZ,
    NPC_NAMED_FIRST, NPC_NAMED_LAST, NPC_NAMED_NEXT, NPC_NAMED_PREV, npc_action, npc_dest, npc_link, npc_outline_item,
    npc_quad, npc_rect,
};

/// Nesting limit for outline and name-tree walks.
const MAX_DEPTH: u32 = 64;
const MAX_OUTLINE_ITEMS: usize = 100_000;

/// A `/Names /Dests` value, kept unresolved until it is looked up.
pub enum NameTarget {
    Ref(ObjectIdentifier),
    Direct(npc_dest),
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
pub fn decode_text_string(b: &[u8]) -> String {
    if let Some(rest) = b.strip_prefix(&[0xFE, 0xFF]) {
        let units: Vec<u16> = rest.chunks_exact(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
        return String::from_utf16_lossy(&units);
    }
    if let Some(rest) = b.strip_prefix(&[0xFF, 0xFE]) {
        let units: Vec<u16> = rest.chunks_exact(2).map(|c| u16::from_le_bytes([c[0], c[1]])).collect();
        return String::from_utf16_lossy(&units);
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

fn number(o: Option<Object<'_>>) -> Option<f32> {
    match o? {
        Object::Number(n) => Some(n.as_f64() as f32).filter(|v| v.is_finite()),
        _ => None, // null: "unchanged"
    }
}

/// Appends `s` to a result's string table and returns (offset, length).
fn push_str(strings: &mut Vec<u8>, s: &str) -> (u32, u32) {
    let off = strings.len() as u32;
    strings.extend_from_slice(s.as_bytes());
    (off, s.len() as u32)
}

const NO_DEST: npc_dest = npc_dest { page: -1, fit: 0, flags: 0, reserved: 0, left: 0.0, top: 0.0 };
const NO_ACTION: npc_action = npc_action { kind: NPC_ACTION_NONE, named: 0, reserved: 0, dest: NO_DEST, str_off: 0, str_len: 0 };

fn goto(dest: Option<npc_dest>) -> npc_action {
    match dest {
        Some(dest) => npc_action { kind: NPC_ACTION_GOTO, dest, ..NO_ACTION },
        None => npc_action { kind: NPC_ACTION_OTHER, ..NO_ACTION },
    }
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
    fn explicit_dest(&self, arr: &Array<'a>) -> Option<npc_dest> {
        let mut it = arr.raw_iter();
        let page = match it.next()? {
            MaybeRef::Ref(r) => *self.doc.page_by_obj.get(&ObjectIdentifier::from(r))?,
            MaybeRef::NotRef(Object::Number(n)) => {
                let i = n.as_i64();
                if i < 0 || i >= self.doc.page_count() as i64 {
                    return None;
                }
                i as u32
            }
            _ => return None,
        };
        let kind = match it.next().and_then(|m| self.resolve(m)) {
            Some(Object::Name(n)) => n.as_ref().to_vec(),
            _ => b"XYZ".to_vec(),
        };
        let mut next = || number(it.next().and_then(|m| self.resolve(m)));
        let (fit, left, top) = match kind.as_slice() {
            b"XYZ" => {
                let (l, t) = (next(), next());
                (NPC_FIT_XYZ, l, t)
            }
            b"Fit" => (NPC_FIT_FIT, None, None),
            b"FitH" => (NPC_FIT_H, None, next()),
            b"FitV" => (NPC_FIT_V, next(), None),
            b"FitR" => {
                let (l, _b, _r, t) = (next(), next(), next(), next());
                (NPC_FIT_R, l, t)
            }
            b"FitB" => (NPC_FIT_B, None, None),
            b"FitBH" => (NPC_FIT_BH, None, next()),
            b"FitBV" => (NPC_FIT_BV, next(), None),
            _ => (NPC_FIT_FIT, None, None),
        };
        let mut flags = 0;
        if left.is_some() {
            flags |= NPC_DEST_HAS_LEFT;
        }
        if top.is_some() {
            flags |= NPC_DEST_HAS_TOP;
        }
        Some(npc_dest {
            page: page as i32,
            fit,
            flags: flags as u8,
            reserved: 0,
            left: left.unwrap_or(0.0),
            top: top.unwrap_or(0.0),
        })
    }

    /// A destination value: an array, or a dict with `/D` (as in `/Dests` and name trees).
    fn dest_value(&self, o: &Object<'a>) -> Option<npc_dest> {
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
    fn named_dest(&self, name: &[u8]) -> Option<npc_dest> {
        if let Some(o) = self.catalog.as_ref().and_then(|c| c.get::<Dict<'a>>(b"Dests")).and_then(|d| d.get::<Object<'a>>(name)) {
            return self.dest_value(&o);
        }
        match self.names().get(name)? {
            NameTarget::Direct(d) => Some(*d),
            NameTarget::Ref(id) => self.dest_value(&self.pdf.xref().get::<Object<'a>>(*id)?),
        }
    }

    /// Any `/Dest` or `/D` value: an array, a name or a string.
    fn dest(&self, o: &Object<'a>) -> Option<npc_dest> {
        match o {
            Object::Array(a) => self.explicit_dest(a),
            Object::Name(n) => self.named_dest(n.as_ref()),
            Object::String(s) => self.named_dest(s.as_bytes()),
            _ => None,
        }
    }

    fn action(&self, a: &Dict<'a>, strings: &mut Vec<u8>) -> npc_action {
        let kind = a.get::<Name<'_>>(b"S").map(|n| n.as_ref().to_vec()).unwrap_or_default();
        match kind.as_slice() {
            b"GoTo" => goto(a.get::<Object<'a>>(b"D").and_then(|d| self.dest(&d))),
            b"URI" => {
                // A 7-bit ASCII byte string, not a text string.
                let uri = a
                    .get::<hayro::hayro_syntax::object::String<'_>>(b"URI")
                    .map(|s| String::from_utf8_lossy(s.as_bytes()).into_owned())
                    .unwrap_or_default();
                let (str_off, str_len) = push_str(strings, &uri);
                npc_action { kind: NPC_ACTION_URI, str_off, str_len, ..NO_ACTION }
            }
            b"Named" => {
                let named = match a.get::<Name<'_>>(b"N").as_deref() {
                    Some(b"NextPage") => NPC_NAMED_NEXT,
                    Some(b"PrevPage") => NPC_NAMED_PREV,
                    Some(b"FirstPage") => NPC_NAMED_FIRST,
                    Some(b"LastPage") => NPC_NAMED_LAST,
                    _ => return npc_action { kind: NPC_ACTION_OTHER, ..NO_ACTION },
                };
                npc_action { kind: NPC_ACTION_NAMED, named, ..NO_ACTION }
            }
            _ => npc_action { kind: NPC_ACTION_OTHER, ..NO_ACTION },
        }
    }

    /// `/Dest` first (reported as GoTo), then `/A`.
    fn dest_or_action(&self, d: &Dict<'a>, strings: &mut Vec<u8>) -> npc_action {
        if let Some(dest) = d.get::<Object<'a>>(b"Dest") {
            goto(self.dest(&dest))
        } else if let Some(a) = d.get::<Dict<'a>>(b"A") {
            self.action(&a, strings)
        } else {
            NO_ACTION
        }
    }

    // ------------------------------------------------------------ links

    pub fn links(&self, page: usize) -> (Vec<npc_link>, Vec<npc_quad>, Vec<u8>) {
        let (mut links, mut quads, mut strings) = (Vec::new(), Vec::new(), Vec::new());
        let Some(page) = self.pdf.pages().get(page) else { return (links, quads, strings) };
        let Some(annots) = page.raw().get::<Array<'a>>(b"Annots") else { return (links, quads, strings) };
        for a in annots.filter_iter::<Dict<'a>>() {
            if a.get::<Name<'_>>(b"Subtype").as_deref() != Some(b"Link".as_slice()) {
                continue;
            }
            if a.get::<i64>(b"F").is_some_and(|f| f & 2 != 0) {
                continue; // Hidden
            }
            let Some(r) = a.get::<Rect>(b"Rect") else { continue };
            let rect = npc_rect {
                x0: r.x0.min(r.x1) as f32,
                y0: r.y0.min(r.y1) as f32,
                x1: r.x0.max(r.x1) as f32,
                y1: r.y0.max(r.y1) as f32,
            };
            if ![rect.x0, rect.y0, rect.x1, rect.y1].iter().all(|v| v.is_finite()) {
                continue;
            }
            let quad_first = quads.len() as u32;
            if let Some(q) = a.get::<Array<'a>>(b"QuadPoints") {
                let v: Vec<f32> = q.iter::<f32>().filter(|v| v.is_finite()).collect();
                quads.extend(v.chunks_exact(8).map(quad_from_points));
            }
            let action = self.dest_or_action(&a, &mut strings);
            links.push(npc_link { rect, quad_first, quad_count: quads.len() as u32 - quad_first, action });
        }
        (links, quads, strings)
    }

    // ------------------------------------------------------------ outline

    pub fn outline(&self) -> (Vec<npc_outline_item>, Vec<u8>) {
        let (mut items, mut strings) = (Vec::new(), Vec::new());
        let first = self.catalog.as_ref().and_then(|c| c.get::<Dict<'a>>(b"Outlines")).and_then(|o| o.get::<Dict<'a>>(b"First"));
        if let Some(first) = first {
            self.outline_level(first, 0, &mut HashSet::new(), &mut items, &mut strings);
        }
        (items, strings)
    }

    fn outline_level(
        &self,
        first: Dict<'a>,
        depth: u32,
        seen: &mut HashSet<ObjectIdentifier>,
        items: &mut Vec<npc_outline_item>,
        strings: &mut Vec<u8>,
    ) {
        if depth > MAX_DEPTH {
            return;
        }
        let mut current = Some(first);
        while let Some(item) = current {
            if items.len() >= MAX_OUTLINE_ITEMS {
                return;
            }
            if let Some(id) = item.obj_id()
                && !seen.insert(id)
            {
                return; // cycle
            }
            let title = item.get::<hayro::hayro_syntax::object::String<'_>>(b"Title");
            let (title_off, title_len) = match &title {
                Some(t) => push_str(strings, &decode_text_string(t.as_bytes())),
                None => (0, 0),
            };
            let action = self.dest_or_action(&item, strings);
            items.push(npc_outline_item {
                depth,
                title_off,
                title_len,
                has_title: title.is_some() as u8,
                is_open: item.get::<i64>(b"Count").is_some_and(|c| c > 0) as u8,
                reserved: 0,
                action,
            });
            if let Some(child) = item.get::<Dict<'a>>(b"First") {
                self.outline_level(child, depth + 1, seen, items, strings);
            }
            current = item.get::<Dict<'a>>(b"Next");
        }
    }
}

/// `/QuadPoints` come in producer-dependent corner orders; sort them counter-clockwise around
/// their centre, starting at the bottom-left corner, to get bl, br, tr, tl.
fn quad_from_points(v: &[f32]) -> npc_quad {
    let mut p: Vec<(f32, f32)> = v.chunks_exact(2).map(|c| (c[0], c[1])).collect();
    let (cx, cy) = (p.iter().map(|q| q.0).sum::<f32>() / 4.0, p.iter().map(|q| q.1).sum::<f32>() / 4.0);
    p.sort_by(|a, b| (a.1 - cy).atan2(a.0 - cx).total_cmp(&(b.1 - cy).atan2(b.0 - cx)));
    let start = (0..4).min_by(|&a, &b| (p[a].0 + p[a].1).total_cmp(&(p[b].0 + p[b].1))).unwrap_or(0);
    p.rotate_left(start);
    npc_quad { x0: p[0].0, y0: p[0].1, x1: p[1].0, y1: p[1].1, x2: p[2].0, y2: p[2].1, x3: p[3].0, y3: p[3].1 }
}
