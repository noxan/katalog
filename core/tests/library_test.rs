use std::path::Path;

fn fixture() -> String {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/sample.epub")
        .to_string_lossy()
        .into_owned()
}

#[test]
fn import_list_get_remove_roundtrip() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();

    let lib = katalog::Library::open(db, books).unwrap();

    // import (copy + organize)
    let book = lib.import(fixture(), true, true).unwrap();
    assert_eq!(book.title, "The Zen of Katalog");
    assert_eq!(book.authors, vec!["Ada Lovelace", "Alan Turing"]);
    assert!(Path::new(&book.file_path).exists(), "epub copied into library");
    // Flat "Author/Title - Author.ext" layout: file sits directly under the
    // author folder, no per-title subfolder, and is self-named.
    let fp = Path::new(&book.file_path);
    assert_eq!(
        fp.file_name().unwrap().to_str().unwrap(),
        "The Zen of Katalog - Ada Lovelace.epub"
    );
    assert_eq!(fp.parent().unwrap().file_name().unwrap().to_str().unwrap(), "Ada Lovelace");
    let cover = book.cover_path.clone().expect("cover cached");
    assert!(Path::new(&cover).exists(), "cover written");

    // list + get
    assert_eq!(lib.list().unwrap().len(), 1);
    assert_eq!(lib.get(book.id).unwrap().unwrap().title, book.title);

    // transfer prep returns the managed path
    assert_eq!(lib.prepare_transfer(book.id).unwrap(), book.file_path);

    // remove deletes row and managed folder
    lib.remove(book.id).unwrap();
    assert!(lib.list().unwrap().is_empty());
    assert!(lib.get(book.id).unwrap().is_none());
    assert!(!Path::new(&book.file_path).exists(), "managed file removed");
}

#[test]
fn find_duplicate_matches_existing_and_carries_preview() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();

    let lib = katalog::Library::open(db, books).unwrap();

    // No library yet → no duplicate.
    assert!(lib.find_duplicate(fixture()).unwrap().is_none());

    let book = lib.import(fixture(), true, true).unwrap();

    // Re-importing the same epub is now flagged as a duplicate.
    let hit = lib.find_duplicate(fixture()).unwrap().expect("duplicate found");
    assert_eq!(hit.existing.id, book.id);
    assert_eq!(hit.incoming_title, "The Zen of Katalog");
    assert!(hit.incoming_cover.map(|c| !c.is_empty()).unwrap_or(false));
}

#[test]
fn import_batch_imports_once_and_flags_duplicates_within_the_batch() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();

    // A second copy of the same book, plus a file that isn't an epub at all.
    let copy = tmp.path().join("copy.epub");
    std::fs::copy(fixture(), &copy).unwrap();
    let junk = tmp.path().join("broken.epub");
    std::fs::write(&junk, b"not an epub").unwrap();

    let lib = katalog::Library::open(db, books).unwrap();
    let out = lib
        .import_batch(
            vec![
                fixture(),
                copy.to_string_lossy().into_owned(),
                junk.to_string_lossy().into_owned(),
            ],
            true,
            true,
        )
        .unwrap();

    assert_eq!(out.len(), 3);
    use katalog::ImportOutcome::{Duplicate, Failed, Imported};
    let Imported { id } = out[0] else { panic!("first copy should be imported") };
    assert_eq!(id, lib.list().unwrap()[0].id);
    // The duplicate is caught against the book imported earlier in this same
    // batch, not just against what was already in the library.
    let Duplicate { hit } = &out[1] else { panic!("second copy flagged as duplicate") };
    assert_eq!(hit.existing.title, "The Zen of Katalog");
    assert!(matches!(&out[2], Failed { reason } if !reason.is_empty()), "unreadable file reported, batch continues");
    assert_eq!(lib.list().unwrap().len(), 1, "only one book indexed");
}

#[test]
fn file_keys_reads_epub_and_falls_back_for_unparseable_mobi() {
    // Real epub → keys derived from parsed metadata.
    let keys = katalog::library::file_keys(fixture()).unwrap();
    assert!(keys.contains(&"title:thezenofkatalog".to_string()));

    // Garbage .azw3 must not panic; it falls back to the filename as title.
    let tmp = tempfile::tempdir().unwrap();
    let f = tmp.path().join("Some Great Book.azw3");
    std::fs::write(&f, b"not a real mobi file").unwrap();
    let keys = katalog::library::file_keys(f.to_string_lossy().into_owned()).unwrap();
    assert!(keys.contains(&"title:somegreatbook".to_string()));
}

