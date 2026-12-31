#!/bin/bash
# Builds the packs archive for a release from the packs in OppenGPX/Resources/Routing.
#
#   Tools/make_packs_archive.sh [output directory]      (default: Tools/data/dist; run from the project root)
#
# The archive oppengpx-packs-<data version>.tar.gz holds one folder with the 81 packs (packs/), provinces.json,
# data-version.json, NOTICE and LICENSES/ODbL-1.0.txt. Every pack is verified against provinces.json (size and SHA-256) first,
# so a stale or damaged pack is never archived. A file with the SHA-256 of the archive is written next to it.
# Nothing is uploaded: publishing the archive (for example as a GitHub release asset) is a separate, manual step.
# Needs only tools that ship with macOS plus python3.
set -euo pipefail

routing="OppenGPX/Resources/Routing"
out="${1:-Tools/data/dist}"

[ -f "$routing/provinces.json" ] && [ -f "$routing/data-version.json" ] || { echo "error: $routing has no provinces.json / data-version.json (run from the project root)" >&2; exit 1; }
[ -f NOTICE ] && [ -f LICENSES/ODbL-1.0.txt ] || { echo "error: NOTICE or LICENSES/ODbL-1.0.txt is missing (run from the project root)" >&2; exit 1; }

# The pack list comes from the manifest, so an extra or missing pack is an error, not a surprise.
list=$(python3 -I - "$routing" <<'PY'
import hashlib, json, os, sys
routing = sys.argv[1]
manifest = json.load(open(os.path.join(routing, "provinces.json"), encoding="utf-8"))
problems = []
for record in manifest["provinces"]:
    path = os.path.join(routing, record["file"])
    if not os.path.isfile(path):
        problems.append(f"{record['file']}: missing")
        continue
    if os.path.getsize(path) != record["bytes"]:
        problems.append(f"{record['file']}: size {os.path.getsize(path)} differs from the manifest ({record['bytes']})")
        continue
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    if digest.hexdigest() != record["sha256"]:
        problems.append(f"{record['file']}: SHA-256 differs from the manifest")
if problems or len(manifest["provinces"]) != 81:
    sys.stderr.write("error: the packs do not match provinces.json:\n  " + "\n  ".join(problems or ["the manifest does not list 81 provinces"]) + "\n")
    sys.exit(1)
print(manifest["dataVersion"])
for record in manifest["provinces"]:
    print(record["file"])
PY
)
version=$(printf '%s\n' "$list" | head -n 1)
name="oppengpx-packs-$version"

stage=$(mktemp -d "${TMPDIR:-/tmp}/ogpx-archive.XXXXXX")
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/$name/packs" "$stage/$name/LICENSES" "$out"
printf '%s\n' "$list" | tail -n +2 | while read -r file; do ln -s "$PWD/$routing/$file" "$stage/$name/packs/$file"; done
cp "$routing/provinces.json" "$routing/data-version.json" NOTICE "$stage/$name/"
cp LICENSES/ODbL-1.0.txt "$stage/$name/LICENSES/"

archive="$out/$name.tar.gz"
# -h stores the files the links point to; COPYFILE_DISABLE keeps macOS from adding ._ files.
COPYFILE_DISABLE=1 tar -C "$stage" -hczf "$archive" "$name"
(cd "$out" && shasum -a 256 "$name.tar.gz" > "$name.tar.gz.sha256")
echo "$archive ($(wc -c < "$archive" | tr -d ' ') bytes)"
cat "$out/$name.tar.gz.sha256"
