//! A tiny PDF writer for fixtures built in code: numbered objects, then a classic xref table.

pub struct PdfBuilder {
    objects: Vec<Option<Vec<u8>>>,
}

impl Default for PdfBuilder {
    fn default() -> Self {
        Self::new()
    }
}

impl PdfBuilder {
    pub fn new() -> Self {
        Self { objects: Vec::new() }
    }

    /// Reserves an object number to fill in later with `set`.
    pub fn reserve(&mut self) -> u32 {
        self.objects.push(None);
        self.objects.len() as u32
    }

    pub fn set(&mut self, id: u32, body: impl Into<Vec<u8>>) {
        self.objects[id as usize - 1] = Some(body.into());
    }

    pub fn add(&mut self, body: impl Into<Vec<u8>>) -> u32 {
        let id = self.reserve();
        self.set(id, body);
        id
    }

    pub fn stream(&mut self, dict_entries: &str, data: &[u8]) -> u32 {
        let mut body = format!("<< /Length {} {} >>\nstream\n", data.len(), dict_entries).into_bytes();
        body.extend_from_slice(data);
        body.extend_from_slice(b"\nendstream");
        self.add(body)
    }

    /// The file, with `trailer_extra` added to the trailer dictionary.
    pub fn finish(&self, root: u32, trailer_extra: &str) -> Vec<u8> {
        let mut out = b"%PDF-1.7\n%\xE2\xE3\xCF\xD3\n".to_vec();
        let mut offsets = Vec::with_capacity(self.objects.len());
        for (i, body) in self.objects.iter().enumerate() {
            offsets.push(out.len());
            out.extend_from_slice(format!("{} 0 obj\n", i + 1).as_bytes());
            out.extend_from_slice(body.as_deref().unwrap_or(b"null"));
            out.extend_from_slice(b"\nendobj\n");
        }
        let xref = out.len();
        out.extend_from_slice(format!("xref\n0 {}\n0000000000 65535 f \n", self.objects.len() + 1).as_bytes());
        for off in offsets {
            out.extend_from_slice(format!("{off:010} 00000 n \n").as_bytes());
        }
        out.extend_from_slice(
            format!("trailer\n<< /Size {} /Root {root} 0 R {trailer_extra} >>\nstartxref\n{xref}\n%%EOF\n", self.objects.len() + 1)
                .as_bytes(),
        );
        out
    }
}

/// One page of a generated document.
pub struct PageSpec {
    /// Extra page dictionary entries, e.g. "/Rotate 90 /MediaBox [0 0 300 400]" (default media
    /// box: US Letter).
    pub entries: String,
    pub content: Vec<u8>,
}

impl PageSpec {
    pub fn new(entries: &str, content: &str) -> Self {
        Self { entries: entries.to_string(), content: content.as_bytes().to_vec() }
    }
}

/// Builds pages with a Helvetica font /F1 (standard 14, not embedded) under one page tree.
/// Returns (builder, catalog id, page ids); the caller adds catalog entries via `catalog_extra`.
pub fn document(pages: &[PageSpec], catalog_extra: &str) -> (PdfBuilder, u32, Vec<u32>) {
    let mut b = PdfBuilder::new();
    let catalog = b.reserve();
    let tree = b.reserve();
    let font = b.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>");
    let mut ids = Vec::new();
    for p in pages {
        let content = b.stream("", &p.content);
        let media = if p.entries.contains("/MediaBox") { "" } else { "/MediaBox [0 0 612 792]" };
        let page = b.add(format!(
            "<< /Type /Page /Parent {tree} 0 R {media} /Resources << /Font << /F1 {font} 0 R >> >> /Contents {content} 0 R {} >>",
            p.entries
        ));
        ids.push(page);
    }
    let kids: Vec<String> = ids.iter().map(|id| format!("{id} 0 R")).collect();
    b.set(tree, format!("<< /Type /Pages /Kids [{}] /Count {} >>", kids.join(" "), ids.len()));
    b.set(catalog, format!("<< /Type /Catalog /Pages {tree} 0 R {catalog_extra} >>"));
    (b, catalog, ids)
}

/// A finished document of `pages` (no extra catalog entries).
pub fn simple(pages: &[PageSpec]) -> Vec<u8> {
    let (b, catalog, _) = document(pages, "");
    b.finish(catalog, "")
}

/// A page that shows `text` with Helvetica at `size` at (x, y).
pub fn text_content(x: f64, y: f64, size: f64, text: &str) -> String {
    format!("BT /F1 {size} Tf {x} {y} Td ({text}) Tj ET")
}
