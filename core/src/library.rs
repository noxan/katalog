//! The library: a SQLite index plus a managed folder of imported books.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use rusqlite::Connection;

use crate::epub;
use crate::matching;

#[derive(Debug, uniffi::Error)]
pub enum KatalogError {
    Message(String),
}

impl std::fmt::Display for KatalogError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let KatalogError::Message(m) = self;
        write!(f, "{m}")
    }
}
impl std::error::Error for KatalogError {}

impl From<rusqlite::Error> for KatalogError {
    fn from(e: rusqlite::Error) -> Self {
        KatalogError::Message(e.to_string())
    }
}
impl From<std::io::Error> for KatalogError {
    fn from(e: std::io::Error) -> Self {
        KatalogError::Message(e.to_string())
    }
}
impl From<String> for KatalogError {
    fn from(e: String) -> Self {
        KatalogError::Message(e)
    }
}

/// A book as stored in the library.
#[derive(Debug, Clone, uniffi::Record)]
pub struct Book {
    pub id: i64,
    pub title: String,
    pub authors: Vec<String>,
    pub series: Option<String>,
    /// Position within the series (e.g. 3, or 1.5 for a between-books entry).
    pub series_index: Option<f64>,
    /// Absolute path to the cached cover image, if any.
    pub cover_path: Option<String>,
    /// Absolute path to the managed epub file.
    pub file_path: String,
    pub format: String,
    pub isbn: Option<String>,
    pub language: Option<String>,
    pub publisher: Option<String>,
    pub description: Option<String>,
    /// Positive for exact EPUB page-list counts; negative for estimates; zero until cached.
    pub page_count: i64,
    pub added_at: String,
}

/// The editable subset of a book's metadata, applied by [`Library::update`].
/// `cover` carries new image bytes; `None` leaves the current cover untouched.
#[derive(Debug, Clone, uniffi::Record)]
pub struct BookEdit {
    pub title: String,
    pub authors: Vec<String>,
    pub series: Option<String>,
    pub series_index: Option<f64>,
    pub publisher: Option<String>,
    pub isbn: Option<String>,
    pub language: Option<String>,
    pub description: Option<String>,
    /// New cover bytes to set. `None` leaves the cover untouched — unless
    /// `remove_cover` is set, which drops it entirely.
    pub cover: Option<Vec<u8>>,
    pub remove_cover: bool,
}

/// A partial edit for [`Library::update_fields`]. Outer `None` leaves a field
/// unchanged; for the nullable ones, inner `None` clears it.
#[derive(Debug, Clone, Default)]
pub struct BookPatch {
    pub title: Option<String>,
    pub authors: Option<Vec<String>>,
    pub series: Option<Option<String>>,
    pub series_index: Option<Option<f64>>,
    pub publisher: Option<Option<String>>,
    pub isbn: Option<Option<String>>,
    pub language: Option<String>,
    pub description: Option<Option<String>>,
}

/// A pending import that matches a book already in the library. Carries the
/// incoming book's preview so the UI can show it next to the existing one.
#[derive(Debug, Clone, uniffi::Record)]
pub struct DuplicateHit {
    pub existing: Book,
    pub incoming_title: String,
    pub incoming_authors: Vec<String>,
    pub incoming_cover: Option<Vec<u8>>,
}

/// What happened to one file of an [`Library::import_batch`] call.
#[derive(Debug, Clone, uniffi::Enum)]
pub enum ImportOutcome {
    Imported { id: i64 },
    /// Matched an existing book; left alone for the caller to resolve.
    Duplicate { hit: DuplicateHit },
    /// Unreadable, or it could not be copied or indexed.
    Failed { reason: String },
}

#[derive(uniffi::Object)]
pub struct Library {
    conn: Mutex<Connection>,
    /// Serializes every mutation (file + row together) so overlapping tasks
    /// can't pick the same free path or interleave a move with an edit.
    /// Separate from `conn`, which stays short-held for plain reads.
    write: Mutex<()>,
    /// `library.lock` next to the db: the same serialization across processes
    /// (the app and the MCP server both mutate rows and epub files).
    lock_file: fs::File,
    books_dir: PathBuf,
    covers_dir: PathBuf,
}

