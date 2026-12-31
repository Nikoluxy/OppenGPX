#!/usr/bin/env python3
"""Section-by-section comparison of two builds of the packs.

Two builds from the same data with the same script must be byte-identical. Prints one line per province, names the sections and
header fields that differ, and exits non-zero on any difference.

    Tools/.venv/bin/python Tools/compare_packs.py <old directory> <new directory> [--provinces 39,34] [--allow-data-version-change]

`--allow-data-version-change` is for a rebuild that only bumps the data version: the header's data version field then differs
on purpose and is reported as a note instead of a difference.
"""
from __future__ import annotations

import argparse
import struct
import sys
from pathlib import Path

FORMAT_VERSION = 6
# docs/OGPX-FORMAT.md §1
HEADER = "<4sHHHHIiiiiIIIIHHQQQQQIQIIQQ"


def header(data: bytes) -> tuple:
    version = struct.unpack_from("<H", data, 4)[0]
    if version != FORMAT_VERSION:
        raise ValueError(f"unsupported version {version}")
    return struct.unpack_from(HEADER, data, 0)


def sections(data: bytes) -> dict[str, tuple[int, int]]:
    """name -> (offset, length) of every section of a pack."""
    (_magic, _version, _size, _plate, _flags, _data_version, _a, _b, _c, _d, nodes, edges, adjacency, geometry_bytes, cols, rows,
     nodes_off, edges_off, adj_off, geom_off, index_off, boundary_bytes, boundary_off,
     display_bytes, layer_bytes, display_off, layer_off) = header(data)
    return {
        "nodes": (nodes_off, 16 * nodes),
        "edges": (edges_off, 21 * edges),
        "adjacency": (adj_off, 8 * adjacency),
        "geometry": (geom_off, geometry_bytes),
        "grid index": (index_off, 4 * (cols * rows + 1)),
        "boundary": (boundary_off, boundary_bytes),
        "display geometry": (display_off, display_bytes),
        "display layer": (layer_off, layer_bytes),
    }


def compare(old: Path, new: Path, allow_data_version_change: bool = False) -> tuple[bool, str]:
    a, b = old.read_bytes(), new.read_bytes()
    sa, sb = sections(a), sections(b)
    problems = []
    notes = []
    for name, (old_offset, old_length) in sa.items():
        new_offset, new_length = sb[name]
        if old_length != new_length or a[old_offset:old_offset + old_length] != b[new_offset:new_offset + new_length]:
            problems.append(name)
    ha, hb = header(a), header(b)
    for index, label in ((3, "province"), (4, "flags"), (5, "dataVersion"), (6, "minLat"), (7, "minLon"), (8, "maxLat"),
                         (9, "maxLon"), (10, "nodeCount"), (11, "edgeCount"), (12, "adjacencyCount"), (13, "geometryBytes"),
                         (14, "cols"), (15, "rows")):
        if ha[index] != hb[index]:
            if label == "dataVersion" and allow_data_version_change:
                notes.append(f"data version {ha[index]} -> {hb[index]}")
            else:
                problems.append(f"header {label}")
    notes.append(f"{len(a):,} B -> {len(b):,} B")
    return not problems, ("OK " if not problems else "DIFFERENT " + ", ".join(problems) + " ") + "; ".join(notes)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("old", help="directory with the old packs")
    parser.add_argument("new", help="directory with the new packs")
    parser.add_argument("--allow-data-version-change", action="store_true",
                        help="report a different header data version as a note, not as a difference")
    parser.add_argument("--provinces", default=None, help="comma-separated plate codes (default: every pack in the old directory)")
    args = parser.parse_args()
    old_dir, new_dir = Path(args.old), Path(args.new)
    packs = sorted(old_dir.glob("tr-*.ogpx"))
    if args.provinces:
        wanted = {int(p) for p in args.provinces.split(",")}
        packs = [p for p in packs if int(p.name[3:5]) in wanted]
    failed = 0
    for pack in packs:
        other = new_dir / pack.name
        if not other.exists():
            print(f"{pack.name}: MISSING in {new_dir}")
            failed += 1
            continue
        ok, text = compare(pack, other, args.allow_data_version_change)
        failed += 0 if ok else 1
        print(f"{pack.name}: {text}")
    print(f"{len(packs) - failed} of {len(packs)} packs have byte-identical sections")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
