.PHONY: app core run bundle install dmg release test clean

# debug for dev, release for anything that leaves this machine.
CONFIG ?= debug

# Full rebuild: Rust core + Swift bindings/xcframework, then the macOS app.
# (build-core.sh always builds the Rust side --release.)
app: core
	cd macos && swift build -c $(CONFIG)

# Rust core → dist/Katalog.xcframework + Generated/katalog.swift.
core:
	./build-core.sh

# Rebuild everything and launch the app. Launch the already-built binary
# detached: `swift run` re-invokes SwiftPM (lock contention with the build
# above) and then blocks the terminal for the app's whole lifetime.
run: app
	-pkill -x Katalog 2>/dev/null; sleep 0.3
	nohup macos/.build/$(CONFIG)/Katalog >/dev/null 2>&1 & echo "Launched Katalog (PID $$!)"

# Sandbox entitlements, applied when bundling. Sandboxed is what ships, so it
# is the default — but it redirects Application Support (and so the library
# index) into ~/Library/Containers/org.stromer.katalog. To bundle the way the
# app used to behave: make bundle ENTITLEMENTS=
ENTITLEMENTS ?= macos/Katalog.entitlements

# Ad-hoc by default; `release` overrides with the Developer ID cert and adds
# the hardened runtime + secure timestamp that notarization insists on.
SIGN ?= -
CODESIGN_FLAGS ?=
# ponytail: one retry; Developer ID signing hits Apple's timestamp server, which flakes.
CODESIGN = retry() { "$$@" || { sleep 2; "$$@"; }; }; retry codesign

# Assemble a real Katalog.app (self-contained: core links statically) and
# register it with LaunchServices so it shows up as an .epub handler.
# The MCP helper (built by `core`) ships beside the app executable. It is signed
# first and without entitlements: a sandboxed helper launched by another app
# would get its own empty container instead of reaching the library.
# Then: right-click any .epub → Open With → Katalog → Change All… to default it.
bundle: app
	rm -rf dist/Katalog.app
	mkdir -p dist/Katalog.app/Contents/MacOS dist/Katalog.app/Contents/Resources
	cp macos/Info.plist dist/Katalog.app/Contents/Info.plist
	cp macos/.build/$(CONFIG)/Katalog dist/Katalog.app/Contents/MacOS/Katalog
	macos/build-icon.sh macos/icon.svg dist/Katalog.app/Contents/Resources/AppIcon.icns
	cp target/release/katalog-mcp dist/Katalog.app/Contents/MacOS/katalog-mcp
	$(CODESIGN) --force --sign "$(SIGN)" $(CODESIGN_FLAGS) --identifier org.stromer.katalog.mcp dist/Katalog.app/Contents/MacOS/katalog-mcp
	$(CODESIGN) --force --sign "$(SIGN)" $(CODESIGN_FLAGS) $(if $(ENTITLEMENTS),--entitlements $(ENTITLEMENTS)) dist/Katalog.app
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$(PWD)/dist/Katalog.app"
	@echo "Built dist/Katalog.app — set default via Finder Get Info → Open With → Change All."

# Build a release bundle, replace the local /Applications copy, and launch it.
# `ditto` preserves bundle metadata; terminating first avoids running a deleted
# executable while the replacement is copied. Override INSTALL_DIR if needed.
INSTALL_DIR ?= /Applications
install:
	$(MAKE) bundle CONFIG=release SIGN="$(DEV_ID)" CODESIGN_FLAGS="--options runtime"
	-pkill -x Katalog
	rm -rf "$(INSTALL_DIR)/Katalog.app"
	ditto dist/Katalog.app "$(INSTALL_DIR)/Katalog.app"
	codesign --verify --deep --strict "$(INSTALL_DIR)/Katalog.app"
	open "$(INSTALL_DIR)/Katalog.app"
	@echo "Installed and launched $(INSTALL_DIR)/Katalog.app"

TEAM_ID ?= J7794KYKGV
DEV_ID  ?= Developer ID Application: Richard Stromer ($(TEAM_ID))
PLIST    = macos/Info.plist
VERSION := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" $(PLIST))
BUILD   := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleVersion" $(PLIST))
DMG      = dist/Katalog-$(VERSION).dmg

# Notarization credentials, already stored in the keychain from the App Store
# Connect API key. See the README to recreate the profile on another machine.
NOTARY_PROFILE ?= katalog-notary

# Signed, notarized, stapled DMG for the current plist version. Notarizing takes a
# few minutes; --wait blocks until Apple answers.
# ponytail: arm64 only, because build-core.sh builds the host arch. Intel needs
# both cargo targets lipo'd there first.
dmg:
	$(MAKE) bundle CONFIG=release SIGN="$(DEV_ID)" \
		CODESIGN_FLAGS="--options runtime --timestamp"
	rm -rf dist/dmg $(DMG)
	mkdir -p dist/dmg
	cp -R dist/Katalog.app dist/dmg/
	ln -s /Applications dist/dmg/Applications
	hdiutil create -volname Katalog -srcfolder dist/dmg -ov -format ULFO $(DMG)
	rm -rf dist/dmg
	codesign --force --sign "$(DEV_ID)" --timestamp $(DMG)
	xcrun notarytool submit $(DMG) --keychain-profile $(NOTARY_PROFILE) --wait
	xcrun stapler staple $(DMG)
	@echo "Notarized $(DMG)."

# Cut a release end to end: AI picks the semver bump and writes the notes, then
# build, notarize, CHANGELOG.md, tag, push, GitHub release. See release.sh.
release:
	./release.sh

# Core unit tests (epub parse + library roundtrip).
test:
	cargo test

clean:
	cargo clean
	rm -rf dist macos/Generated macos/.build