#[uniffi::export]
impl Library {
    /// Open (creating if needed) a library. `db_path` is the SQLite file,
    /// `books_dir` the managed folder imported epubs are copied into.
    #[uniffi::constructor]
    pub fn open(db_path: String, books_dir: String) -> Result<Arc<Self>, KatalogError> {
        let books_dir = PathBuf::from(books_dir);
        fs::create_dir_all(&books_dir)?;
        // Covers live next to the db, so they survive changing the books folder
        // and work for in-place (non-copied) imports too.
        let covers_dir = Path::new(&db_path)
            .parent()
            .unwrap_or(Path::new("."))
            .join("Covers");
        fs::create_dir_all(&covers_dir)?;
        if let Some(parent) = Path::new(&db_path).parent() {
            fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(&db_path)?;
        // WAL + a larger page cache: list() scans the whole catalog on refresh.
        conn.execute_batch(
            "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-8000;",
        )?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS books (
                id          INTEGER PRIMARY KEY,
                title       TEXT NOT NULL,
                authors     TEXT NOT NULL DEFAULT '',
                series      TEXT,
                series_index REAL,
                cover_path  TEXT,
                file_path   TEXT NOT NULL,
                format      TEXT NOT NULL DEFAULT 'epub',
                isbn        TEXT,
                language    TEXT,
                publisher   TEXT,
                description TEXT,
                page_count  INTEGER,
                added_at    TEXT NOT NULL DEFAULT (datetime('now'))
            );
            CREATE INDEX IF NOT EXISTS idx_books_added ON books(added_at DESC, id DESC);",
        )?;
        // ponytail: migrate pre-existing DBs; the ADD fails once the column exists, ignore it.
        let _ = conn.execute("ALTER TABLE books ADD COLUMN series_index REAL", []);
        // ponytail: migrate pre-existing DBs; the ADD fails once the column exists, ignore it.
        let _ = conn.execute("ALTER TABLE books ADD COLUMN page_count INTEGER", []);
        normalize_stored_authors(&conn)?;
        // Lets other processes (the MCP server) find the books folder without the app.
        conn.execute_batch("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")?;
        let stored: Option<String> = conn
            .query_row("SELECT value FROM meta WHERE key = 'books_dir'", [], |r| r.get(0))
            .ok();
        let current = books_dir.to_string_lossy();
        if stored.as_deref() != Some(&*current) {
            conn.execute(
                "INSERT OR REPLACE INTO meta (key, value) VALUES ('books_dir', ?1)",
                [&*current],
            )?;
        }
        Ok(Arc::new(Library {
            conn: Mutex::new(conn),
            write: Mutex::new(()),
            lock_file: open_lock_file(&db_path)?,
            books_dir,
            covers_dir,
        }))
    }

    /// Index an epub and cache its cover.
    /// - `copy`: copy the file into the library (Apple Music "copy files").
    ///   When false, the library references the file in place.
    /// - `organize`: when copying, sort into `Author/Title/` folders.
    pub fn import(&self, epub_path: String, copy: bool, organize: bool) -> Result<Book, KatalogError> {
        // Held across the parse too: simplest, and an import is one logical write.
        let _w = self.write_lock();
        // An in-place file may already be indexed (the app's restored-files scan
        // can race a rename); never index one file twice.
        if !copy {
            use rusqlite::OptionalExtension;
            let existing: Option<i64> = self
                .lock()
                .query_row("SELECT id FROM books WHERE file_path = ?1", [&epub_path], |r| r.get(0))
                .optional()?;
            if let Some(book) = existing.map(|id| self.get(id)).transpose()?.flatten() {
                return Ok(book);
            }
        }
        let src = PathBuf::from(&epub_path);
        let meta = epub::parse(&src)?;
        self.index_parsed(meta, &src, copy, organize)
    }

