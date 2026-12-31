#!/usr/bin/env python3
"""Independent validator for the GPX files ÖppenGPX exports (Python standard library only).

Usage: Tools/.venv/bin/python -I Tools/validate_gpx.py <file.gpx> [...]

Checks, per file (route-only export):
  - well-formed XML; root <gpx version="1.1"> in the GPX 1.1 namespace; only metadata/trk/trkseg/trkpt elements (no elevation, no
    extensions); exactly one trk with one trkseg; at least 2 trkpt
  - lat/lon in range and written with exactly 6 decimals (raw text, not the parsed float)
  - file name OppenGPX-<ASCII province>-<YYYY-MM-DD>.gpx
  - the file is a route: no <time> element anywhere in the document
Exit status 0 only if every file passes.
"""
import math
import re
import sys
import xml.etree.ElementTree as ET

NS = "http://www.topografix.com/GPX/1/1"
ALLOWED = {"gpx", "metadata", "name", "copyright", "license", "trk", "trkseg", "trkpt"}
NAME = re.compile(r"^OppenGPX-([A-Za-z0-9]+)-(\d{4}-\d{2}-\d{2})\.gpx$")
DECIMALS = re.compile(r"^-?\d{1,3}\.\d{6}$")


def haversine(a, b):
    r = 6371008.8
    p1, p2 = math.radians(a[0]), math.radians(b[0])
    dp, dl = p2 - p1, math.radians(b[1] - a[1])
    h = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(h)))


def local(tag):
    return tag.split("}")[-1]


def check(path):
    problems, notes = [], []
    base = path.rsplit("/", 1)[-1]
    if not NAME.match(base):
        problems.append(f"file name '{base}' does not match OppenGPX-<Province>-<YYYY-MM-DD>.gpx")
    try:
        root = ET.parse(path).getroot()
    except ET.ParseError as error:
        return [f"not well-formed XML: {error}"], []
    if root.tag != f"{{{NS}}}gpx":
        problems.append(f"root is {root.tag}, expected {{{NS}}}gpx")
    if root.get("version") != "1.1":
        problems.append(f"version is {root.get('version')}")
    names = {local(e.tag) for e in root.iter()}
    time_count = sum(1 for e in root.iter() if local(e.tag) == "time")
    if time_count:
        problems.append(f"contains {time_count} <time> element(s); a route has none")
    unexpected = names - ALLOWED - {"time"}
    if unexpected:
        problems.append(f"unexpected elements: {sorted(unexpected)}")
    if any(e.tag != f"{{{NS}}}{local(e.tag)}" for e in root.iter()):
        problems.append("an element is outside the GPX 1.1 namespace")
    trks = root.findall(f"{{{NS}}}trk")
    if len(trks) != 1 or len(trks[0].findall(f"{{{NS}}}trkseg")) != 1:
        problems.append("expected exactly one trk with one trkseg")
        return problems, notes
    segment = trks[0].find(f"{{{NS}}}trkseg")
    points = segment.findall(f"{{{NS}}}trkpt")
    if len(points) < 2:
        problems.append(f"only {len(points)} trkpt")
    coords = []
    for index, point in enumerate(points):
        lat_text, lon_text = point.get("lat", ""), point.get("lon", "")
        if not (DECIMALS.match(lat_text) and DECIMALS.match(lon_text)):
            problems.append(f"trkpt {index}: lat/lon not written with 6 decimals ({lat_text}, {lon_text})")
            break
        lat, lon = float(lat_text), float(lon_text)
        if not (-90 <= lat <= 90 and -180 <= lon <= 180):
            problems.append(f"trkpt {index}: out of range")
            break
        coords.append((lat, lon))
    length = sum(haversine(a, b) for a, b in zip(coords, coords[1:]))
    notes.append(f"{len(points)} points, {length / 1000:.2f} km")
    if not time_count:
        notes.append("no timestamps")
    return problems, notes


def main(paths):
    failed = False
    for path in paths:
        problems, notes = check(path)
        print(("FAIL " if problems else "OK   ") + path.rsplit("/", 1)[-1] + ": " + "; ".join(problems or notes))
        failed = failed or bool(problems)
    return 1 if failed or not paths else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
