//! Native EPUB → MOBI6 writer.
//!
//! Clean-room from the MOBI/PDB format (mobileread wiki); the `mobi` crate is
//! our reader/oracle in tests. Byte layouts (PDB 78 B, PalmDOC 16 B, MOBI
//! header 232 B, EXTH) match the standard the `mobi` crate parses.
//!
//! ponytail: MOBI6 only, uncompressed text, cover + inline images, flat NCX.
//! AZW3/KF8 and PalmDOC compression are follow-ups.

use percent_encoding::percent_decode_str;
use std::collections::HashMap;
use std::path::Path;

const TEXT_RECORD_SIZE: usize = 4096;
const NONE: u32 = 0xFFFF_FFFF;
const MOBI_HEADER_LEN: u32 = 232;
// Fixed-width filepos=0000000000 placeholders — patched after TOC offsets resolve.
// Calibre's MOBI reader skips writing NCX without a <guide> toc reference.
const HTML_PREFIX: &str = concat!(
    "<html><head>",
    "<meta http-equiv=\"Content-Type\" content=\"text/html; charset=utf-8\">",
    "<guide>",
    "<reference type=\"toc\" title=\"Contents\" filepos=0000000000 />",
    "<reference type=\"text\" title=\"Start\" filepos=0000000000 />",
    "</guide>",
    "</head><body>",
);

/// Convert an epub file to a MOBI6 file on disk.
pub fn epub_to_mobi(epub_path: &str, out_path: &str) -> Result<(), String> {
    let src = read_epub(Path::new(epub_path))?;
    let bytes = build_mobi(&src)?;
    std::fs::write(out_path, bytes).map_err(|e| format!("write mobi: {e}"))
}

struct Source {
    title: String,
    authors: Vec<String>,
    isbn: Option<String>,
    description: Option<String>,
    publisher: Option<String>,
    subjects: Vec<String>,
    publication_date: Option<String>,
    contributors: Vec<String>,
    rights: Option<String>,
    source: Option<String>,
    language: Option<String>,
    series: Option<String>,
    series_index: Option<f64>,
    html: Vec<u8>,
    /// Image records in recindex order (image N is at index N-1).
    images: Vec<Vec<u8>>,
    /// 0-based index into `images` of the cover, for EXTH 201.
    cover_recindex: Option<usize>,
    /// Resolved TOC entries (label + byte offset) for the NCX index.
    toc: Vec<crate::mobi_index::TocEntry>,
}

fn read_epub(path: &Path) -> Result<Source, String> {
    let meta = crate::epub::parse_metadata(path)?;
    let epub = rbook::Epub::open(path).map_err(|e| format!("open epub: {e}"))?;

    // Collect every image once, keyed by normalized container path → 1-based
    // recindex, so the MOBI's `<img recindex>` can point at the right record.
    let mut images: Vec<Vec<u8>> = Vec::new();
    let mut recindex: HashMap<String, usize> = HashMap::new();
    for entry in epub.manifest().images() {
        let href = entry
            .resource()
            .key()
            .value()
            .map(str::to_string)
            .unwrap_or_default();
        let Ok(bytes) = entry.read_bytes() else {
            continue;
        };
        recindex
            .entry(key_path(&href))
            .or_insert(images.len() + 1);
        images.push(optimize_image(bytes));
    }

    // The cover's position among the images (for EXTH 201).
    let cover_recindex = epub
        .manifest()
        .cover_image()
        .and_then(|c| c.resource().key().value().map(key_path))
        .and_then(|b| recindex.get(&b).copied())
        .map(|rec| rec - 1);

    // Flatten the spine into one HTML stream, rewriting <img src> → recindex and
    // internal <a href> → MOBI filepos (byte offset into the text). We track the
    // byte offset of every id anchor and doc start, emit fixed-width filepos
    // placeholders (so offsets stay stable), then patch in the resolved values.
    const SUFFIX: &str = "</body></html>";
    const PAGEBREAK: &str = "<mbp:pagebreak/>";

    let mut body = String::new();
    let mut doc_start: HashMap<String, usize> = HashMap::new();
    let mut id_at: HashMap<(String, String), usize> = HashMap::new();
    let mut links: Vec<Link> = Vec::new();

    let mut first = true;
    let mut reader = epub.reader();
    while let Some(next) = reader.read_next() {
        let data = next.map_err(|e| format!("read spine: {e}"))?;
        let href = key_path(
            data.manifest_entry()
                .resource()
                .key()
                .value()
                .unwrap_or_default(),
        );
        let inner = rewrite_images(body_inner(data.content()), &recindex, &href);

        if !first {
            body.push_str(PAGEBREAK);
        }
        first = false;

        // Byte offset where this document's content begins in the final html.
        let base_off = HTML_PREFIX.len() + body.len();
        doc_start.entry(href.clone()).or_insert(base_off);

        let (rewritten, mut doc_links, doc_ids) = rewrite_links(&inner, &href);
        for l in &mut doc_links {
            l.digit_pos += base_off;
        }
        links.extend(doc_links);
        for (id, pos) in doc_ids {
            id_at.entry((href.clone(), id)).or_insert(base_off + pos);
        }
        body.push_str(&rewritten);
    }

    let mut html = format!("{HTML_PREFIX}{body}{SUFFIX}").into_bytes();

    // Resolve each internal link to its target byte offset (id anchor if the
    // link had a #fragment, else the document start) and patch the placeholder.
    for link in &links {
        let offset = doc_offset(&link.target, link.frag.as_deref(), &doc_start, &id_at).unwrap_or(0);
        write_filepos(&mut html, link.digit_pos, offset);
    }

    // Extract the TOC and resolve each entry to a byte offset, reusing the same
    // anchor maps as the filepos links. Offsets are final: patching filepos above
    // only overwrites fixed-width digits, never shifts bytes.
    let mut toc = Vec::new();
    if let Some(root) = epub.toc().contents() {
        for entry in root.flatten() {
            let label = entry.label().trim();
            let Some(href) = entry.href() else {
                continue;
            };
            if label.is_empty() {
                continue;
            }
            if let Some(off) = resolve_offset(href.as_str(), &doc_start, &id_at) {
                toc.push(crate::mobi_index::TocEntry {
                    label: label.to_string(),
                    offset: off as u32,
                    depth: entry.depth().saturating_sub(1),
                });
            }
        }
    }

    // Point the HTML <guide> at the first TOC target (or body start).
    let guide_pos = toc
        .first()
        .map(|e| e.offset as usize)
        .unwrap_or(HTML_PREFIX.len());
    patch_guide_filepos(&mut html, guide_pos);

    Ok(Source {
        authors: meta.authors,
        isbn: meta.isbn,
        description: meta.description,
        publisher: meta.publisher,
        subjects: meta.subjects,
        publication_date: meta.publication_date,
        contributors: meta.contributors,
        rights: meta.rights,
        source: meta.source,
        language: meta.language,
        series: meta.series,
        series_index: meta.series_index,
        title: meta.title,
        html,
        images,
        cover_recindex,
        toc,
    })
}

