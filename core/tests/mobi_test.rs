use std::path::Path;

fn fixture() -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/sample.epub")
        .to_string_lossy()
        .into_owned()
}

#[test]
fn converts_epub_to_readable_mobi() {
    let tmp = tempfile::tempdir().unwrap();
    let out = tmp.path().join("book.mobi");
    let out_s = out.to_string_lossy().into_owned();

    katalog::mobi::epub_to_mobi(&fixture(), &out_s).expect("convert");

    // Oracle: the `mobi` crate must parse what we wrote.
    let m = mobi::Mobi::from_path(&out).expect("mobi crate reads our output");
    assert_eq!(m.title(), "The Zen of Katalog");
    assert_eq!(m.author().as_deref(), Some("Ada Lovelace"));
    assert_eq!(m.isbn().as_deref(), Some("9781234567897"));

    // The chapter text must survive into the first uncompressed text record.
    let recs = m.raw_records();
    let record1 = recs.records()[1].content;
    let text = String::from_utf8_lossy(record1).into_owned();
    assert!(text.contains("Hello"), "chapter body text present: {text:?}");
    assert!(text.contains("Chapter 1"), "chapter heading present");
}

#[test]
fn container_ids_and_content_range_are_valid() {
    let tmp = tempfile::tempdir().unwrap();
    let out = tmp.path().join("book.mobi");
    katalog::mobi::epub_to_mobi(&fixture(), &out.to_string_lossy()).unwrap();
    let data = std::fs::read(out).unwrap();
    let u16_at = |n| u16::from_be_bytes(data[n..n + 2].try_into().unwrap());
    let u32_at = |n| u32::from_be_bytes(data[n..n + 4].try_into().unwrap());
    let records = u16_at(76) as usize;
    let record0 = u32_at(78) as usize;
    assert_eq!(u16_at(record0), 1, "text records are uncompressed");
    let max_id = (0..records)
        .map(|i| u32::from_be_bytes([0, data[83 + i * 8], data[84 + i * 8], data[85 + i * 8]]))
        .max().unwrap();
    assert!(u32_at(68) > max_id, "PDB unique-ID seed follows assigned IDs");
    let mobi = record0 + 16;
    let flis = u32_at(mobi + 192);
    assert_eq!(u16_at(mobi + 178) as u32, flis - 1, "content ends before FLIS");
}

#[test]
fn internal_links_become_correct_filepos() {
    let epub = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/nav.epub");
    let tmp = tempfile::tempdir().unwrap();
    let out = tmp.path().join("nav.mobi");
    katalog::mobi::epub_to_mobi(&epub.to_string_lossy(), &out.to_string_lossy()).unwrap();

    // Small fixture => single text record 1.
    let m = mobi::Mobi::from_path(&out).unwrap();
    let recs = m.raw_records();
    let text = String::from_utf8_lossy(recs.records()[1].content);

    // Every internal link resolved to a non-zero, in-bounds byte offset...
    let mut filepos = Vec::new();
    for (i, _) in text.match_indices("filepos=\"") {
        let v = &text[i + 9..i + 19];
        filepos.push(v.parse::<usize>().unwrap());
    }
    assert_eq!(filepos.len(), 2, "two internal links rewritten");
    assert!(filepos.iter().all(|&o| o > 0 && o < text.len()), "offsets in bounds: {filepos:?}");

    // ...and the #mid link points exactly at the <p id="mid"> element.
    let mid = text.find("<p id=\"mid\"").expect("mid anchor present");
    assert!(filepos.contains(&mid), "a filepos targets the #mid anchor at {mid}: {filepos:?}");
    // No internal href left behind for the rewritten links.
    assert!(!text.contains("href=\"ch2.xhtml"), "internal href replaced");
}

