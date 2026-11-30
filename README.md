<p align="center">
  <img src="docs/images/icon.png" width="128" alt="Katalog icon">
</p>

<h1 align="center">Katalog</h1>

<p align="center">
  <b>Your ebook library, without the clutter.</b><br>
  Calibre reimagined for the Mac: native, fast, and calm.
</p>

<p align="center">
  <a href="https://github.com/noxan/katalog/releases/latest"><img src="https://img.shields.io/github/v/release/noxan/katalog?label=Download&style=for-the-badge" alt="Download"></a>
  <img src="https://img.shields.io/badge/macOS-26%2B-black?style=for-the-badge&logo=apple" alt="macOS 26+">
</p>

<p align="center">
  <img src="docs/images/library.png" alt="Katalog library grid with public-domain classics from Project Gutenberg">
</p>

## Why Katalog

Calibre can do everything, and it looks like it. Katalog does the things you
actually do with an ebook library, and does them in a real Mac app.
*Simplicity by design, complexity by choice.*

- **Drop in your books.** Drag files or whole folders in, or open an EPUB from
  Finder. Katalog copies, organizes into Author/Title folders and skips duplicates.
- **Tidy metadata, automatically.** Review mode spots inconsistent author names,
  series variants and missing covers, and fixes them in one click. Missing
  details are looked up on Open Library.
- **Edit once, everywhere.** Change a title, author, series or cover and it is
  written back into the EPUB itself, not just a database.
- **Send to Kindle over USB.** Plug it in and send. Katalog converts EPUB to
  MOBI natively, keeping the table of contents and series info.
- **Find anything.** Search that ignores case and accents; sort and group by
  author, title or series.
- **Feels like macOS.** SwiftUI throughout, light and dark mode, menu bar
  commands and keyboard shortcuts.

## Install

[Download the latest DMG](https://github.com/noxan/katalog/releases/latest),
open it and drag Katalog to Applications. It is signed and notarized by Apple.

Requires macOS 26 or later on Apple Silicon.

## Use with Claude

Katalog ships a small local server, so Claude can search your library and fix
metadata for you ("find my Dune books and add the series number"). Edits go into
the EPUB files and show up in the open app.

Claude Desktop, in `claude_desktop_config.json`:

```json
{"mcpServers":{"katalog":{"command":"/Applications/Katalog.app/Contents/MacOS/katalog-mcp"}}}
```

Claude Code:

```sh
claude mcp add katalog -- /Applications/Katalog.app/Contents/MacOS/katalog-mcp
```

Tools: `search_books`, `get_book` and `update_book`.

- ChatGPT's desktop app cannot use local servers.
- Book descriptions come from the EPUB files, so treat them as untrusted text.
- Open Katalog once after updating so the server can find your library. For a
  library in another place, set `KATALOG_DB` to its `library.db` file.

## Roadmap

- Automatic updates (Sparkle)
- Mac App Store
- Send-to-Kindle by email
- Windows and Linux (the core is already platform-agnostic)

Katalog is a manager, not a reader: in-app reading is out of scope.

## Development

Ghostty-style architecture: a shared **Rust core** and a fully **native
SwiftUI** app, with no cross-platform UI framework.

```
core/    Rust: EPUB parsing (rbook), SQLite library (rusqlite), MOBI conversion,
         katalog-mcp (stdio MCP server)
macos/   SwiftUI app, links the core via a uniffi-generated xcframework
```

Rust and `gh` come from the Nix flake (`nix develop`); Xcode comes from the system.

```sh
make run     # rebuild core + bindings + app, then launch
make test    # Rust core tests
```

Other targets: `make app` (build without launching), `make core` (Rust core →
xcframework), `make clean`. Or open `macos/Package.swift` in Xcode after one
`make core`.

### Releasing

`make bundle` signs with the App Store sandbox entitlements, so dev builds
behave like shipped ones; the library index then lives in
`~/Library/Containers/org.stromer.katalog` (`make bundle ENTITLEMENTS=` opts out).

`make release`, run on a clean and pushed `main`, cuts a release end to end.
`claude -p` reads the commits since the last tag, picks the semver bump and
writes the notes. After you confirm, it bumps the plist, builds and notarizes
the DMG (`make dmg`), prepends `CHANGELOG.md`, then commits, tags, pushes and
publishes the GitHub release. `BUMP=patch` or `VERSION=0.2.0` overrides the
bump, and `AI="codex exec"` swaps the model. Builds are arm64 only.

Notarization uses the `katalog-notary` keychain profile. To recreate it:

```sh
xcrun notarytool store-credentials katalog-notary \
  --key ~/private_keys/AuthKey_<key-id>.p8 \
  --key-id <key-id> --issuer <issuer-uuid>
```

Key ID and issuer UUID come from App Store Connect → Users and Access →
Integrations. Keep the `.p8` outside the repo with mode 600. Apple serves it
only once, and it signs on your behalf.