/// Resolve a TOC/link href to its byte offset (id anchor if it has a #fragment,
/// else the document start), reusing the flatten pass's anchor maps.
fn resolve_offset(
    href: &str,
    doc_start: &HashMap<String, usize>,
    id_at: &HashMap<(String, String), usize>,
) -> Option<usize> {
    let (target, frag) = internal_target(href, "")?;
    doc_offset(&target, frag.as_deref(), doc_start, id_at)
}

/// Byte offset of `target`'s `frag` anchor, else of the document start.
fn doc_offset(
    target: &str,
    frag: Option<&str>,
    doc_start: &HashMap<String, usize>,
    id_at: &HashMap<(String, String), usize>,
) -> Option<usize> {
    let doc = find_key(doc_start, target)?;
    frag.and_then(|f| id_at.get(&(doc.clone(), f.to_string())).copied())
        .or_else(|| doc_start.get(doc).copied())
}

/// A rewritten internal link awaiting its resolved filepos.
struct Link {
    /// Byte offset in the final html where the filepos digits go.
    digit_pos: usize,
    /// Normalized container path of the target document.
    target: String,
    /// Fragment id, if the link had one.
    frag: Option<String>,
}

const FILEPOS_WIDTH: usize = 10;

/// Overwrite the fixed-width filepos placeholder at `pos` with `offset`.
fn write_filepos(buf: &mut [u8], pos: usize, offset: usize) {
    let s = format!("{offset:0FILEPOS_WIDTH$}");
    let s = &s.as_bytes()[s.len().saturating_sub(FILEPOS_WIDTH)..];
    buf[pos..pos + FILEPOS_WIDTH].copy_from_slice(s);
}

/// Patch the two unquoted `filepos=` placeholders in the HTML `<guide>`.
fn patch_guide_filepos(html: &mut [u8], offset: usize) {
    let needle = b"filepos=";
    let mut from = 0;
    for _ in 0..2 {
        let Some(rel) = html[from..]
            .windows(needle.len())
            .position(|w| w == needle)
        else {
            return;
        };
        let digits = from + rel + needle.len();
        write_filepos(html, digits, offset);
        from = digits + FILEPOS_WIDTH;
    }
}

/// Rewrite internal `<a href>` to `<a filepos="0000000000">` (placeholder, later
/// patched), and record the byte offset of every id/name anchor. Returns the
/// rewritten html, the links (offsets local to the returned string), and the
/// anchors as (id, local offset of the enclosing tag).
fn rewrite_links(inner: &str, base: &str) -> (String, Vec<Link>, Vec<(String, usize)>) {
    let mut out = String::with_capacity(inner.len() + 64);
    let mut links = Vec::new();
    let mut ids = Vec::new();
    let bytes = inner.as_bytes();
    let mut i = 0;

    while i < inner.len() {
        if bytes[i] != b'<' {
            let next = inner[i..].find('<').map_or(inner.len(), |e| i + e);
            out.push_str(&inner[i..next]);
            i = next;
            continue;
        }

        let end = inner[i..].find('>').map_or(inner.len(), |e| i + e + 1);
        let tag = &inner[i..end];
        let tag_out_pos = out.len();

        if let Some(id) = attr_value(tag, "id").or_else(|| attr_value(tag, "name")) {
            ids.push((id.to_string(), tag_out_pos));
        }

        if let Some((hpos, value, hlen)) = find_href(tag) {
            if let Some((target, frag)) = internal_target(value, base) {
                out.push_str(&tag[..hpos]);
                let digit_pos = out.len() + "filepos=\"".len();
                out.push_str("filepos=\"0000000000\"");
                out.push_str(&tag[hpos + hlen..]);
                links.push(Link {
                    digit_pos,
                    target,
                    frag,
                });
                i = end;
                continue;
            }
        }

        out.push_str(tag);
        i = end;
    }

    (out, links, ids)
}

