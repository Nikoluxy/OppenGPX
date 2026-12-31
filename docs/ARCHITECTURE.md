# Architecture

ÖppenGPX is a three-step wizard (province, draw or write, results) in one window, plus Settings and About windows. It works on
data that ships inside the app and has no network code.

## Layers

| Layer | Folder | Contents and rules |
|---|---|---|
| Core | `OppenGPX/Core/` | pack reading, routing, shape matching, text to shape. No interface code. |
| State | `OppenGPX/State/` | `@MainActor @Observable` models and pure logic. Foundation, Observation and CoreGraphics only, so plain `swiftc` can compile it for the tests. |
| Features | `OppenGPX/Features/` | thin SwiftUI views that read the models and call their methods |
| Design system | `OppenGPX/DesignSystem/` | colour tokens for light and dark (`Theme.swift`): neutral greys plus the system accent colour; views do not hard-code colours |

The app uses Swift 6 with strict concurrency. Heavy work stays off the main thread: pack outlines load in a `@concurrent`
function, `ProvinceCache` and `MapSceneStore` are actors, and the matcher runs in a task group.

## Main types

**Core**

- `BundledProvincePackStore` reads the manifest `provinces.json` and opens a pack after checking its size and SHA-256.
- `RoutingGraph` is one memory-mapped pack; `Router` runs A* on it (`ROUTING.md`, format in `OGPX-FORMAT.md`).
- `ShapeNormalizer` and `ShapeTemplate` make a `NormalizedShape`; `ShapeMatcher` turns it into routes (`SHAPE-MATCHING.md`).
- `TextShape` makes the same kind of shape from a word (`TEXT-MODE.md`).

**State**

- `AppModel`: the wizard step, the activity, the size (1 to 30 km in steps of 0.5), navigation and menu command rules.
- `ProvinceSelectionModel`, `ProvinceCatalog`, `TurkeyMapData`: the province list, search that ignores case and diacritics,
  and the outline map. The last chosen province is remembered in `UserDefaults`.
- `DrawingModel`: strokes on a square board, undo and redo, templates, validation and preview of the normalized shape.
- `TextModel`: the typed text, its path, errors and letter size.
- `ProvinceCache`: the last three loaded provinces.
- `MatchRunModel`: one search at a time, with progress and cancel. `MatchResults` holds what the results screen shows.
- `ResultsBrowserModel` and `ProvinceMapScene`: the selected route, the map camera and the map layers of a province.
- `GPXBuilder`, `GPXExportModel`, `AppSettings`, `AboutInfo`, `DataProblem`: export, settings, About and data errors.

## Data flow

1. **Launch.** `AppDataLoader.load` reads the manifest, `data-version.json` and the outline of every pack (header and boundary
   only) for the province map.
2. **Input.** The user picks a province and draws or types. A valid drawing or text becomes a `MatchRequest`.
3. **Search.** `MatchRunModel` loads the pack through `ProvinceCache` and runs `ShapeMatcher` on it. Progress reaches the main
   actor one update at a time and never goes back, except when a drawing search widens and the bar starts again. An unchanged
   request reuses finished results.
4. **Results.** `MatchResults` keeps up to five routes in the matcher's order, which can differ from score order (a note above the
   cards says so). Each card has a quality band (70 and above very good, 55 to 70 good, 35 to 55 rough), the length and an estimated time
   from the paces in the settings.
5. **Export.** `GPXBuilder` writes a GPX 1.1 track with the OpenStreetMap copyright, six decimals and no elevation or time. The
   file is saved with `.fileExporter` as `OppenGPX-<Province>-<YYYY-MM-DD>.gpx`.

A route is drawn, measured and exported along the pack's display geometry (3 m). The matcher scores it on the routing geometry
(25 m), so the map detail never changes which routes are found.

**Errors.** A bad manifest is a launch error screen; a pack that is missing or fails its checks ends the search with a
`PackErrorView`. Both show a `DataProblem`: its kind and file name, plus the developer text (which can hold paths) in Debug
builds only. A failed save shows a short localized reason.