    pub fn list(&self) -> Result<Vec<Book>, KatalogError> {
        let conn = self.lock();
        let mut stmt = conn.prepare(&format!("{SELECT} ORDER BY added_at DESC, id DESC"))?;
        let rows = stmt.query_map([], row_to_book)?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn get(&self, id: i64) -> Result<Option<Book>, KatalogError> {
        let conn = self.lock();
        let mut stmt = conn.prepare(&format!("{SELECT} WHERE id = ?1"))?;
        let mut rows = stmt.query_map([id], row_to_book)?;
        match rows.next() {
            Some(r) => Ok(Some(r?)),
            None => Ok(None),
        }
    }

    /// Populate the page count for libraries created before this field existed.
    pub fn cache_page_count(&self, id: i64) -> Result<Book, KatalogError> {
        let book = self
            .get(id)?
            .ok_or_else(|| KatalogError::Message(format!("no book with id {id}")))?;
        if book.page_count != 0 {
            return Ok(book);
        }
        let page_count = epub::parse(Path::new(&book.file_path))?.page_count;
        let conn = self.lock();
        conn.execute(
            "UPDATE books SET page_count = ?1 WHERE id = ?2",
            rusqlite::params![page_count, id],
        )?;
        drop(conn);
        self.get(id)?.ok_or_else(|| KatalogError::Message("book vanished after cache".into()))
    }

    /// Metadata that looks inconsistent across the library, for Review mode.
    /// `online` is what series lookups found for these books, if any; `skipped`
    /// the declined suggestion and book keys.
    pub fn review_suggestions(
        &self,
        online: Vec<crate::review::OnlineSeries>,
        skipped: Vec<String>,
    ) -> Result<Vec<crate::review::ReviewSuggestion>, KatalogError> {
        Ok(crate::review::suggest_with(&self.list()?, &online, &skipped))
    }

    /// One-time catch-up for rows imported before the parser read publisher,
    /// series, page count and real ISBNs: re-read each epub and fill columns
    /// that are still empty. Never overwrites a value. Returns rows touched;
    /// 0 once done. Slow on first run (page counts), so call off the main thread.
    pub fn backfill_from_files(&self) -> Result<u32, KatalogError> {
        let rows: Vec<(i64, String, Option<String>, i64)> = {
            let mut conn = self.lock();
            let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
            let version: i64 = tx.query_row("PRAGMA user_version", [], |r| r.get(0))?;
            if version < 2 {
                // Earlier versions had no record of which files failed to parse.
                tx.execute_batch("ALTER TABLE books ADD COLUMN backfill_pending INTEGER NOT NULL DEFAULT 0;
                                  UPDATE books SET backfill_pending = 1;
                                  PRAGMA user_version = 2;")?;
            }
            tx.commit()?;
            let mut stmt = conn.prepare(
                "SELECT id, file_path, isbn, COALESCE(page_count, 0) FROM books WHERE backfill_pending = 1",
            )?;
            let rows = stmt.query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)))?;
            rows.collect::<Result<_, _>>()?
        };
        let mut touched = 0;
        for (id, path, isbn, pages) in rows {
            let path = Path::new(&path);
            // Parse and update under the write lock so a user edit can't land
            // in between and be overwritten. Per row, so the UI (reads, edits)
            // only ever waits for one parse.
            let _w = self.write_lock();
            let parsed = if pages == 0 { epub::parse(path) } else { epub::parse_metadata(path) };
            let Ok(meta) = parsed else { continue };
            // Only repair a stored non-ISBN (old rows hold the package uuid).
            // An empty ISBN stays empty: the user may have cleared it.
            let fixed = match nonempty(&isbn) {
                Some(old) => epub::isbn_from(old).or(meta.isbn),
                None => isbn.clone(),
            };
            touched += self.lock().execute(
                "UPDATE books SET
                    backfill_pending = 0,
                    publisher    = COALESCE(NULLIF(publisher, ''), ?1),
                    description  = COALESCE(NULLIF(description, ''), ?2),
                    series       = COALESCE(NULLIF(series, ''), ?3),
                    series_index = CASE WHEN NULLIF(series, '') IS NULL THEN ?4 ELSE series_index END,
                    page_count   = CASE WHEN COALESCE(page_count, 0) = 0 THEN ?5 ELSE page_count END,
                    isbn         = CASE WHEN isbn IS ?6 THEN ?7 ELSE isbn END
                 WHERE id = ?8 AND file_path = ?9 AND backfill_pending = 1",
                rusqlite::params![
                    meta.publisher, meta.description, meta.series, meta.series_index,
                    meta.page_count, isbn, fixed, id, path.to_string_lossy()
                ],
            )? as u32;
        }
        Ok(touched)
    }

    /// If an epub matches a book already in the library — same ISBN, or same
    /// title (or a shared ISBN) — return the match plus the incoming book's
    /// preview so the UI can compare them. `None` means no duplicate.
    pub fn find_duplicate(&self, epub_path: String) -> Result<Option<DuplicateHit>, KatalogError> {
        let meta = epub::parse(&PathBuf::from(&epub_path))?;
        let incoming = matching::keys_for(&meta.title, meta.isbn.as_deref());
        // ponytail: linear scan; index a normalized key column if libraries grow huge.
        let existing = self.list()?.into_iter().find(|b| {
            matching::shares_key(&incoming, &matching::keys_for(&b.title, b.isbn.as_deref()))
        });
        match existing {
            Some(existing) => Ok(Some(DuplicateHit {
                existing,
                incoming_title: meta.title,
                incoming_authors: normalize_authors(meta.authors),
                incoming_cover: meta.cover,
            })),
            None => Ok(None),
        }
    }

    /// Import many epubs in one pass. Each entry of the result lines up with
    /// `epub_paths`. One bad file never abandons the rest of the batch: it is
    /// reported as `Failed` and the import carries on.
    ///
    /// Doing this per file cost two epub parses (one to check for a duplicate,
    /// one to import) plus a full `list()` scan each time. Here the match keys
    /// are built once for the whole batch and each epub is parsed once.
    pub fn import_batch(
        &self,
        epub_paths: Vec<String>,
        copy: bool,
        organize: bool,
    ) -> Result<Vec<ImportOutcome>, KatalogError> {
        // Match key -> index into `books`; keeps the per-file lookup O(keys).
        let mut books: Vec<Book> = self.list()?;
        let mut known: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
        for (i, b) in books.iter().enumerate() {
            for k in matching::keys_for(&b.title, b.isbn.as_deref()) {
                known.entry(k).or_insert(i);
            }
        }

        let mut out = Vec::with_capacity(epub_paths.len());
        for path in epub_paths {
            // Per file, so a long batch doesn't starve edits between files.
            let _w = self.write_lock();
            let src = PathBuf::from(&path);
            let meta = match epub::parse(&src) {
                Ok(meta) => meta,
                Err(reason) => {
                    out.push(ImportOutcome::Failed { reason });
                    continue;
                }
            };
            let incoming = matching::keys_for(&meta.title, meta.isbn.as_deref());
            // Earliest book wins, like the old first-match scan.
            match incoming.iter().filter_map(|k| known.get(k)).min().map(|&i| &books[i]) {
                Some(existing) => out.push(ImportOutcome::Duplicate {
                    hit: DuplicateHit {
                        existing: existing.clone(),
                        incoming_title: meta.title,
                        incoming_authors: normalize_authors(meta.authors),
                        incoming_cover: meta.cover,
                    },
                }),
                // Track what we just imported so two copies of one book
                // inside a single batch still flag as duplicates.
                None => match self.index_parsed(meta, &src, copy, organize) {
                    Ok(book) => {
                        out.push(ImportOutcome::Imported { id: book.id });
                        let i = books.len();
                        for k in incoming {
                            known.entry(k).or_insert(i);
                        }
                        books.push(book);
                    }
                    Err(e) => out.push(ImportOutcome::Failed { reason: e.to_string() }),
                },
            }
        }
        Ok(out)
    }

    /// Remove a book from the index. Deletes managed files (the cached cover,
    /// and the epub only if it lives inside the library folder); files
    /// referenced in place are left untouched.
    pub fn remove(&self, id: i64) -> Result<(), KatalogError> {
        let _w = self.write_lock();
        let book = self.get(id)?;
        {
            let conn = self.lock();
            conn.execute("DELETE FROM books WHERE id = ?1", [id])?;
        }

        if let Some(cp) = book.as_ref().and_then(|b| b.cover_path.as_ref()) {
            let _ = fs::remove_file(cp);
        }

        if let Some(b) = book {
            let fp = PathBuf::from(&b.file_path);
            // A book imported into the freed path since the caller trashed the
            // file owns it now.
            let reused: bool = self.lock().query_row(
                "SELECT EXISTS(SELECT 1 FROM books WHERE file_path = ?1 AND id <> ?2)",
                rusqlite::params![b.file_path, id],
                |r| r.get(0),
            )?;
            // Never delete outside the library (in-place imports live elsewhere).
            if fp.starts_with(&self.books_dir) && !reused {
                let _ = fs::remove_file(&fp);
                self.prune_empty_dirs(fp.parent().map(Path::to_path_buf));
            }
        }
        Ok(())
    }

    /// Apply edited metadata: write it back into the epub file, keep the managed
    /// file's Author/Title path in sync (organized libraries only), refresh the
    /// cached cover if a new one was given, and update the index row.
    pub fn update(&self, id: i64, edit: BookEdit) -> Result<Book, KatalogError> {
        let _w = self.write_lock();
        self.update_locked(id, edit)
    }

    /// Move every managed book into `new_dir`, keeping its path relative to the
    /// library folder, and point its row at the new file. Files referenced in
    /// place are left alone. Returns one message per book that could not be
    /// moved; those stay where they are. Reopen the library on `new_dir` after.
    pub fn move_books(&self, new_dir: String) -> Result<Vec<String>, KatalogError> {
        let _w = self.write_lock();
        let new_dir = PathBuf::from(new_dir);
        let mut failed = Vec::new();
        for book in self.list()? {
            let old = PathBuf::from(&book.file_path);
            let Ok(rel) = old.strip_prefix(&self.books_dir) else { continue };
            let moved = (|| -> Result<PathBuf, KatalogError> {
                let dest = new_dir.join(rel);
                fs::create_dir_all(dest.parent().unwrap_or(&new_dir))?;
                let dest = free_path(dest);
                // rename fails across volumes; copy then delete covers that.
                if fs::rename(&old, &dest).is_err() {
                    fs::copy(&old, &dest)?;
                    // Don't leave a copy the restore scan would index as a duplicate.
                    if let Err(e) = fs::remove_file(&old) {
                        let _ = fs::remove_file(&dest);
                        return Err(e.into());
                    }
                }
                let updated = self.lock().execute(
                    "UPDATE books SET file_path = ?1 WHERE id = ?2",
                    rusqlite::params![dest.to_string_lossy(), book.id],
                );
                if let Err(e) = updated {
                    // Put the file back so the row's path still exists.
                    if fs::rename(&dest, &old).is_err() && fs::copy(&dest, &old).is_ok() {
                        let _ = fs::remove_file(&dest);
                    }
                    return Err(e.into());
                }
                Ok(dest)
            })();
            match moved {
                Ok(_) => self.prune_empty_dirs(old.parent().map(Path::to_path_buf)),
                Err(e) => failed.push(format!("{}: {e}", book.title)),
            }
        }
        Ok(failed)
    }

    /// Validate a book is a transferable epub and return its source path.
    /// The platform layer performs the actual copy to the device volume.
    pub fn prepare_transfer(&self, id: i64) -> Result<String, KatalogError> {
        let book = self
            .get(id)?
            .ok_or_else(|| KatalogError::Message(format!("no book with id {id}")))?;
        let path = PathBuf::from(&book.file_path);
        if book.format != "epub" {
            return Err(KatalogError::Message(format!("not an epub: {}", book.format)));
        }
        if !path.exists() {
            return Err(KatalogError::Message(format!("file missing: {}", book.file_path)));
        }
        Ok(book.file_path)
    }
}

