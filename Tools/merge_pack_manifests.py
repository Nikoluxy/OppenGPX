#!/usr/bin/env python3
"""Merges packs built in parallel into one directory.

`Tools/build_graph.py` updates `provinces.json` and `data-version.json` of its output directory, so builds that run at the same time
write to one directory each. This copies every `tr-*.ogpx` from the per-province directories into the target directory and adds
each province's manifest record there (the same `update_manifest` / `update_data_version` the builder uses).

    Tools/.venv/bin/python Tools/merge_pack_manifests.py <directory with one subdirectory per province> <target directory>
"""
from __future__ import annotations

import json
import shutil
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import build_graph as bg  # noqa: E402


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    source, target = Path(sys.argv[1]), Path(sys.argv[2])
    records = []
    for part in sorted(source.glob("*/provinces.json")):
        manifest = json.loads(part.read_text(encoding="utf-8"))
        data_version = manifest["dataVersion"]
        for record in manifest["provinces"]:
            shutil.copy2(part.parent / record["file"], target / record["file"])
            records.append((record, data_version, part.parent))
    snapshot = None
    for record, data_version, directory in records:
        bg.update_manifest(target, record, data_version)
        payload = json.loads((directory / "data-version.json").read_text(encoding="utf-8"))
        bg.update_data_version(target, data_version, payload["osmSnapshot"], payload["source"], record["code"])
        snapshot = payload["osmSnapshot"]
    print(f"merged {len(records)} provinces into {target} (OSM snapshot {snapshot})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