/// Resolve an href against the document at `base` to (normalized target path,
/// fragment). Returns None for external
/// links (http/mailto/etc.), which are left untouched.
fn internal_target(href: &str, base: &str) -> Option<(String, Option<String>)> {
    let href = href.trim();
    if href.is_empty()
        || href.contains("://")
        || href.starts_with("mailto:")
        || href.starts_with("tel:")
        || href.starts_with("//")
    {
        return None;
    }
    let (path, frag) = match href.split_once('#') {
        Some((p, f)) => (p, Some(f.to_string())),
        None => (href, None),
    };
    let target = if path.is_empty() {
        base.to_string()
    } else {
        resolve_path(base, path)
    };
    Some((target, frag))
}

/// Value of `name="..."`/`name='...'` in a tag, matched only at an attribute
/// boundary (preceded by whitespace) so it never matches inside another word.
fn attr_value<'a>(tag: &'a str, name: &str) -> Option<&'a str> {
    let bytes = tag.as_bytes();
    let mut search = 0;
    while let Some(rel) = tag[search..].find(name) {
        let at = search + rel;
        let before = if at == 0 { b'<' } else { bytes[at - 1] };
        let after = at + name.len();
        if matches!(before, b' ' | b'\t' | b'\n' | b'\r') && bytes.get(after) == Some(&b'=') {
            if let Some(&q) = bytes.get(after + 1) {
                if q == b'"' || q == b'\'' {
                    let vs = after + 2;
                    if let Some(e) = tag[vs..].find(q as char) {
                        return Some(&tag[vs..vs + e]);
                    }
                }
            }
        }
        search = at + name.len();
    }
    None
}

/// Locate an `href` attribute, returning (byte pos of "href", value, full length
/// of the `href="value"` span).
fn find_href(tag: &str) -> Option<(usize, &str, usize)> {
    let bytes = tag.as_bytes();
    let mut search = 0;
    while let Some(rel) = tag[search..].find("href") {
        let at = search + rel;
        let before = if at == 0 { b'<' } else { bytes[at - 1] };
        let after = at + 4;
        if matches!(before, b' ' | b'\t' | b'\n' | b'\r') && bytes.get(after) == Some(&b'=') {
            if let Some(&q) = bytes.get(after + 1) {
                if q == b'"' || q == b'\'' {
                    let vs = after + 2;
                    if let Some(e) = tag[vs..].find(q as char) {
                        return Some((at, &tag[vs..vs + e], (vs + e + 1) - at));
                    }
                }
            }
        }
        search = at + 4;
    }
    None
}

/// Keep each embedded image under the MOBI comfort limit, which large images
/// blow past — the Kindle renders those pages slowly. Oversized images are
/// downscaled and JPEG-recompressed (like Calibre); small ones pass through
/// untouched so sharp line-art/diagrams keep their original format.
///
/// ponytail: quality ladder at ≤1600px nearly always lands under the cap; add a
/// second downscale pass only if a pathological image slips through.
fn optimize_image(bytes: Vec<u8>) -> Vec<u8> {
    const MAX_BYTES: usize = 120_000; // stay under the ~127 KB MOBI image limit
    const MAX_DIM: u32 = 1600;

    if bytes.len() <= MAX_BYTES {
        return bytes;
    }
    let Ok(mut img) = image::load_from_memory(&bytes) else {
        return bytes; // undecodable — ship as-is rather than drop it
    };
    if img.width() > MAX_DIM || img.height() > MAX_DIM {
        img = img.resize(MAX_DIM, MAX_DIM, image::imageops::FilterType::Lanczos3);
    }
    let rgb = img.to_rgb8();

    let mut best = bytes;
    for quality in [82u8, 70, 60, 50, 40] {
        let mut buf = Vec::new();
        use image::{ExtendedColorType, ImageEncoder};
        let enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut buf, quality);
        if enc
            .write_image(
                rgb.as_raw(),
                rgb.width(),
                rgb.height(),
                ExtendedColorType::Rgb8,
            )
            .is_err()
        {
            break;
        }
        if buf.len() <= MAX_BYTES {
            return buf;
        }
        if buf.len() < best.len() {
            best = buf;
        }
    }
    best
}

/// Container path without leading slash, with `.`/`..` segments collapsed.
fn normalize_path(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for seg in path.split(['/', '\\']) {
        match seg {
            "" | "." => {}
            ".." => {
                parts.pop();
            }
            s => parts.push(s),
        }
    }
    parts.join("/")
}

/// Resolve `href` (a path, no fragment) relative to the directory of the
/// document at `base`; a leading `/` is container-absolute.
/// The href is percent-decoded, as rbook's manifest keys are (see `key_path`).
fn resolve_path(base: &str, href: &str) -> String {
    let href = percent_decode_str(href).decode_utf8_lossy();
    if href.starts_with('/') {
        return normalize_path(&href);
    }
    let dir = base.rsplit_once('/').map_or("", |(d, _)| d);
    normalize_path(&format!("{dir}/{href}"))
}

/// Normalized, percent-decoded path of an rbook manifest key (which rbook
/// percent-encodes).
fn key_path(key: &str) -> String {
    normalize_path(&percent_decode_str(key).decode_utf8_lossy())
}

/// Key in `map` for a resolved `target`: exact match, else the one key sharing
/// its basename (covers case-mismatched folders and a missing `../`). Same-named
/// files in different folders are ambiguous, so they never fall back.
fn find_key<'a, V>(map: &'a HashMap<String, V>, target: &str) -> Option<&'a String> {
    if let Some((k, _)) = map.get_key_value(target) {
        return Some(k);
    }
    let name = target.rsplit('/').next()?;
    let mut hits = map.keys().filter(|k| k.rsplit('/').next() == Some(name));
    match (hits.next(), hits.next()) {
        (Some(k), None) => Some(k),
        _ => None,
    }
}