/// Match keys for a book's metadata (ISBN + normalized title). Same primitive
/// the device layer uses, so import dedup and "on device" agree.
#[uniffi::export]
pub fn book_keys(title: String, isbn: Option<String>) -> Vec<String> {
    matching::keys_for(&title, isbn.as_deref())
}

/// Convert an epub to a Kindle-native MOBI file at `out_path`.
#[uniffi::export]
pub fn convert_epub_to_mobi(epub_path: String, out_path: String) -> Result<(), KatalogError> {
    crate::mobi::epub_to_mobi(&epub_path, &out_path).map_err(KatalogError::from)
}

/// Match keys for a file on disk. Epub and MOBI/AZW3 are parsed for real
/// metadata; anything else falls back to its filename as the title.
#[uniffi::export]
pub fn file_keys(path: String) -> Result<Vec<String>, KatalogError> {
    let p = PathBuf::from(&path);
    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    match ext.as_str() {
        "epub" => {
            let meta = epub::parse_metadata(&p)?;
            Ok(matching::keys_for(&meta.title, meta.isbn.as_deref()))
        }
        // AZW3/KF8 still carry the MOBI EXTH metadata block. Reading files off a
        // device is untrusted, so guard against a parser panic and fall back.
        "mobi" | "azw" | "azw3" | "prc" => {
            let parsed = std::panic::catch_unwind(|| {
                let m = mobi::MobiMetadata::from_path(&p).ok()?;
                Some(matching::keys_for(&m.title(), m.isbn().as_deref()))
            })
            .ok()
            .flatten();
            Ok(parsed.unwrap_or_else(|| matching::keys_for(filestem(&p), None)))
        }
        _ => Ok(matching::keys_for(filestem(&p), None)),
    }
}

