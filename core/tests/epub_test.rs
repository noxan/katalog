use std::path::Path;

#[test]
fn parses_metadata_and_cover() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sample.epub");
    let e = katalog::epub::parse(&fixture).expect("parse fixture");

    assert_eq!(e.title, "The Zen of Katalog");
    assert_eq!(e.authors, vec!["Ada Lovelace", "Alan Turing"]);
    assert_eq!(e.language.as_deref(), Some("en"));
    // Stored bare: the fixture writes it as urn:isbn:9781234567897.
    assert_eq!(e.isbn.as_deref(), Some("9781234567897"));
    assert!(e.page_count < 0, "fixture has no declared page list");
    assert!(e.description.is_some());
    assert!(e.cover.map(|c| !c.is_empty()).unwrap_or(false), "cover extracted");
}

#[test]
fn parse_metadata_skips_cover_and_page_count() {
    let fixture = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/sample.epub");
    let full = katalog::epub::parse(&fixture).expect("parse fixture");
    let meta = katalog::epub::parse_metadata(&fixture).expect("parse metadata");

    assert_eq!(meta.title, full.title);
    assert_eq!(meta.authors, full.authors);
    assert_eq!(meta.isbn, full.isbn);
    assert!(meta.cover.is_none());
    assert_eq!(meta.page_count, 0);
}