/// Rewrite each `<img src="…">` to `<img recindex="000NN">`, resolving the src
/// against the document at `base`. Unmatched images keep their src (harmless — MOBI ignores it).
fn rewrite_images(html: &str, recindex: &HashMap<String, usize>, base: &str) -> String {
    let mut out = String::with_capacity(html.len());
    let mut rest = html;
    while let Some(pos) = rest.find("src=") {
        out.push_str(&rest[..pos]);
        let after = &rest[pos + 4..];
        let quote = after.as_bytes().first().copied();
        if quote == Some(b'"') || quote == Some(b'\'') {
            let q = quote.unwrap() as char;
            if let Some(end) = after[1..].find(q) {
                let value = &after[1..1 + end];
                if let Some(&rec) = find_key(recindex, &resolve_path(base, value)).and_then(|k| recindex.get(k)) {
                    out.push_str(&format!("recindex=\"{rec:05}\""));
                } else {
                    out.push_str(&rest[pos..pos + 4 + 2 + end]); // keep src="value"
                }
                rest = &after[1 + end + 1..];
                continue;
            }
        }
        // Not a normal src attribute — emit "src=" verbatim and move on.
        out.push_str("src=");
        rest = after;
    }
    out.push_str(rest);
    out
}

/// Inner HTML of the first `<body>…</body>`, else the whole document.
fn body_inner(html: &str) -> &str {
    let start = html
        .find("<body")
        .and_then(|i| html[i..].find('>').map(|j| i + j + 1));
    let end = html.rfind("</body>");
    match (start, end) {
        (Some(s), Some(e)) if s <= e => &html[s..e],
        _ => html,
    }
}

fn build_mobi(src: &Source) -> Result<Vec<u8>, String> {
    // Exact 4096-byte records (filepos = record*4096+rem). Overlap trailing
    // leaked a NUL into Kindle text at every seam (e.g. "in al\\0le"); instead
    // pad so boundaries never split a UTF-8 char, then remap filepos/NCX.
    let (mut html, pads) = pad_to_utf8_records(&src.html);
    remap_filepos_values(&mut html, &pads);
    let text_len = html.len() as u32;
    let text_records: Vec<Vec<u8>> = if html.is_empty() {
        vec![Vec::new()]
    } else {
        html.chunks(TEXT_RECORD_SIZE).map(<[u8]>::to_vec).collect()
    };
    let n_text = text_records.len();
    let toc: Vec<_> = src
        .toc
        .iter()
        .map(|e| crate::mobi_index::TocEntry {
            label: e.label.clone(),
            offset: remap_offset(e.offset as usize, &pads) as u32,
            depth: e.depth,
        })
        .collect();

    // Record numbering: 0 = header, 1..=n_text = text, then the NCX index (INDX
    // header, INDX entries, CNCX — must be contiguous, in that order), then
    // images, FLIS, FCIS, EOF.
    let last_text = n_text; // 1-based record index of the last text record
    let n_images = src.images.len();

    let index = crate::mobi_index::build_ncx(&toc, text_len);
    let n_index = if index.is_some() { 3 } else { 0 };
    let first_index_record = last_text + 1; // INDX header record
    let first_image_record = last_text + n_index + 1; // image #1 (recindex 1)
    let flis_index = last_text + n_index + n_images + 1;
    let fcis_index = flis_index + 1;

    let record0 = build_record0(
        src,
        text_len,
        n_text,
        /* first_index_record */
        if index.is_some() {
            first_index_record as u32
        } else {
            NONE
        },
        /* first_image_index */
        if n_images > 0 {
            first_image_record as u32
        } else {
            NONE
        },
        /* first_non_book_index */ (last_text + 1) as u32,
        /* last_content_record */ (flis_index - 1) as u16,
        fcis_index as u32,
        flis_index as u32,
    );

    let mut records: Vec<Vec<u8>> = Vec::with_capacity(n_text + n_index + n_images + 4);
    records.push(record0);
    records.extend(text_records);
    if let Some(idx) = &index {
        records.push(idx.header.clone());
        records.push(idx.entries.clone());
        records.push(idx.cncx.clone());
    }
    records.extend(src.images.iter().cloned());
    records.push(flis_record());
    records.push(fcis_record(text_len));
    records.push(vec![0xE9, 0x8E, 0x0D, 0x0A]); // EOF record

    // PDB and PalmDOC headers store record counts as u16.
    if records.len() > usize::from(u16::MAX) {
        return Err(format!("too many MOBI records: {}", records.len()));
    }
    Ok(write_pdb(&src.title, &records))
}

#[allow(clippy::too_many_arguments)]
fn build_record0(
    src: &Source,
    text_len: u32,
    n_text: usize,
    first_index_record: u32,
    first_image_index: u32,
    first_non_book_index: u32,
    last_content_record: u16,
    fcis_record: u32,
    flis_record: u32,
) -> Vec<u8> {
    let exth = build_exth(src);
    let name = src.title.as_bytes();
    let name_offset = 16 + MOBI_HEADER_LEN as usize + exth.len();

    let mut rec = Vec::new();
    rec.extend_from_slice(&palmdoc_header(text_len, n_text));
    rec.extend_from_slice(&mobi_header(
        name_offset as u32,
        name.len() as u32,
        source_id(src),
        mobi_locale(src.language.as_deref()),
        first_index_record,
        first_image_index,
        first_non_book_index,
        last_content_record,
        fcis_record,
        flis_record,
    ));
    rec.extend_from_slice(&exth);
    rec.extend_from_slice(name);
    rec.extend_from_slice(&[0, 0]);
    while rec.len() % 4 != 0 {
        rec.push(0);
    }
    rec
}