/// Authors from a file's own metadata, for confirming a title match is the same
/// book. Empty for unknown formats or any parse failure.
#[uniffi::export]
pub fn file_authors(path: String) -> Vec<String> {
    let p = PathBuf::from(&path);
    let ext = p
        .extension()
        .and_then(|e| e.to_str())
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    match ext.as_str() {
        "epub" => epub::parse_metadata(&p).map(|m| m.authors).unwrap_or_default(),
        "mobi" | "azw" | "azw3" | "prc" => std::panic::catch_unwind(|| {
            mobi::MobiMetadata::from_path(&p).ok().and_then(|m| m.author())
        })
        .ok()
        .flatten()
        .into_iter()
        .collect(),
        _ => Vec::new(),
    }
}

fn filestem(p: &Path) -> &str {
    p.file_stem().and_then(|s| s.to_str()).unwrap_or_default()
}

impl Library {

    /// Overlay the provided fields onto the book's current metadata and apply it.
    /// Reads inside the write lock so a save landing in between isn't overwritten.
    pub fn update_fields(&self, id: i64, patch: BookPatch) -> Result<Book, KatalogError> {
        let _w = self.write_lock();
        let book = self
            .get(id)?
            .ok_or_else(|| KatalogError::Message(format!("no book with id {id}")))?;
        // The EPUB only stores an index together with a series.
        let clears_series = matches!(patch.series, Some(None));
        let mut edit = BookEdit {
            title: book.title,
            authors: book.authors,
            series: book.series,
            series_index: book.series_index,
            publisher: book.publisher,
            isbn: book.isbn,
            language: book.language,
            description: book.description,
            cover: None,
            remove_cover: false,
        };
        if let Some(v) = patch.title { edit.title = v; }
        if let Some(v) = patch.authors { edit.authors = v; }
        if let Some(v) = patch.series { edit.series = v; }
        if clears_series { edit.series_index = None; }
        if let Some(v) = patch.series_index { edit.series_index = v; }
        if let Some(v) = patch.publisher { edit.publisher = v; }
        if let Some(v) = patch.isbn { edit.isbn = v; }
        if let Some(v) = patch.language { edit.language = Some(v); }
        if let Some(v) = patch.description { edit.description = v; }
        self.update_locked(id, edit)
    }