#[test]
fn same_named_chapters_in_different_folders_link_correctly() {
    use std::io::Write;
    let tmp = tempfile::tempdir().unwrap();
    let epub = tmp.path().join("dup.epub");
    let mut z = zip::ZipWriter::new(std::fs::File::create(&epub).unwrap());
    let stored = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Stored);
    let xhtml = |body: &str| format!("<html><body>{body}</body></html>");
    let files: Vec<(&str, String)> = vec![
        ("mimetype", "application/epub+zip".into()),
        ("META-INF/container.xml", r#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#.into()),
        ("OEBPS/content.opf", r#"<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">dup</dc:identifier><dc:title>Dup</dc:title><dc:creator>T</dc:creator><dc:language>en</dc:language></metadata><manifest><item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/><item id="i" href="intro.xhtml" media-type="application/xhtml+xml"/><item id="a" href="part-one/chapter.xhtml" media-type="application/xhtml+xml"/><item id="b" href="part-two/chapter.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="i"/><itemref idref="a"/><itemref idref="b"/></spine></package>"#.into()),
        ("OEBPS/nav.xhtml", r#"<html xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><ol><li><a href="part-one/chapter.xhtml">One</a></li><li><a href="part-two/chapter.xhtml">Two</a></li></ol></nav></body></html>"#.into()),
        ("OEBPS/intro.xhtml", xhtml(r#"<p><a href="part-one/chapter.xhtml">go1</a> <a href="./part-two/chapter.xhtml">go2</a></p>"#)),
        ("OEBPS/part-one/chapter.xhtml", xhtml("<h1>ALPHA</h1>")),
        ("OEBPS/part-two/chapter.xhtml", xhtml("<h1>BETA</h1>")),
    ];
    for (name, content) in &files {
        z.start_file(*name, stored).unwrap();
        z.write_all(content.as_bytes()).unwrap();
    }
    z.finish().unwrap();

    let out = tmp.path().join("dup.mobi");
    katalog::mobi::epub_to_mobi(&epub.to_string_lossy(), &out.to_string_lossy()).unwrap();
    let m = mobi::Mobi::from_path(&out).unwrap();
    let recs = m.raw_records();
    let text = String::from_utf8_lossy(recs.records()[1].content);

    let filepos: Vec<usize> = text
        .match_indices("filepos=\"")
        .map(|(i, _)| text[i + 9..i + 19].parse().unwrap())
        .collect();
    assert_eq!(filepos.len(), 2, "two links: {filepos:?}");
    assert_ne!(filepos[0], filepos[1], "links must not collide");
    assert!(text[filepos[0]..].starts_with("<h1>ALPHA"), "first link -> part-one");
    assert!(text[filepos[1]..].starts_with("<h1>BETA"), "second link -> part-two");
}

/// Build an EPUB whose spine is `intro` (OEBPS/Text/intro.xhtml, containing
/// `intro_body`) then `two` (at `two_path` under OEBPS), plus a PNG at
/// `png_path` under OEBPS; return the MOBI text record and image count.
fn path_epub_text(intro_body: &str, two_path: &str, png_path: &str) -> String {
    use std::io::Write;
    let tmp = tempfile::tempdir().unwrap();
    let epub = tmp.path().join("p.epub");
    let mut z = zip::ZipWriter::new(std::fs::File::create(&epub).unwrap());
    let stored = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Stored);
    let enc = |p: &str| p.replace(' ', "%20").replace('(', "%28").replace(')', "%29");
    let mut png = Vec::new();
    image::RgbImage::new(2, 2)
        .write_to(&mut std::io::Cursor::new(&mut png), image::ImageFormat::Png)
        .unwrap();
    let opf = format!(
        r#"<?xml version="1.0" encoding="utf-8"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="id">p</dc:identifier><dc:title>P</dc:title><dc:creator>T</dc:creator><dc:language>en</dc:language></metadata><manifest><item id="i" href="Text/intro.xhtml" media-type="application/xhtml+xml"/><item id="t" href="{}" media-type="application/xhtml+xml"/><item id="p" href="{}" media-type="image/png"/></manifest><spine><itemref idref="i"/><itemref idref="t"/></spine></package>"#,
        enc(two_path),
        enc(png_path)
    );
    let xhtml = |body: &str| format!("<html><body>{body}</body></html>").into_bytes();
    let files: Vec<(String, Vec<u8>)> = vec![
        ("mimetype".into(), b"application/epub+zip".to_vec()),
        ("META-INF/container.xml".into(), br#"<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>"#.to_vec()),
        ("OEBPS/content.opf".into(), opf.into_bytes()),
        ("OEBPS/Text/intro.xhtml".into(), xhtml(intro_body)),
        (format!("OEBPS/{two_path}"), xhtml("<h1>TWO</h1>")),
        (format!("OEBPS/{png_path}"), png),
    ];
    for (name, content) in &files {
        z.start_file(name.as_str(), stored).unwrap();
        z.write_all(content).unwrap();
    }
    z.finish().unwrap();

    let out = tmp.path().join("p.mobi");
    katalog::mobi::epub_to_mobi(&epub.to_string_lossy(), &out.to_string_lossy()).unwrap();
    let m = mobi::Mobi::from_path(&out).unwrap();
    let recs = m.raw_records();
    String::from_utf8_lossy(recs.records()[1].content).into_owned()
}

fn assert_link_and_image(text: &str) {
    assert!(text.contains("recindex=\"00001\""), "image resolved");
    let i = text.find("filepos=\"").expect("link kept");
    let pos: usize = text[i + 9..i + 19].parse().unwrap();
    assert!(text[pos..].starts_with("<h1>TWO"), "link -> second doc");
}

#[test]
fn percent_encoded_hrefs_resolve_against_encoded_manifest_keys() {
    let text = path_epub_text(
        r#"<img src="../Img%20(1)/p.png"/><a href="../Img%20(1)/two.xhtml">go</a>"#,
        "Img (1)/two.xhtml",
        "Img (1)/p.png",
    );
    assert_link_and_image(&text);
}

#[test]
fn unique_basename_resolves_case_mismatch_and_missing_dotdot() {
    let text = path_epub_text(
        r#"<img src="../images/p.png"/><a href="Pages/two.xhtml">go</a>"#,
        "Pages/two.xhtml",
        "Images/p.png",
    );
    assert_link_and_image(&text);
    let text = path_epub_text(
        r#"<img src="Images/p.png"/><a href="../pages/two.xhtml">go</a>"#,
        "Pages/two.xhtml",
        "Images/p.png",
    );
    assert_link_and_image(&text);
}