## Map rendering

The map is drawn with SwiftUI `Canvas` in `MapPlane`, a local equirectangular plane around the province centre. A **feature**
is one polyline: the display geometry of a routing edge, or a line of the display layer (motorways, roads without access,
dropped components, border remnants). `RoadMapIndex` sorts the features into grid cells and four tiers (major, secondary,
minor, path).

| Metres per pixel | What draws |
|---|---|
| below 5 | vector strokes: every tier, full geometry |
| 5 to under 100 | raster tiles of 256 points at 5, 10, 20, 40 and 80 m per pixel |
| 100 and above | pre-rendered province rasters at 100, 200 and 400 m per pixel |

- **Tiles** (`RoadTiles.swift`) are 8-bit alpha masks tinted with one road colour, a quarter of the memory of RGBA bitmaps.
  They are rendered in the background at the display's scale, cancelled when they leave the view, and share a 64 MiB cache
  across provinces. Until a tile is ready the vector map stands in.
- **Province rasters** (`RoadFarRaster`): the finest level is stroked once and the coarser ones are pooled from it.
- **Coverage fill.** Where few tiers are shown, cells without enough of them get some lower-tier edges, because a tier rule
  alone left more than half of the squares with roads empty at far zoom in Istanbul, Ankara and Kırklareli.
- **Style** (`MapRoadStyle`): one ink colour at a different opacity per tier, shared by vector strokes and rasters. The tests
  check the contrast against the land in light and dark. The selected route has the system accent colour between two casing strips;
  a grey accent (Graphite) is made much darker (light mode) or lighter (dark mode) so that the route does not look like a road
  (`MapRoadStyle.routeInk`). Text on an accent fill is white, or black where white is below 3:1 (`MapRoadStyle.onAccent`).
- **Overlay.** `MapDrawing` draws the outline, roads, placed shape (dashed), selected route with direction arrows and the start
  marker. Roads use butt caps and bevel joins, because round ones made the software rasteriser 3.4 times slower.
- **Attribution.** The results map and the province map show the OpenStreetMap attribution.

## Interface conventions

- **Languages.** Strings are in `Localizable.xcstrings` (source `en`, plus Turkish), with `{0}`-style placeholders for data
  (`L10n`). Status and error values map to catalog keys (`UIMessages`); developer text is never shown to users.
- **Language setting.** Views follow the setting at once through `LocalizedRoot`; some system menus change after a restart.
- **Undo** uses the window's `UndoManager` for both drawing and text clearing. An undo switches to the mode it changed.
- **Menus.** SwiftUI does not refresh `Commands` from `@Observable` reads, so `CommandsBridge` republishes changes. Previous and
  Next Step also answer ⌥⌘← and ⌥⌘→, which do not depend on the keyboard layout.
- **Accessibility.** Controls have names, the province list and templates are the alternative to the two drawing surfaces, and
  the step animation respects Reduce Motion.
- **Debug builds are optimised** (`-O`): the matcher is CPU-bound, and an unoptimised build took 87 s for a search that took 2.9 s
  optimised (Kırklareli).

## Debug tools

`Features/Debug/` is compiled in Debug builds only; Release builds keep empty stubs of the view probes, and
`Tools/check.sh --full` checks that no debug string is in the Release binary. Launch arguments open a prepared scene, take a
screenshot of the app's own window or run self-tests of the interface with synthesized events:

```bash
<DerivedData>/Build/Products/Debug/OppenGPX.app/Contents/MacOS/OppenGPX -ogpx-debug-scene draw-heart -ogpx-debug-appearance dark -ogpx-debug-shot name.png
```

Add `-AppleAccentColor 4` (blue) or `-AppleAccentColor '<integer>-1</integer>'` (Graphite) to see another accent colour than the one
chosen in System Settings. The scene names are listed at the top of `DebugScenes.swift`. Screenshots go to the app container's temporary folder, and the
path is printed.
