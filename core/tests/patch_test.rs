//! Cross-process groundwork: meta table, open_existing, update_fields, in-place import dedupe.

use katalog::library::BookPatch;
use katalog::Library;
use std::path::Path;

fn fixture() -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/sample.epub")
        .to_string_lossy()
        .into_owned()
}

fn paths(tmp: &Path) -> (String, String) {
    (
        tmp.join("library.db").to_string_lossy().into_owned(),
        tmp.join("books").to_string_lossy().into_owned(),
    )
}

#[test]
fn open_existing_reads_books_dir_from_meta() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, books) = paths(tmp.path());
    let lib = Library::open(db.clone(), books).unwrap();
    let id = lib.import(fixture(), true, true).unwrap().id;

    let other = Library::open_existing(&db).unwrap();
    assert_eq!(other.get(id).unwrap().unwrap().title, "The Zen of Katalog");
    // Same books folder: an edit reorganizes the managed file like the app would.
    let patch = BookPatch { title: Some("Renamed".into()), ..Default::default() };
    let b = other.update_fields(id, patch).unwrap();
    assert!(b.file_path.ends_with("/books/Ada Lovelace/Renamed - Ada Lovelace.epub"), "{}", b.file_path);
}

#[test]
fn open_existing_on_missing_db_errors_and_creates_nothing() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, _) = paths(tmp.path());
    assert!(Library::open_existing(&db).is_err());
    assert_eq!(std::fs::read_dir(tmp.path()).unwrap().count(), 0);
}

#[test]
fn open_existing_without_meta_errors() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, books) = paths(tmp.path());
    drop(Library::open(db.clone(), books).unwrap());
    // A db from before `meta` existed.
    rusqlite::Connection::open(&db).unwrap().execute_batch("DROP TABLE meta").unwrap();
    let err = Library::open_existing(&db).err().expect("must fail").to_string();
    assert!(err.contains("Open the current version of Katalog"), "{err}");
}

#[test]
fn update_fields_changes_only_given_fields_and_clearing_series_clears_index() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, books) = paths(tmp.path());
    let lib = Library::open(db, books).unwrap();
    let book = lib.import(fixture(), true, true).unwrap();

    let set = BookPatch {
        series: Some(Some("Pioneers".into())),
        series_index: Some(Some(2.0)),
        publisher: Some(Some("Katalog Press".into())),
        ..Default::default()
    };
    let b = lib.update_fields(book.id, set).unwrap();
    assert_eq!((b.series.as_deref(), b.series_index), (Some("Pioneers"), Some(2.0)));
    assert_eq!(b.title, book.title);
    assert_eq!(b.authors, book.authors);
    assert_eq!(b.language, book.language);

    let only_title = BookPatch { title: Some("Other".into()), ..Default::default() };
    let b = lib.update_fields(book.id, only_title).unwrap();
    assert_eq!(b.title, "Other");
    assert_eq!(b.publisher.as_deref(), Some("Katalog Press"));
    assert_eq!(b.series.as_deref(), Some("Pioneers"));
    assert_eq!(b.series_index, Some(2.0));

    let clear = BookPatch { series: Some(None), ..Default::default() };
    let b = lib.update_fields(book.id, clear).unwrap();
    assert_eq!((b.series.clone(), b.series_index), (None, None));

    let re = katalog::epub::parse(Path::new(&b.file_path)).unwrap();
    assert_eq!(re.title, "Other");
    assert_eq!(re.series, None);
    assert_eq!(re.series_index, None);
    assert_eq!(re.publisher.as_deref(), Some("Katalog Press"));

    assert!(lib.update_fields(9999, BookPatch::default()).is_err());
}

#[test]
fn import_in_place_twice_yields_one_row() {
    let tmp = tempfile::tempdir().unwrap();
    let (db, books) = paths(tmp.path());
    let lib = Library::open(db, books).unwrap();
    let a = lib.import(fixture(), false, false).unwrap();
    let b = lib.import(fixture(), false, false).unwrap();
    assert_eq!(a.id, b.id);
    assert_eq!(lib.list().unwrap().len(), 1);
}