#[test]
fn file_authors_reads_epub_and_is_empty_for_unparseable_files() {
    assert!(!katalog::library::file_authors(fixture()).is_empty());

    let tmp = tempfile::tempdir().unwrap();
    let f = tmp.path().join("Some Great Book.azw3");
    std::fs::write(&f, b"not a real mobi file").unwrap();
    assert!(katalog::library::file_authors(f.to_string_lossy().into_owned()).is_empty());
}

#[test]
fn import_in_place_does_not_copy_or_delete_source() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();

    // A source epub living OUTSIDE the library folder.
    let external = tmp.path().join("external.epub");
    std::fs::copy(fixture(), &external).unwrap();
    let external = external.to_string_lossy().into_owned();

    let lib = katalog::Library::open(db, books).unwrap();
    let book = lib.import(external.clone(), false, false).unwrap();

    // Referenced in place: file_path is the original, still there.
    assert_eq!(book.file_path, external);
    assert!(book.cover_path.is_some(), "cover cached even without copy");

    // Removing must NOT delete the user's original file.
    lib.remove(book.id).unwrap();
    assert!(Path::new(&external).exists(), "external source preserved on remove");
}

#[test]
fn import_never_overwrites_an_existing_file() {
    for organize in [true, false] {
        let tmp = tempfile::tempdir().unwrap();
        let db = tmp.path().join("library.db").to_string_lossy().into_owned();
        let books = tmp.path().join("books").to_string_lossy().into_owned();
        let lib = katalog::Library::open(db, books).unwrap();

        let a = lib.import(fixture(), true, organize).unwrap();
        let b = lib.import(fixture(), true, organize).unwrap();
        assert_ne!(a.file_path, b.file_path, "organize={organize}");
        assert!(Path::new(&a.file_path).exists());
        assert!(Path::new(&b.file_path).exists());
    }
}

#[test]
fn move_books_relocates_managed_files_and_leaves_referenced_ones() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let old_dir = tmp.path().join("books");
    let new_dir = tmp.path().join("elsewhere");
    let lib = katalog::Library::open(db.clone(), old_dir.to_string_lossy().into_owned()).unwrap();

    let managed = lib.import(fixture(), true, true).unwrap();
    let external = tmp.path().join("external.epub");
    std::fs::copy(fixture(), &external).unwrap();
    let referenced = lib.import(external.to_string_lossy().into_owned(), false, false).unwrap();

    let failed = lib.move_books(new_dir.to_string_lossy().into_owned()).unwrap();
    assert!(failed.is_empty(), "{failed:?}");

    let moved = lib.get(managed.id).unwrap().unwrap();
    let rel = Path::new(&managed.file_path).strip_prefix(&old_dir).unwrap();
    assert_eq!(Path::new(&moved.file_path), new_dir.join(rel), "relative path kept");
    assert!(Path::new(&moved.file_path).exists());
    assert!(!Path::new(&managed.file_path).exists(), "old file gone");
    assert_eq!(std::fs::read_dir(&old_dir).unwrap().count(), 0, "empty folders pruned");
    assert_eq!(lib.get(referenced.id).unwrap().unwrap().file_path, referenced.file_path);
    assert!(external.exists(), "referenced file untouched");

    // Reopened on the new folder, the book is managed there: remove deletes it.
    let lib = katalog::Library::open(db, new_dir.to_string_lossy().into_owned()).unwrap();
    lib.remove(moved.id).unwrap();
    assert!(!Path::new(&moved.file_path).exists());
}

#[test]
fn import_gives_a_percent_encoded_cover_a_plain_filename() {
    let tmp = tempfile::tempdir().unwrap();
    // A source whose cover href needs percent-encoding, as Finder can't thumbnail.
    let src = tmp.path().join("src.epub");
    let mut epub = rbook::Epub::open(fixture()).unwrap();
    epub.manifest_mut().cover_image_mut().unwrap().set_href("my%20cover%2C%20(1).png");
    epub.edit().write().save(&src).unwrap();
    let original = std::fs::read(&src).unwrap();

    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();
    let lib = katalog::Library::open(db, books).unwrap();
    let book = lib.import(src.to_string_lossy().into_owned(), true, true).unwrap();

    let imported = rbook::Epub::open(&book.file_path).unwrap();
    let cover = imported.manifest().cover_image().unwrap();
    assert_eq!(cover.href_raw().as_str(), "katalog-cover.png");
    assert!(!cover.read_bytes().unwrap().is_empty());
    assert_eq!(std::fs::read(&src).unwrap(), original, "source untouched");
}

