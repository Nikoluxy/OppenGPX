#!/bin/bash
# Builds all 81 province packs in parallel, then merges them into one directory with their manifest.
#
#   Tools/build_all.sh <scratch directory> <data version YYYY-MM-DD> [jobs] [target directory]
#
# Needs Tools/.venv and the source extract Tools/data/turkey-261108.osm.pbf (see README.md). It works from an empty Tools/data/work
# folder: the first province is built alone, because it creates the shared admin4.geojson (all boundaries) that the parallel jobs then
# only read. Existing work files are reused (`build_graph.py --reuse`); delete the folder after changing the PBF. The target defaults to
# OppenGPX/Resources/Routing and is only written at the end, by Tools/merge_pack_manifests.py. Run from the project root.
set -euo pipefail

if [ "${1:-}" = "--one" ]; then
  # Internal: build one province into its own directory under $SCRATCH (called by xargs below).
  plate=$(printf "%02d" "$((10#$2))")
  mkdir -p "$SCRATCH/$plate"
  if Tools/.venv/bin/python Tools/build_graph.py --province "$((10#$2))" --reuse --no-svg --data-version "$VERSION" \
      --out "$SCRATCH/$plate" --report "$SCRATCH/$plate/report.json" > "$SCRATCH/$plate/log.txt" 2>&1; then
    echo "TR-$plate done"
  else
    echo "TR-$plate FAILED (see $SCRATCH/$plate/log.txt)"
    exit 255
  fi
  exit 0
fi

scratch="${1:?scratch directory}"
version="${2:?data version, e.g. 2026-12-06}"
jobs="${3:-5}"
target="${4:-OppenGPX/Resources/Routing}"
mkdir -p "$scratch"
export SCRATCH="$scratch" VERSION="$version"
first=39
if [ ! -f Tools/data/work/admin4.geojson ]; then
  "$0" --one "$first"
else
  first=""
fi
# Every province is built. Those that already have a pack go first, largest first, so that the slow ones do not
# end up last; the others follow in plate order.
{
  ls -S "$target"/tr-*.ogpx 2> /dev/null | sed -E 's/.*\/tr-([0-9]+)-.*/\1/' || true
  seq 1 81
} | awk -v skip="${first:-0}" '{ n = $1 + 0 } n != skip + 0 && !seen[n]++ { print n }' | xargs -n 1 -P "$jobs" "$0" --one
built=$(ls "$scratch"/*/provinces.json 2> /dev/null | wc -l | tr -d ' ')
[ "$built" -eq 81 ] || { echo "error: $built of 81 provinces were built in $scratch; nothing merged" >&2; exit 1; }
Tools/.venv/bin/python Tools/merge_pack_manifests.py "$scratch" "$target"
