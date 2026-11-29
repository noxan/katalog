# Changelog

## 0.2.0 — 2026-11-29

### Added
- **Review mode** finds inconsistent metadata (author spellings, malformed author lists, series name variants, series stuck in titles) and offers one-click fixes, with per-book Apply/Skip and remembered skips.
- Books missing a title, author or cover are looked up on Open Library in the background and offered as suggestions in Review.
- Library search, matching case- and diacritic-insensitively.
- Library options menu in the toolbar, with series grouping as the default.
- Library actions in the menu bar, with icons and keyboard shortcuts.
- Send to Kindle and other Kindle actions in book context menus.
- Import progress with a cancel button, plus a list of files that failed to import.
- Importing a folder also imports books in its subfolders.
- Changing the library folder asks whether to move existing books there.
- Converted Kindle books keep their table of contents, series, multiple authors and standard metadata.
- Newly imported books are revealed in the library grid.
- New welcome screen for an empty library.

### Changed
- Removed books go to the Trash, and books restored from the Trash are detected. Files stored outside the library folder are left in place.
- Older imports are re-read in the background to fill in missing publisher, series, page count and ISBN.
- Edited ISBNs are written into the EPUB file.
- Kindle scans are incremental and show progress in the status bar.
- Reader status moved into the toolbar.
- Faster library loading and search.
- Larger book in the app icon, and a new default window size.

### Fixed
- Garbled letters, broken text and missing table of contents in books converted for Kindle.
- Kindle cleanup could delete a different book with the same title.
- Crash on launch when the library folder's drive was disconnected.
- Importing a file with an existing name no longer overwrites the other book.
- Saving metadata and counting pages no longer freezes the app on large books.
- Edits that only change the capitalization of a title or author can now be saved.
- Opening an EPUB from Finder no longer opens a duplicate window.
- Show in Finder no longer clashes with a system keyboard shortcut.
- Compatibility with macOS 27.