    /// `update` with the write lock already held by the caller.
    fn update_locked(&self, id: i64, edit: BookEdit) -> Result<Book, KatalogError> {
        let book = self
            .get(id)?
            .ok_or_else(|| KatalogError::Message(format!("no book with id {id}")))?;

        let authors = normalize_authors(edit.authors.clone());

        // 1. Work out the reorganized path and refuse a collision up front, so a
        // failure leaves both the epub and the index row untouched.
        let mut file_path = PathBuf::from(&book.file_path);
        let new_path = self
            .reorganized_path(&file_path, &edit)
            .filter(|p| *p != file_path);
        let mut case_only = false;
        if let Some(new_path) = &new_path {
            // A case-only change ("Competition" → "competition") resolves to
            // the book's own file on a case-insensitive volume; that is a
            // rename, not a collision.
            let own = matches!(
                (fs::canonicalize(new_path), fs::canonicalize(&file_path)),
                (Ok(a), Ok(b)) if a == b
            );
            case_only = own;
            if new_path.exists() && !own {
                return Err(KatalogError::Message(format!(
                    "a file already exists at {}",
                    new_path.display()
                )));
            }
        }

        // 2. Write metadata (and any new cover) into a temp copy of the epub.
        // It replaces the original only once the row is updated, so a failure
        // leaves file and row both as they were.
        let mut temp = None;
        if book.format == "epub" {
            temp = Some(epub::write_metadata_temp(&file_path, &epub::EpubEdit {
                title: &edit.title,
                authors: &authors,
                publisher: nonempty(&edit.publisher),
                language: nonempty(&edit.language),
                description: nonempty(&edit.description),
                isbn: nonempty(&edit.isbn),
                series: edit.series.as_deref(),
                series_index: edit.series_index,
                cover: edit.cover.as_deref(),
                remove_cover: edit.remove_cover,
            })?);
        }

        // Reorganize the managed file to match a changed title/author. The
        // file itself moves after the row update (below).
        let orig_path = file_path.clone();
        let mut moved = false;
        if let Some(new_path) = new_path {
            if let Err(e) = fs::create_dir_all(new_path.parent().unwrap_or(&self.books_dir)) {
                if let Some(t) = &temp {
                    let _ = fs::remove_file(t);
                }
                return Err(e.into());
            }
            moved = true;
            file_path = new_path;
        }

        // 3. Refresh the cached cover file the UI reads, and its indexed path.
        // A new cover is written under a content-versioned name so cover_path
        // actually changes — otherwise SwiftUI sees an unchanged path and the
        // grid keeps showing the stale image. The old cover is deleted only
        // once the row is updated, so a failure leaves the old one in place.
        let mut new_cover = None;
        let applied = (|| -> Result<Option<String>, KatalogError> {
            let cover_path = if edit.remove_cover {
                None
            } else if let Some(bytes) = &edit.cover {
                let p = self.covers_dir.join(cover_name(id, bytes));
                fs::write(&p, bytes)?;
                new_cover = Some(p.clone());
                Some(p.to_string_lossy().into_owned())
            } else {
                book.cover_path.clone()
            };

            // 4. Update the index row, and commit only once the file is in
            // place, so a failed rename can't leave the row pointing nowhere.
            let mut conn = self.lock();
            let tx = conn.transaction()?;
            tx.execute(
                "UPDATE books SET title=?1, authors=?2, series=?3, series_index=?4, publisher=?5,
                     isbn=?6, language=?7, description=?8, cover_path=?9, file_path=?10
                 WHERE id=?11",
                rusqlite::params![
                    edit.title,
                    authors.join("\n"),
                    edit.series,
                    edit.series_index,
                    edit.publisher,
                    edit.isbn,
                    edit.language,
                    edit.description,
                    cover_path,
                    file_path.to_string_lossy(),
                    id,
                ],
            )?;
            // A case-only rename must go through the original's own name:
            // renaming over it would keep the old casing on APFS.
            if moved && (case_only || temp.is_none()) {
                fs::rename(&orig_path, &file_path)?;
            }
            if let Some(t) = &temp {
                if let Err(e) = fs::rename(t, &file_path) {
                    if moved && case_only {
                        let _ = fs::rename(&file_path, &orig_path);
                    }
                    return Err(e.into());
                }
            }
            if let Err(e) = tx.commit() {
                // Undo the placement; the row still names the original. With a
                // temp placed at a new path the original is still intact, so
                // drop the edited copy rather than rename it over the original.
                if moved && temp.is_some() && !case_only {
                    let _ = fs::remove_file(&file_path);
                } else if moved {
                    let _ = fs::rename(&file_path, &orig_path);
                }
                return Err(e.into());
            }
            if temp.is_some() && moved && !case_only {
                let _ = fs::remove_file(&orig_path);
            }
            Ok(cover_path)
        })();
        let cover_path = match applied {
            Ok(c) => c,
            Err(e) => {
                // The transaction rolled back: the original stays in place.
                if let Some(t) = &temp {
                    let _ = fs::remove_file(t);
                }
                if let Some(p) = &new_cover {
                    if book.cover_path.as_deref() != Some(&*p.to_string_lossy()) {
                        let _ = fs::remove_file(p);
                    }
                }
                return Err(e);
            }
        };
        if moved {
            self.prune_empty_dirs(orig_path.parent().map(Path::to_path_buf));
        }
        if let Some(old) = &book.cover_path {
            if cover_path.as_ref() != Some(old) {
                let _ = fs::remove_file(old);
            }
        }

        self.get(id)?
            .ok_or_else(|| KatalogError::Message("book vanished after update".into()))
    }

    /// The half of `import` after parsing. Split out so a batch import can reuse
    /// the metadata it already parsed for duplicate detection instead of opening
    /// and parsing every epub twice.
    fn index_parsed(
        &self,
        meta: epub::ParsedEpub,
        src: &Path,
        copy: bool,
        organize: bool,
    ) -> Result<Book, KatalogError> {
        let authors = normalize_authors(meta.authors);
        let author = authors.first().map(String::as_str).unwrap_or("Unknown");

        let mut copied = None;
        let file_path = if copy {
            let dest = if organize {
                // "Author/Title - Author.ext" — self-describing, and different
                // formats of one book coexist as same basename + different extension.
                let ext = src.extension().and_then(|e| e.to_str()).unwrap_or("epub");
                self.organized_dest(&meta.title, author, ext)
            } else {
                // Flat mode keeps the original filename; `free_path` resolves collisions.
                let name = src
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| format!("{}.epub", sanitize(&meta.title)));
                self.books_dir.join(name)
            };
            fs::create_dir_all(dest.parent().unwrap_or(&self.books_dir))?;
            let dest = free_path(dest);
            fs::copy(src, &dest)?;
            // Best effort, managed copies only: a file imported in place is the
            // user's and stays untouched.
            let _ = epub::normalize_cover(&dest);
            copied = Some(dest.clone());
            dest
        } else {
            src.to_path_buf()
        };