/// Pad so every 4096-byte boundary lands on a UTF-8 character boundary.
/// The pad spaces go where HTML rendering ignores them (after whitespace in text, or before a
/// tag), not at the split point, which is usually mid-word.
/// Returns (padded html, pads as (old_offset_where_pad_is_inserted, n_spaces)).
fn pad_to_utf8_records(html: &[u8]) -> (Vec<u8>, Vec<(usize, usize)>) {
    let mut out = Vec::with_capacity(html.len());
    let mut pads = Vec::new();
    let mut pos = 0;
    let mut in_tag = false;
    while pos < html.len() {
        let remaining = html.len() - pos;
        if remaining <= TEXT_RECORD_SIZE {
            out.extend_from_slice(&html[pos..]);
            break;
        }
        let mut end = pos + TEXT_RECORD_SIZE;
        while end > pos && !is_char_boundary(html, end) {
            end -= 1;
        }
        // shortcut: if a whole record were invalid UTF-8 we'd loop forever; impossible for our HTML.
        let n = TEXT_RECORD_SIZE - (end - pos);
        // Last safe insertion point in [pos, end]: after whitespace in text, else before a tag.
        let (mut after_ws, mut before_tag) = (None, None);
        for i in pos..=end {
            if !in_tag {
                if i > pos && html[i - 1].is_ascii_whitespace() {
                    after_ws = Some(i);
                }
                if html[i] == b'<' {
                    before_tag = Some(i);
                }
            }
            if i < end {
                match html[i] {
                    b'<' => in_tag = true,
                    b'>' => in_tag = false,
                    _ => {}
                }
            }
        }
        if n == 0 {
            out.extend_from_slice(&html[pos..end]);
        } else {
            // ponytail: with no whitespace/tag in the record (e.g. 4 KB of bare CJK) we pad at
            // the split point, which renders as a visible space.
            let at = after_ws.or(before_tag).unwrap_or(end);
            out.extend_from_slice(&html[pos..at]);
            out.extend(std::iter::repeat(b' ').take(n));
            out.extend_from_slice(&html[at..end]);
            pads.push((at, n));
        }
        pos = end;
    }
    (out, pads)
}

fn is_char_boundary(buf: &[u8], i: usize) -> bool {
    i >= buf.len() || buf[i] & 0xC0 != 0x80
}

fn remap_offset(old: usize, pads: &[(usize, usize)]) -> usize {
    old + pads
        .iter()
        .filter(|(at, _)| old >= *at)
        .map(|(_, n)| *n)
        .sum::<usize>()
}

/// Rewrite embedded filepos digit values after padding shifted targets.
fn remap_filepos_values(html: &mut [u8], pads: &[(usize, usize)]) {
    if pads.is_empty() {
        return;
    }
    let needle = b"filepos=";
    let mut search = 0;
    while let Some(rel) = html[search..].windows(needle.len()).position(|w| w == needle) {
        let at = search + rel;
        let mut digits = at + needle.len();
        if html.get(digits) == Some(&b'"') {
            digits += 1;
        }
        if digits + 10 <= html.len() && html[digits..digits + 10].iter().all(u8::is_ascii_digit) {
            let old = std::str::from_utf8(&html[digits..digits + 10])
                .ok()
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            write_filepos(html, digits, remap_offset(old, pads));
            search = digits + 10;
        } else {
            search = at + needle.len();
        }
    }
}

fn palmdoc_header(text_len: u32, n_text: usize) -> [u8; 16] {
    let mut h = [0u8; 16];
    h[0..2].copy_from_slice(&1u16.to_be_bytes()); // compression: none
                                                  // 2..4 unused
    h[4..8].copy_from_slice(&text_len.to_be_bytes());
    h[8..10].copy_from_slice(&(n_text as u16).to_be_bytes());
    h[10..12].copy_from_slice(&(TEXT_RECORD_SIZE as u16).to_be_bytes());
    // 12..14 encryption: none, 14..16 unused
    h
}