#[test]
fn backfill_fills_empty_columns_once_and_keeps_existing_values() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").to_string_lossy().into_owned();
    let books = tmp.path().join("books").to_string_lossy().into_owned();
    let lib = katalog::Library::open(db.clone(), books).unwrap();
    let book = lib.import(fixture(), true, true).unwrap();

    // Simulate a row from before the parser read these fields.
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch(
        "UPDATE books SET description = NULL, page_count = NULL, publisher = 'Kept',
            isbn = '9a7e80cf-6878-4bb8-839f-481a4795af71';
         PRAGMA user_version = 0;",
    )
    .unwrap();

    assert_eq!(lib.backfill_from_files().unwrap(), 1);
    let got = lib.get(book.id).unwrap().unwrap();
    assert_eq!(got.description, book.description);
    assert_eq!(got.page_count, book.page_count);
    assert_ne!(got.page_count, 0);
    assert_eq!(got.isbn.as_deref(), Some("9781234567897"), "uuid replaced by the file's ISBN");
    assert_eq!(got.publisher.as_deref(), Some("Kept"), "existing values are never overwritten");

    assert_eq!(lib.backfill_from_files().unwrap(), 0, "runs once");
}

#[test]
fn backfill_retries_only_failed_files_after_relaunch() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db").display().to_string();
    let books = tmp.path().join("books").display().to_string();
    let lib = katalog::Library::open(db.clone(), books.clone()).unwrap();
    let good = lib.import(fixture(), true, false).unwrap();
    let broken = lib.import(fixture(), true, false).unwrap();
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute_batch("UPDATE books SET page_count = NULL; PRAGMA user_version = 1;").unwrap();
    std::fs::write(&broken.file_path, []).unwrap();
    assert_eq!(lib.backfill_from_files().unwrap(), 1);
    assert_eq!(lib.get(good.id).unwrap().unwrap().page_count, good.page_count);
    drop(lib);
    std::fs::copy(fixture(), &broken.file_path).unwrap();
    let lib = katalog::Library::open(db, books).unwrap();
    assert_eq!(lib.backfill_from_files().unwrap(), 1);
    assert_eq!(lib.get(broken.id).unwrap().unwrap().page_count, broken.page_count);
    assert_eq!(lib.backfill_from_files().unwrap(), 0);
}

/// A failing index UPDATE after a file moved puts the file back where the row says.
#[test]
fn move_books_failure_moves_the_file_back() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db");
    let old_dir = tmp.path().join("books");
    let new_dir = tmp.path().join("elsewhere");
    let lib = katalog::Library::open(
        db.to_string_lossy().into_owned(),
        old_dir.to_string_lossy().into_owned(),
    )
    .unwrap();
    let book = lib.import(fixture(), true, true).unwrap();

    rusqlite::Connection::open(&db)
        .unwrap()
        .execute_batch(
            "CREATE TRIGGER fail_path BEFORE UPDATE OF file_path ON books
             BEGIN SELECT RAISE(ABORT, 'x'); END;",
        )
        .unwrap();

    let failed = lib.move_books(new_dir.to_string_lossy().into_owned()).unwrap();
    assert_eq!(failed.len(), 1, "{failed:?}");
    let row = lib.get(book.id).unwrap().unwrap();
    assert_eq!(row.file_path, book.file_path);
    assert!(Path::new(&row.file_path).exists(), "file back at the row's path");
    assert!(!new_dir.join(Path::new(&book.file_path).strip_prefix(&old_dir).unwrap()).exists());
}

#[test]
fn remove_keeps_a_file_another_row_now_references() {
    let tmp = tempfile::tempdir().unwrap();
    let db = tmp.path().join("library.db");
    let books = tmp.path().join("books").to_string_lossy().into_owned();
    let lib = katalog::Library::open(db.to_string_lossy().into_owned(), books).unwrap();

    let a = lib.import(fixture(), true, true).unwrap();
    let b = lib.import(fixture(), true, true).unwrap();
    // B was indexed at A's path after A's file was trashed.
    let conn = rusqlite::Connection::open(&db).unwrap();
    conn.execute("UPDATE books SET file_path = ?1 WHERE id = ?2", rusqlite::params![a.file_path, b.id])
        .unwrap();

    lib.remove(a.id).unwrap();
    assert!(Path::new(&a.file_path).exists(), "B's file survives A's removal");
    assert!(lib.get(b.id).unwrap().is_some());
}
