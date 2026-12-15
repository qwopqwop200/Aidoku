# AGENTS.md

Guidance for coding agents working in this repository.

## What this is

A fork of [Aidoku](https://github.com/Aidoku/Aidoku), the iOS/iPadOS/macOS manga reader.
It adds, on top of upstream:

- **On-device image translation**: OCR, text grouping, masking, translation and typesetting
  of manga pages in the reader (`Aidoku/Core/Translation`, `Aidoku/Features/Reader/Translation`).
- **HTTPS bypass relay**: a local SOCKS5 relay with DNS-over-HTTPS and TLS ClientHello
  splitting, for sites blocked on some networks (`Aidoku/Core/Network`).
- **Search suggestions**: config-driven tag autocomplete for sources
  (`Aidoku/Core/Sources/SearchSuggestions`, `Aidoku/Features/Source/SearchSuggestions`).

Remotes: `origin` is this fork; `upstream` is the original Aidoku repository.

## Layout

| Path | Contents |
|---|---|
| `Aidoku/App` | App entry, settings views, localization (`Resources/Localization/*.lproj`) |
| `Aidoku/Core` | Models and services: database, downloads, network, sources, translation |
| `Aidoku/Features` | Screens: browse, library, manga, reader, search, settings, source |
| `AidokuTests` | Swift Testing / XCTest suites (`AidokuFast` and `AidokuFull` test plans) |
| `Scripts` | Git submodule: translation pipeline tools, test runners, build helpers |
| `image-translation-host` | macOS host that runs the same translation pipeline outside the app |

Source runtime (`AidokuRunner`) comes from a fork, pinned by revision in
`Aidoku.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.
A runner change is committed and pushed to that fork first, then the pin is bumped here.

Sources themselves (`.aix` packages) are **not** in this repository. Changes to a source
live in the source's own repository and are installed into the app separately.

## Build and test

Resolve packages once, then reuse the clone directory so builds work offline:

```bash
xcodebuild -resolvePackageDependencies -project Aidoku.xcodeproj -scheme Aidoku \
  -clonedSourcePackagesDirPath build/device/SourcePackages
```

Tests (pick a simulator UDID with `xcrun simctl list devices`):

```bash
python3 Scripts/test_quick.py --fast-ios --device <SIMULATOR_UDID>   # sub-minute regression plan
python3 Scripts/test_quick.py --full-ios --device <SIMULATOR_UDID>   # every test in AidokuFull
python3 Scripts/test_quick.py --ios SearchSuggestionsTests --device <SIMULATOR_UDID>
python3 Scripts/test_quick.py --full-host                            # host-side script tests
```

Release build for a connected device:

```bash
python3 Scripts/build_device_release.py --device <DEVICE_UDID> --team <TEAM_ID> \
  --app-id-prefix <BUNDLE_PREFIX> --full-optimization
xcrun devicectl device install app --device <DEVICE_UDID> \
  build/device-wmo/Build/Products/Release-iphoneos/Aidoku.app
```

Other checks:

- `python3 Scripts/validate_localizations.py` after touching `Localizable.strings`.
- SwiftLint runs as a build plugin (`.swiftlint.yml`); keep the build warning-free.

## Rules

**Keep the diff against upstream small.** Prefer changing existing code over adding parallel
paths; delete code that a change makes unused. Before adding a file, check whether upstream
already has a place for it.

**No source- or site-specific special cases in the app.** When a site needs something,
add a generic, config-driven option (as `searchSuggestions` options do) or fix it in the
source. No hardcoded lists of sites, languages, words or tags.

**Translation must stay multilingual.** Prompt rules and layout rules are language-neutral;
a fix that only applies to one target language belongs in that language's path. Changes to the
translation pipeline must keep output identical unless the change is meant to alter it, and
must be measured on the evaluation set before being kept.

**Speed and memory changes need measurements** on a real device, not only the simulator,
with before/after numbers from the same input.

**UI changes need visual checks.** Run the app (simulator or device) and look at the
result, including transitions; tests alone do not cover layout glitches.

**Localization**: new user-facing strings go in `en.lproj` and `ko.lproj` at least.
Technical setting labels (sampling, reasoning, API options) stay in English.

**Never commit**: datasets, page images, model weights, build output (`build/`),
`experiments/`, `.env` files, API keys, or benchmark/debug-only code. Temporary debug
logging must be removed before committing.

**Private evaluation data** (the private page set and anything derived from it) must never
be sent to external services or third-party model APIs, and must not be viewed or copied
outside the local evaluation tools.

**Git**: commit or push only when asked. Keep commits focused, with a short summary line and
a body that says why. Do not open pull requests against upstream Aidoku.
