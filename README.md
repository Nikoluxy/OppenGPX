**English** | [Türkçe](README.tr.md)

# ÖppenGPX

ÖppenGPX is a Mac app that turns a shape into a route. Draw a shape, pick a template or type a word, choose one of Turkey's 81
provinces, and the app searches that province's roads for the routes that follow your shape best. It shows up to five routes
on a map, each with a score and its real length, and saves the one you pick as a GPX file for your watch or bike computer.
Routes can be for running, walking or cycling.

![Results screen: five routes that follow a heart drawn in Istanbul](docs/images/results.png)

The app works entirely offline. It has no network access, asks for no location permission, has no account and does no tracking.
The maps are drawn from road data that ships inside the app and comes from OpenStreetMap.

Good to know before you go:

- A route follows the streets, so it is never an exact copy of the shape. Sparse areas may have no good match at all.
- A word's route is often hard to read without the letters drawn under it.
- The road data has no elevation, traffic or closure information. Check a route before you follow it.

## Install

You need macOS 14 or later. The app is built for Apple silicon and Intel Macs; it is developed and tested on macOS 27 with
Apple silicon, so please report any problem you meet on another setup.

1. Download `OppenGPX-<version>-macOS.zip` from the latest release tagged `v…` on the
   [releases page](https://github.com/Nikoluxy/OppenGPX/releases). (Releases tagged `data-…` hold road data for developers.)
2. Unzip it and move `OppenGPX.app` to Applications.

The download is about 180 MB and the app takes about 350 MB on disk. All 81 provinces are included.

## First launch

macOS shows a warning the first time, because the app is not notarized: the project has no paid Apple Developer membership,
so the app is signed without a Developer ID and Apple has not checked it.

- **macOS 15 and later:** open the app and close the warning. Then go to System Settings > Privacy & Security and click
  "Open Anyway" next to the message about ÖppenGPX.
- **macOS 14:** Control-click the app and choose Open.

You can also remove the download mark in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/OppenGPX.app
```

An app you build from source yourself does not show the warning.

## Licence

- **Code:** GNU General Public License, version 3 or (at your option) any later version (GPL-3.0-or-later). See `LICENSE`.
- **Road data:** the province packs and `provinces.json` are a derived database of OpenStreetMap, under the Open Database
  License (ODbL) 1.0. See `LICENSES/ODbL-1.0.txt` and `NOTICE`.

Road and boundary data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright). The app shows both licences,
the data version and the date of the OpenStreetMap snapshot in its About window.

## Building from source

### Requirements

- Xcode 27.2 or later, which needs a recent macOS. The project uses Xcode's text project format (`project.xcproj`), which
  older versions cannot open. The app you build runs on macOS 14 or later.
- About 350 MB of disk for the road data, plus the build products.

### 1. Get the road data

The app needs 81 province packs in `OppenGPX/Resources/Routing/` (343 MB). They are not in the repository; their manifest
`provinces.json`, with a SHA-256 for every pack, is.

**Download them** (recommended). The script fetches the archive named in `Tools/packs-release.conf`, checks every pack against
`provinces.json` and installs them:

```bash
Tools/fetch_packs.sh
```

With an archive you already have, run `Tools/fetch_packs.sh --file <archive>`.

**Or rebuild them from OpenStreetMap.** This needs `osmium-tool`, Python 3 with `shapely` and `numpy`, about 650 MB for the
source extract and about 3 GB of work files. With the same source file and tool versions the packs come out byte for byte the
same as the published ones.

1. Put the source extract in `Tools/data/`. It is `turkey-261108.osm.pbf` (OpenStreetMap snapshot of 2026-11-08), from
   [Geofabrik](https://download.geofabrik.de/europe/turkey.html). Geofabrik does not keep dated files for ever, so keep a copy.
2. Install the tools (known to work: Python 3.14.7, shapely 2.2.0, numpy 2.5.4, osmium-tool 1.19.1):

   ```bash
   brew install osmium-tool
   ```

   ```bash
   python3 -m venv Tools/.venv
   ```

   ```bash
   Tools/.venv/bin/pip install shapely numpy
   ```

3. Build all provinces, five at a time. The arguments are a scratch folder, the data version and the number of jobs:

   ```bash
   Tools/build_all.sh /tmp/ogpx-build 2026-12-06 5
   ```

The build keeps its work files in `Tools/data/work/` and reuses them; delete that folder after changing the source file.
`build_all.sh` always reads `Tools/data/turkey-261108.osm.pbf`. For another extract, build each province with
`Tools/.venv/bin/python Tools/build_graph.py --province <plate> --pbf <file> --data-version <YYYY-MM-DD>`.

### 2. Build the app

Open `OppenGPX.xcodeproj` in Xcode and run the `OppenGPX` scheme, or use the command line:

```bash
xcodebuild -project OppenGPX.xcodeproj -scheme OppenGPX -configuration Release -destination 'platform=macOS' build
```

To test a change or to package the app, see `CONTRIBUTING.md`.

## Project layout

| Path | Content |
|---|---|
| `OppenGPX/` | the app: `Core/` (routing, shape matching, text), `State/` (interface state), `Features/` (SwiftUI views), `DesignSystem/`, `Resources/` (strings, legal texts, road data) |
| `OppenGPX.xcodeproj` | the Xcode project, with the shared scheme `OppenGPX` |
| `Tools/` | the data pipeline, the scripts for the data archive and the app release, the quality gate and the tests |
| `docs/` | technical reference |

The technical reference:

- `docs/ARCHITECTURE.md`: the layers of the app, data flow and map drawing;
- `docs/OGPX-FORMAT.md`: the province pack format;
- `docs/ROUTING.md`: the routing engine;
- `docs/SHAPE-MATCHING.md`: how a shape becomes routes;
- `docs/TEXT-MODE.md`: how a word becomes a shape.

## Credits

The road data comes from [OpenStreetMap](https://www.openstreetmap.org/copyright) through
[Geofabrik](https://download.geofabrik.de/europe/turkey.html). The data pipeline uses
[osmium-tool](https://osmcode.org/osmium-tool/), [Shapely](https://shapely.readthedocs.io/) and [NumPy](https://numpy.org/);
none of them is part of the app.