        // Insert first to get the id, then cache the cover keyed by id.
        let inserted = (|| -> Result<i64, rusqlite::Error> {
            let conn = self.lock();
            conn.execute(
                "INSERT INTO books
                    (title, authors, file_path, format, isbn, language, publisher, description, series, series_index, page_count)
                 VALUES (?1, ?2, ?3, 'epub', ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                rusqlite::params![
                    meta.title,
                    authors.join("\n"),
                    file_path.to_string_lossy(),
                    meta.isbn,
                    meta.language,
                    meta.publisher,
                    meta.description,
                    meta.series,
                    meta.series_index,
                    meta.page_count,
                ],
            )?;
            Ok(conn.last_insert_rowid())
        })();
        let id = match inserted {
            Ok(id) => id,
            Err(e) => {
                // Don't leave an unindexed copy behind.
                if let Some(c) = &copied {
                    let _ = fs::remove_file(c);
                }
                return Err(e.into());
            }
        };

        if let Some(bytes) = &meta.cover {
            // Content-versioned name (see cover_name) — one scheme shared with edits.
            // Best effort: a missing cover must not fail an import that already indexed.
            let p = self.covers_dir.join(cover_name(id, bytes));
            if fs::write(&p, bytes).is_ok() {
                let _ = self.lock().execute(
                    "UPDATE books SET cover_path = ?1 WHERE id = ?2",
                    rusqlite::params![p.to_string_lossy(), id],
                );
            }
        }

        self.get(id)?
            .ok_or_else(|| KatalogError::Message("book vanished after insert".into()))
    }

    /// Thread mutex first, then the cross-process file lock, always in that order.
    fn write_lock(&self) -> WriteGuard<'_> {
        let _thread = self.write.lock().unwrap_or_else(|e| e.into_inner());
        // Blocks until the other process lets go; the OS drops it if we die.
        let _ = self.lock_file.lock();
        WriteGuard { _thread, file: &self.lock_file }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Connection> {
        // ponytail: poisoned only if a holder panicked; recover and continue.
        self.conn.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Managed path for the organized layout: `books_dir/Author/Title - Author.ext`.
    fn organized_dest(&self, title: &str, author: &str, ext: &str) -> PathBuf {
        let name = format!("{}.{}", sanitize(&format!("{title} - {author}")), ext);
        self.books_dir.join(sanitize(author)).join(name)
    }

    /// Where an edited book's managed file should live, or `None` if it must not
    /// move: files outside `books_dir` (in-place imports) and flat-layout files
    /// (directly under `books_dir`) keep their path. Organized layout is inferred
    /// from the file already sitting in an `Author/` subfolder.
    fn reorganized_path(&self, current: &Path, edit: &BookEdit) -> Option<PathBuf> {
        if !current.starts_with(&self.books_dir) {
            return None; // in-place import — never move
        }
        if current.parent()? == self.books_dir {
            return None; // flat layout — leave the filename as-is
        }
        let ext = current.extension().and_then(|e| e.to_str()).unwrap_or("epub");
        let authors = normalize_authors(edit.authors.clone());
        let author = authors.first().map(String::as_str).unwrap_or("Unknown");
        Some(self.organized_dest(&edit.title, author, ext))
    }

    /// Remove now-empty ancestor folders, walking up from `start` and stopping
    /// at (and never removing) `books_dir`.
    fn prune_empty_dirs(&self, start: Option<PathBuf>) {
        let mut dir = start;
        while let Some(d) = dir {
            if d == self.books_dir || !d.starts_with(&self.books_dir) {
                break;
            }
            if fs::remove_dir(&d).is_err() {
                break; // non-empty or gone — stop
            }
            dir = d.parent().map(Path::to_path_buf);
        }
    }
}

/// Holds both write locks; the file lock is released before the mutex.
struct WriteGuard<'a> {
    _thread: std::sync::MutexGuard<'a, ()>,
    file: &'a fs::File,
}

impl Drop for WriteGuard<'_> {
    fn drop(&mut self) {
        let _ = self.file.unlock();
    }
}

fn open_lock_file(db_path: &str) -> Result<fs::File, KatalogError> {
    let dir = Path::new(db_path).parent().unwrap_or(Path::new("."));
    Ok(fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("library.lock"))?)
}