/// The 232-byte MOBI header, fields in the exact order the `mobi` crate parses.
#[allow(clippy::too_many_arguments)]
fn mobi_header(
    name_offset: u32,
    name_length: u32,
    unique_id: u32,
    locale: u32,
    first_index_record: u32,
    first_image_index: u32,
    first_non_book_index: u32,
    last_content_record: u16,
    fcis_record: u32,
    flis_record: u32,
) -> Vec<u8> {
    let mut h = Vec::with_capacity(MOBI_HEADER_LEN as usize);
    let u32 = |h: &mut Vec<u8>, v: u32| h.extend_from_slice(&v.to_be_bytes());
    let u16 = |h: &mut Vec<u8>, v: u16| h.extend_from_slice(&v.to_be_bytes());

    h.extend_from_slice(b"MOBI"); // identifier
    u32(&mut h, MOBI_HEADER_LEN); // header_length
    u32(&mut h, 2); // mobi_type: book
    u32(&mut h, 65001); // text_encoding: UTF-8
    u32(&mut h, unique_id); // stable book ID
    u32(&mut h, 6); // gen_version
    u32(&mut h, NONE); // ortho_index
    u32(&mut h, NONE); // inflect_index
    u32(&mut h, NONE); // index_names
    u32(&mut h, NONE); // index_keys
    for _ in 0..6 {
        u32(&mut h, NONE); // extra_indices
    }
    u32(&mut h, first_non_book_index);
    u32(&mut h, name_offset);
    u32(&mut h, name_length);
    u32(&mut h, locale); // Windows-compatible language code
    u32(&mut h, 0); // input_language
    u32(&mut h, 0); // output_language
    u32(&mut h, 6); // format_version
    u32(&mut h, first_image_index);
    u32(&mut h, 0); // first_huff_record
    u32(&mut h, 0); // huff_record_count
    u32(&mut h, 0); // huff_table_offset
    u32(&mut h, 0); // huff_table_length
    u32(&mut h, 0x40); // exth_flags: EXTH present
    h.extend_from_slice(&[0u8; 32]); // unused_0
    u32(&mut h, NONE); // unused_1
    u32(&mut h, NONE); // drm_offset: no DRM
    u32(&mut h, 0); // drm_count
    u32(&mut h, 0); // drm_size
    u32(&mut h, 0); // drm_flags
    h.extend_from_slice(&[0u8; 8]); // unused_2
    u16(&mut h, 1); // first_content_record
    u16(&mut h, last_content_record);
    u32(&mut h, 1); // unknown, conventional MOBI6 value
    u32(&mut h, fcis_record);
    u32(&mut h, 1); // fcis count
    u32(&mut h, flis_record);
    u32(&mut h, 1); // flis count
    u32(&mut h, 0); // unused_6 (u64 hi)
    u32(&mut h, 0); // unused_6 (u64 lo)
    u32(&mut h, NONE); // unknown, conventional MOBI6 value
    u32(&mut h, 0); // first_compilation_data_section_count
    u32(&mut h, NONE); // data_section_count
    u32(&mut h, NONE); // unknown, conventional MOBI6 value
    u32(&mut h, 0); // extra_record_data_flags: no trailing bytes on text records
    u32(&mut h, first_index_record); // first INDX (NCX) record, or NONE

    debug_assert_eq!(h.len(), MOBI_HEADER_LEN as usize);
    h
}

fn build_exth(src: &Source) -> Vec<u8> {
    let mut recs: Vec<(u32, Vec<u8>)> = Vec::new();
    recs.push((503, src.title.clone().into_bytes())); // updated title (Kindle discovery)
    for a in &src.authors {
        recs.push((100, a.clone().into_bytes()));
    }
    if let Some(d) = &src.description {
        recs.push((103, d.clone().into_bytes()));
    }
    if let Some(i) = &src.isbn {
        recs.push((104, i.clone().into_bytes()));
    }
    if let Some(p) = &src.publisher {
        recs.push((101, p.clone().into_bytes()));
    }
    for subject in &src.subjects {
        recs.push((105, subject.clone().into_bytes()));
    }
    if let Some(date) = &src.publication_date {
        recs.push((106, date.clone().into_bytes()));
    }
    for contributor in &src.contributors {
        if !src.authors.contains(contributor)
            && !recs
                .iter()
                .any(|(ty, data)| *ty == 108 && data == contributor.as_bytes())
        {
            recs.push((108, contributor.clone().into_bytes()));
        }
    }
    if let Some(rights) = &src.rights {
        recs.push((109, rights.clone().into_bytes()));
    }
    if let Some(source) = &src.source {
        recs.push((112, source.clone().into_bytes()));
    }
    if let Some(language) = &src.language {
        recs.push((524, language.clone().into_bytes()));
    }
    if let Some(series) = &src.series {
        recs.push((536, series.clone().into_bytes()));
        if let Some(index) = src.series_index {
            recs.push((537, index.to_string().into_bytes()));
        }
    }
    if let Some(cover) = src.cover_recindex {
        recs.push((201, (cover as u32).to_be_bytes().to_vec())); // cover image offset
        recs.push((202, (cover as u32).to_be_bytes().to_vec())); // thumbnail offset
    }

    let mut body = Vec::new();
    for (ty, data) in &recs {
        body.extend_from_slice(&ty.to_be_bytes());
        body.extend_from_slice(&((8 + data.len()) as u32).to_be_bytes());
        body.extend_from_slice(data);
    }

    let unpadded = 12 + body.len();
    let pad = (4 - unpadded % 4) % 4;

    let mut out = Vec::with_capacity(unpadded + pad);
    out.extend_from_slice(b"EXTH");
    out.extend_from_slice(&(unpadded as u32).to_be_bytes());
    out.extend_from_slice(&(recs.len() as u32).to_be_bytes());
    out.extend_from_slice(&body);
    out.resize(unpadded + pad, 0);
    out
}

fn source_id(src: &Source) -> u32 {
    let mut hash = 0x811c_9dc5u32;
    for byte in src
        .title
        .bytes()
        .chain(src.authors.iter().flat_map(|a| a.bytes()))
        .chain(src.isbn.iter().flat_map(|i| i.bytes()))
    {
        hash = (hash ^ byte as u32).wrapping_mul(0x0100_0193);
    }
    hash.max(1)
}

fn mobi_locale(language: Option<&str>) -> u32 {
    match language
        .unwrap_or_default()
        .split(['-', '_'])
        .next()
        .unwrap_or_default()
        .to_ascii_lowercase()
        .as_str()
    {
        "zh" => 4,
        "de" => 7,
        "en" => 9,
        "es" => 10,
        "fr" => 12,
        "it" => 16,
        "ja" => 17,
        "nl" => 19,
        "pt" => 22,
        "ru" => 25,
        _ => 0,
    }
}

