# Changelog

## 0.3.0 — 2026-11-29

### Added
- Edit metadata in place on the detail card, with suggestions for known authors, series, publishers and languages.
- Preview online metadata field by field before applying it.
- Confirmation before discarding unsaved edits.
- Replace a cover by dropping an image on the detail view.
- Click an author or series in the detail view to filter the library.
- Missing fields appear as add placeholders.
- Step through books while editing with Cmd-[ and Cmd-].
- Swipe past the bottom of the detail card to close it.

### Changed
- Redesigned book detail: an in-window card over the blurred library with a cover-colored hero, key facts under the authors and an Information grid.
- The card grows out of the clicked book, and switching books is a short fade in the direction of travel.
- Long descriptions collapse behind More.
- Authors show on one line, series as "Series #n", and languages by full name.
- Switching to Review is instant.

### Fixed
- Added date now displays correctly.
- Stale cover no longer shows after a book's cover changes.

## 0.2.1 — 2026-11-29

### Changed
- Faster Kindle scans: Katalog reads only MOBI headers, saves scan progress in batches, and skips files that haven't changed.
- Review suggestions wait until you stop typing and pause while an import runs.
- Folder imports and book removal no longer block the interface.
- Kindles are detected by their documents and system folders.
- A full Kindle now shows a clear explanation.

### Fixed
- Failed edits, moves and imports no longer lose, duplicate or corrupt book files; the original stays in place.
- Sending to a Kindle replaces the device copy only after the new one is fully written, including on FAT volumes, and cleans up leftover temp files.
- A Kindle book's details are checked again before it is deleted from the device.
- A slow or hung network drive no longer blocks launch.
- Interrupted or overlapping scans no longer lose progress or bring back removed entries.
- MOBI conversion keeps links, images and the table of contents in large books and with unusual file paths.
- Oversized device index files and cover downloads are skipped safely.
- Series numbers are kept within valid limits.
- Unusual identifiers no longer crash the ISBN check.
- The book list stays visible when a refresh fails, and Review updates after imports finish.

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