impl Library {
    /// Open a library another process created, with no side effects: nothing is
    /// created, migrated or normalized, and the books folder comes from `meta`.
    // ponytail: books_dir is read once per open, not under the write lock; if the user moves the library folder mid-call the file is simply treated as unmanaged and not reorganized.
    pub fn open_existing(db_path: &str) -> Result<Arc<Self>, KatalogError> {
        if !Path::new(db_path).is_file() {
            return Err(KatalogError::Message("library database not found".into()));
        }
        let stale = || KatalogError::Message("Open the current version of Katalog once, then try again.".into());
        let conn = Connection::open_with_flags(db_path, rusqlite::OpenFlags::SQLITE_OPEN_READ_WRITE)?;
        let books_dir: String = conn
            .query_row("SELECT value FROM meta WHERE key = 'books_dir'", [], |r| r.get(0))
            .map_err(|e| match e {
                rusqlite::Error::QueryReturnedNoRows => stale(),
                rusqlite::Error::SqliteFailure(_, Some(m)) if m.contains("no such table") => stale(),
                e => e.into(),
            })?;
        let covers_dir = Path::new(db_path).parent().unwrap_or(Path::new(".")).join("Covers");
        Ok(Arc::new(Library {
            conn: Mutex::new(conn),
            write: Mutex::new(()),
            lock_file: open_lock_file(db_path)?,
            books_dir: PathBuf::from(books_dir),
            covers_dir,
        }))
    }
}

const SELECT: &str = "SELECT id, title, authors, series, cover_path, file_path, \
     format, isbn, language, publisher, description, added_at, series_index, COALESCE(page_count, 0) FROM books";

fn row_to_book(row: &rusqlite::Row) -> rusqlite::Result<Book> {
    let authors: String = row.get(2)?;
    Ok(Book {
        id: row.get(0)?,
        title: row.get(1)?,
        authors: authors.lines().filter(|s| !s.is_empty()).map(str::to_string).collect(),
        series: row.get(3)?,
        series_index: row.get(12)?,
        cover_path: row.get(4)?,
        file_path: row.get(5)?,
        format: row.get(6)?,
        isbn: row.get(7)?,
        language: row.get(8)?,
        publisher: row.get(9)?,
        description: row.get(10)?,
        added_at: row.get(11)?,
        page_count: row.get(13)?,
    })
}

/// Canonicalize the common library-export form, "Last, First", while keeping
/// multi-part or combined names intact rather than guessing their structure.
fn normalize_authors(authors: Vec<String>) -> Vec<String> {
    authors
        .into_iter()
        .filter_map(|author| normalize_author(&author))
        .collect()
}

fn normalize_author(author: &str) -> Option<String> {
    let author = author.trim();
    let Some((last, first)) = author.split_once(',') else {
        return (!author.is_empty()).then(|| author.to_string());
    };
    if first.contains(',') || last.trim().is_empty() || first.trim().is_empty() {
        return (!author.is_empty()).then(|| author.to_string());
    }
    Some(format!("{} {}", first.trim(), last.trim()))
}

/// Normalize old rows when the library opens, so the catalog changes without
/// requiring every book to be re-saved.
fn normalize_stored_authors(conn: &Connection) -> Result<(), KatalogError> {
    let changed = {
        let mut stmt = conn.prepare("SELECT id, authors FROM books")?;
        let mut rows = stmt.query([])?;
        let mut changed = Vec::new();
        while let Some(row) = rows.next()? {
            let id: i64 = row.get(0)?;
            let authors: String = row.get(1)?;
            let normalized = normalize_authors(authors.lines().map(str::to_string).collect()).join("\n");
            if normalized != authors {
                changed.push((id, normalized));
            }
        }
        changed
    };
    for (id, authors) in changed {
        conn.execute("UPDATE books SET authors = ?1 WHERE id = ?2", rusqlite::params![authors, id])?;
    }
    Ok(())
}

/// A trimmed-nonempty view of an optional string, else `None`.
fn nonempty(opt: &Option<String>) -> Option<&str> {
    opt.as_deref().filter(|s| !s.is_empty())
}

/// Cache filename for a cover: `<id>-<content hash>`. The hash makes the path
/// change whenever the image changes, so the UI reloads it (a fixed name would
/// keep the same path and show a stale image).
fn cover_name(id: i64, bytes: &[u8]) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    bytes.hash(&mut h);
    format!("{id}-{:x}", h.finish())
}

/// `path` if unused, else `stem (2).ext`, `stem (3).ext`, … so an import never
/// overwrites an existing file.
fn free_path(mut path: PathBuf) -> PathBuf {
    let stem = path.file_stem().unwrap_or_default().to_string_lossy().into_owned();
    let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    let mut n = 2;
    while path.exists() {
        path.set_file_name(format!("{stem} ({n}){ext}"));
        n += 1;
    }
    path
}

/// Turn a title/author into a safe single path component.
fn sanitize(s: &str) -> String {
    let cleaned: String = s
        .chars()
        .map(|c| if c.is_control() || "/\\:*?\"<>|".contains(c) { '_' } else { c })
        .collect();
    let trimmed = cleaned.trim().trim_matches('.');
    let out: String = trimmed.chars().take(80).collect();
    if out.is_empty() { "_".into() } else { out }
}

#[cfg(test)]
mod tests {
    use super::normalize_authors;

    #[test]
    fn normalizes_last_first_without_guessing_combined_names() {
        assert_eq!(normalize_authors(vec!["Le Guin, Ursula K.".into()]), ["Ursula K. Le Guin"]);
        assert_eq!(
            normalize_authors(vec!["Lynch and Rothchild".into(), "Adam, James, 1860".into()]),
            ["Lynch and Rothchild", "Adam, James, 1860"]
        );
    }
}