/// FLIS record — fixed structure marking end of the book's flow.
fn flis_record() -> Vec<u8> {
    let mut r = b"FLIS".to_vec();
    r.extend_from_slice(&8u32.to_be_bytes());
    r.extend_from_slice(&65u16.to_be_bytes());
    r.extend_from_slice(&0u16.to_be_bytes());
    r.extend_from_slice(&0u32.to_be_bytes());
    r.extend_from_slice(&NONE.to_be_bytes());
    r.extend_from_slice(&1u16.to_be_bytes());
    r.extend_from_slice(&3u16.to_be_bytes());
    r.extend_from_slice(&3u32.to_be_bytes());
    r.extend_from_slice(&1u32.to_be_bytes());
    r.extend_from_slice(&NONE.to_be_bytes());
    r
}

/// FCIS record — fixed structure carrying the text length.
fn fcis_record(text_len: u32) -> Vec<u8> {
    let mut r = b"FCIS".to_vec();
    r.extend_from_slice(&20u32.to_be_bytes());
    r.extend_from_slice(&16u32.to_be_bytes());
    r.extend_from_slice(&1u32.to_be_bytes());
    r.extend_from_slice(&0u32.to_be_bytes());
    r.extend_from_slice(&text_len.to_be_bytes());
    r.extend_from_slice(&0u32.to_be_bytes());
    r.extend_from_slice(&32u32.to_be_bytes());
    r.extend_from_slice(&8u32.to_be_bytes());
    r.extend_from_slice(&1u16.to_be_bytes());
    r.extend_from_slice(&1u16.to_be_bytes());
    r.extend_from_slice(&0u32.to_be_bytes());
    r
}

