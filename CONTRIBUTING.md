**English** | [Türkçe](CONTRIBUTING.tr.md)

# Contributing to ÖppenGPX

Thank you for wanting to help. This page covers how to check a change, the rules the project holds to and how to package the
app. The code is licensed under GPL-3.0-or-later (`LICENSE`); by contributing you agree that your contribution is distributed
under the same licence. The road data is a separate work under the ODbL (see `NOTICE`).

## Set up

Follow "Building from source" in `README.md`: you need Xcode 27.2 or later and the 81 province packs. The Python tests also
need `Tools/.venv`. Then run the quality gate:

```bash
Tools/check.sh
```

## Checking a change

`Tools/check.sh` builds the app with zero warnings, runs the quick Swift tests, type-checks every Swift tool in `Tools/`,
scans the app sources for forbidden patterns, checks the data size, compares the bundled licence texts with the originals
and fails if a file carries provenance metadata (a C2PA manifest or a generator tag). It takes a few minutes.

If your change touches routing, matching, text mode or the data, run the full gate too. It adds a Release build that proves no
debug code is compiled in, the Swift tests on all 81 provinces and the Python tests:

```bash
Tools/check.sh --full
```

A change that must not alter any route (a refactoring) can be checked against another Git revision. The script runs a fixed set
of searches with both and compares routes and scores byte for byte:

```bash
Tools/route_identity.sh main
```

### Running the tests by hand

The Swift tests compile with `swiftc`. Put the binary in a temporary folder, never in the project:

```bash
swiftc -O -swift-version 6 -warnings-as-errors OppenGPX/Core/Routing/*.swift OppenGPX/Core/Geometry/*.swift OppenGPX/Core/ShapeMatching/*.swift OppenGPX/Core/TextShape/*.swift OppenGPX/State/*.swift Tools/tests/swift/*.swift -o /tmp/ogpx-tests
```

```bash
/tmp/ogpx-tests --quick OppenGPX/Resources/Routing
```

Without `--quick` it runs the full suite on all 81 provinces; `--ui-only` runs only the interface state tests.

The Python tests:

```bash
OGPX_ROUTING_DIR=OppenGPX/Resources/Routing Tools/.venv/bin/python -m unittest Tools/tests/python/test_pipeline.py
```

Most of them also need the work files `Tools/data/work/tr-XX-control.geojson`, which `Tools/build_graph.py` creates when it
builds a pack. Without those files 26 of the 36 tests are skipped, so a passing run in a fresh clone does not cover them.

## Project rules

- **Offline.** The app has no network access: App Sandbox on, outgoing network off, no networking code, no analytics, no
  telemetry, no accounts.
- **No location, no MapKit.** The map is drawn with SwiftUI `Canvas` from the data in the packs.
- **No third-party packages.** The app uses Apple frameworks and the Swift standard library. The tools use the Python standard
  library, `shapely`, `numpy` and `osmium-tool`.
- **All road data is inside the app.** The 81 packs hold the roads and the province outlines. Their total size is capped at
  400 MB, with 350 MB or less as the target. Prefer lossless size reductions, and measure a lossy one on its own before
  proposing it.
- **One boundary source.** All province boundaries come from OpenStreetMap `admin_level=4`, never mixed per province.
- **Routes only.** The GPX export is a GPX 1.1 track without timestamps: no `<time>` element, no activity mode, no start time.
- **No debug output in the product.** `print`, `debugPrint`, `dump`, `NSLog` and writes to standard output or error are allowed
  only in `OppenGPX/Features/Debug/`, which is compiled in Debug builds only. A Release build describes a data problem by its
  kind and file name, never by a path or raw system text (`OppenGPX/State/DataProblem.swift`).
- **Turkish and English.** Every interface string is in `OppenGPX/Resources/Localizable.xcstrings` in both languages. The source
  language is `en`; write the Turkish first and keep the English natural.
- **Attribution.** The OpenStreetMap attribution stays visible on the maps and in About, with the data version.

`Tools/check.sh` enforces the network, location and debug output rules.

## Conventions

- **Tests come with the code**, in `Tools/tests/swift/` (state, matching, routing) or `Tools/tests/python/` (data pipeline).
  Swift 6 with strict concurrency, no compiler warnings.
- **Routing quality comes first.** A change must not make routes worse, and a refactoring must not change any route or score
  (`Tools/route_identity.sh`).
- **Measure before optimizing**, and give the exact command with every figure.
- **Layers.** `OppenGPX/Core/` has no interface code. `OppenGPX/State/` uses no SwiftUI or AppKit, so the plain `swiftc` tests
  can compile it. `OppenGPX/Features/` holds thin SwiftUI views. Colours come from `DesignSystem/Theme.swift`. Details are in
  `docs/ARCHITECTURE.md`.
- **Comments say why**: the reason for a value that is not obvious, in plain words.
- **Paths are relative to the project** in scripts, documents and project settings.
- **Documents change with the behaviour** they describe: `docs/ARCHITECTURE.md`, `docs/OGPX-FORMAT.md`, `docs/ROUTING.md`,
  `docs/SHAPE-MATCHING.md` and `docs/TEXT-MODE.md`. A change to `README.md` or `CONTRIBUTING.md` goes into its Turkish
  translation in the same change.

## Data changes

The packs are generated, never edited. A change to `Tools/build_graph.py` that alters pack bytes needs a new format version or
data version: open an issue first. To compare two builds section by section:

```bash
Tools/.venv/bin/python Tools/compare_packs.py <old directory> <new directory>
```

To publish a new set of packs, `Tools/make_packs_archive.sh` builds the archive that `Tools/fetch_packs.sh` installs.

## Releasing the app

In a clean checkout with the 81 packs installed:

```bash
Tools/make_app_release.sh
```

The script builds a Release app signed without a Developer ID, verifies it (signature, sandbox without network access,
architectures, every pack, no debug code, no local paths) and writes two files to `Tools/data/dist/`:

- `OppenGPX-<version>-macOS.zip`: the app;
- `OppenGPX-<version>-macOS.zip.sha256`: its SHA-256.

Both go to the release. To keep the build folder, for example to inspect the products, pass `--keep-build <dir>`.

## Sending a change

Keep a change small and focused, say what it does and why, and include the output of `Tools/check.sh` (with `--full` where it
applies). Do not commit packs, `Tools/data/`, build products or personal paths.