/// Write the Palm Database container: 78-byte header, record-offset table,
/// 2-byte gap, then records.
fn write_pdb(title: &str, records: &[Vec<u8>]) -> Vec<u8> {
    let n = records.len();
    let data_start = 78 + n * 8 + 2;

    let mut out = Vec::new();
    // name: 32 bytes, null-padded
    let mut name = [0u8; 32];
    let tb = title.as_bytes();
    let len = tb.len().min(31);
    name[..len].copy_from_slice(&tb[..len]);
    out.extend_from_slice(&name);

    out.extend_from_slice(&0u16.to_be_bytes()); // attributes
    out.extend_from_slice(&0u16.to_be_bytes()); // version
    out.extend_from_slice(&0u32.to_be_bytes()); // created
    out.extend_from_slice(&0u32.to_be_bytes()); // modified
    out.extend_from_slice(&0u32.to_be_bytes()); // backup
    out.extend_from_slice(&0u32.to_be_bytes()); // modnum
    out.extend_from_slice(&0u32.to_be_bytes()); // app_info_id
    out.extend_from_slice(&0u32.to_be_bytes()); // sort_info_id
    out.extend_from_slice(b"BOOK"); // type
    out.extend_from_slice(b"MOBI"); // creator
    out.extend_from_slice(&((n * 2) as u32).to_be_bytes()); // unique_id_seed
    out.extend_from_slice(&0u32.to_be_bytes()); // next_record_list_id
    out.extend_from_slice(&(n as u16).to_be_bytes()); // num_records

    let mut offset = data_start;
    for (i, rec) in records.iter().enumerate() {
        out.extend_from_slice(&(offset as u32).to_be_bytes());
        let uid = (i * 2) as u32;
        out.push(0); // attributes
        out.push((uid >> 16) as u8);
        out.push((uid >> 8) as u8);
        out.push(uid as u8);
        offset += rec.len();
    }
    out.extend_from_slice(&[0, 0]); // gap to first record

    for rec in records {
        out.extend_from_slice(rec);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exth_keeps_every_author() {
        let exth = build_exth(&Source {
            title: "Book".into(),
            authors: vec!["Author".into(), "T".into()],
            isbn: None,
            description: None,
            publisher: None,
            subjects: vec![],
            publication_date: None,
            contributors: vec![],
            rights: None,
            source: None,
            language: None,
            series: None,
            series_index: None,
            html: vec![],
            images: vec![],
            cover_recindex: None,
            toc: Vec::new(),
        });
        assert_eq!(u32::from_be_bytes(exth[8..12].try_into().unwrap()), 3);
        assert_eq!(u32::from_be_bytes(exth[12..16].try_into().unwrap()), 503);
        let second = 12 + u32::from_be_bytes(exth[16..20].try_into().unwrap()) as usize;
        assert_eq!(
            u32::from_be_bytes(exth[second..second + 4].try_into().unwrap()),
            100
        );
        let third =
            second + u32::from_be_bytes(exth[second + 4..second + 8].try_into().unwrap()) as usize;
        assert_eq!(
            u32::from_be_bytes(exth[third..third + 4].try_into().unwrap()),
            100
        );
    }

    #[test]
    fn record_layout_matches_mobi6_conventions() {
        let src = Source {
            title: "é".into(),
            authors: vec!["A".into()],
            isbn: None,
            description: None,
            publisher: None,
            subjects: vec![],
            publication_date: None,
            contributors: vec![],
            rights: None,
            source: None,
            language: Some("en".into()),
            series: None,
            series_index: None,
            html: vec![],
            images: vec![],
            cover_recindex: None,
            toc: Vec::new(),
        };
        let rec = build_record0(&src, 0, 1, NONE, NONE, 2, 1, 3, 2);
        let at = |n| u32::from_be_bytes(rec[n..n + 4].try_into().unwrap());
        let title = at(16 + 68) as usize;
        assert_eq!(&rec[title..], &[0xc3, 0xa9, 0, 0]);
        assert_eq!((at(196), at(224), at(232), at(236)), (1, NONE, NONE, NONE));
        assert_ne!(at(32), 0);
        assert_eq!(at(92), 9);
    }

    #[test]
    fn text_records_pad_utf8_splits_to_exact_4096() {
        // "é" is 2 bytes (c3 a9); placed so byte 4096 would split it. No whitespace or tag in
        // the record, so the pad falls back to the split point.
        let text = format!("{}éx", "a".repeat(TEXT_RECORD_SIZE - 1));
        let (padded, pads) = pad_to_utf8_records(text.as_bytes());
        assert_eq!(pads, vec![(TEXT_RECORD_SIZE - 1, 1)]);
        assert_eq!(padded.len() % TEXT_RECORD_SIZE, 3); // "éx" = 3 bytes in last rec
        let recs: Vec<_> = padded.chunks(TEXT_RECORD_SIZE).collect();
        assert_eq!(recs[0].len(), TEXT_RECORD_SIZE);
        assert!(std::str::from_utf8(recs[0]).is_ok());
        assert!(recs[0].ends_with(b" ")); // one pad space
        assert_eq!(recs[1], b"\xc3\xa9x");
        assert_eq!(remap_offset(TEXT_RECORD_SIZE - 1, &pads), TEXT_RECORD_SIZE);
    }

    fn assert_records_ok(padded: &[u8]) {
        let recs: Vec<_> = padded.chunks(TEXT_RECORD_SIZE).collect();
        for r in &recs[..recs.len() - 1] {
            assert_eq!(r.len(), TEXT_RECORD_SIZE);
            assert!(std::str::from_utf8(r).is_ok());
        }
    }

    #[test]
    fn pad_goes_after_earlier_space_not_mid_word() {
        // "ab " + 4089 a + "caf" = 4095 bytes, so "é" straddles the boundary.
        let text = format!("ab {}caf\u{e9}x", "a".repeat(TEXT_RECORD_SIZE - 7));
        let (padded, pads) = pad_to_utf8_records(text.as_bytes());
        assert_eq!(pads, vec![(3, 1)]);
        assert_eq!(&padded[..4], b"ab  ");
        assert!(padded.windows(5).any(|w| w == "café".as_bytes()));
        assert_records_ok(&padded);
        assert_eq!(remap_offset(2, &pads), 2);
        assert_eq!(remap_offset(3, &pads), 4);
        assert_eq!(remap_offset(4000, &pads), 4001);
    }

    #[test]
    fn pad_never_lands_inside_a_tag() {
        let tag = "<a href=\"x\" filepos=\"0000000000\">";
        let text = format!("{tag}{}\u{e9}x", "a".repeat(TEXT_RECORD_SIZE - tag.len() - 1));
        let (padded, pads) = pad_to_utf8_records(text.as_bytes());
        // Spaces inside the tag are skipped; the tag start is the only safe point.
        assert_eq!(pads, vec![(0, 1)]);
        assert_eq!(&padded[..1], b" ");
        assert_eq!(&padded[1..1 + tag.len()], tag.as_bytes());
        assert_records_ok(&padded);
    }

    #[test]
    fn html_declares_utf8_for_kindle_renderers() {
        assert!(HTML_PREFIX.contains("charset=utf-8"));
    }

    #[test]
    fn exth_preserves_source_metadata_and_repeats_multi_value_fields() {
        let exth = build_exth(&Source {
            title: "Book".into(),
            authors: vec!["Author".into()],
            isbn: None,
            description: None,
            publisher: Some("Publisher".into()),
            subjects: vec!["One".into(), "Two".into()],
            publication_date: Some("2024-01-02".into()),
            contributors: vec![
                "Author".into(),
                "Editor".into(),
                "Editor".into(),
                "Translator".into(),
            ],
            rights: Some("Copyright".into()),
            source: Some("Source edition".into()),
            language: Some("de".into()),
            series: Some("Saga".into()),
            series_index: Some(2.5),
            html: vec![],
            images: vec![],
            cover_recindex: None,
            toc: Vec::new(),
        });
        let mut records = Vec::new();
        let mut offset = 12;
        for _ in 0..u32::from_be_bytes(exth[8..12].try_into().unwrap()) {
            let ty = u32::from_be_bytes(exth[offset..offset + 4].try_into().unwrap());
            let len = u32::from_be_bytes(exth[offset + 4..offset + 8].try_into().unwrap()) as usize;
            records.push((
                ty,
                String::from_utf8_lossy(&exth[offset + 8..offset + len]).into_owned(),
            ));
            offset += len;
        }
        assert_eq!(records.iter().filter(|(ty, _)| *ty == 105).count(), 2);
        assert_eq!(records.iter().filter(|(ty, _)| *ty == 108).count(), 2);
        for expected in [
            (101, "Publisher"),
            (106, "2024-01-02"),
            (109, "Copyright"),
            (112, "Source edition"),
            (524, "de"),
            (536, "Saga"),
            (537, "2.5"),
        ] {
            assert!(records
                .iter()
                .any(|(ty, value)| (*ty, value.as_str()) == expected));
        }
        assert!(!records.iter().any(|(ty, _)| matches!(ty, 113 | 501)));
    }
}
