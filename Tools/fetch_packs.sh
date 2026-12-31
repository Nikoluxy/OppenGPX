#!/bin/bash
# Downloads the province packs archive, verifies every pack and installs the packs into OppenGPX/Resources/Routing.
#
#   Tools/fetch_packs.sh                       download from PACKS_URL in Tools/packs-release.conf
#   Tools/fetch_packs.sh --url <url>           download from another URL
#   Tools/fetch_packs.sh --file <archive>      install a local archive (no download)
#
# Run from the project root. Every pack in the archive is checked against OppenGPX/Resources/Routing/provinces.json (size and
# SHA-256) before anything is installed; a pack that differs, or a missing one, stops the install and nothing is changed.
# This is a developer step: the app itself never touches the network. Needs curl, tar, python3.
set -euo pipefail

routing="OppenGPX/Resources/Routing"
[ -f "$routing/provinces.json" ] || { echo "error: $routing/provinces.json not found (run from the project root)" >&2; exit 1; }

url="" file=""
while [ $# -gt 0 ]; do
  case "$1" in
    --url) url="${2:?--url needs a value}"; shift 2 ;;
    --file) file="${2:?--file needs a value}"; shift 2 ;;
    -h|--help) sed -n '2,11p' "$0"; exit 0 ;;
    *) echo "error: unknown argument $1" >&2; exit 2 ;;
  esac
done

work=$(mktemp -d "${TMPDIR:-/tmp}/ogpx-fetch.XXXXXX")
trap 'rm -rf "$work"' EXIT

if [ -z "$file" ]; then
  if [ -z "$url" ]; then
    PACKS_URL=""
    # shellcheck disable=SC1091
    . Tools/packs-release.conf
    url="$PACKS_URL"
  fi
  [ -n "$url" ] || { echo "error: no download URL. Set PACKS_URL in Tools/packs-release.conf, or pass --url <url> or --file <archive>." >&2; exit 1; }
  case "$url" in https://*) ;; *) echo "error: the URL must start with https://" >&2; exit 1 ;; esac
  echo "Downloading $url"
  curl --fail --location --proto '=https' --progress-bar --output "$work/packs.tar.gz" "$url"
  file="$work/packs.tar.gz"
fi
[ -f "$file" ] || { echo "error: $file not found" >&2; exit 1; }

mkdir -p "$work/x"
tar -xzf "$file" -C "$work/x"
packs=$(find "$work/x" -type d -name packs | head -n 1)
[ -n "$packs" ] || { echo "error: the archive has no packs/ folder" >&2; exit 1; }

python3 -I - "$routing" "$packs" > "$work/files.txt" <<'PY'
import hashlib, json, os, sys
routing, packs = sys.argv[1], sys.argv[2]
manifest = json.load(open(os.path.join(routing, "provinces.json"), encoding="utf-8"))
problems = []
for record in manifest["provinces"]:
    path = os.path.join(packs, record["file"])
    if os.path.islink(path) or not os.path.isfile(path):
        problems.append(f"{record['file']}: missing from the archive (or not a regular file)")
        continue
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    if os.path.getsize(path) != record["bytes"] or digest.hexdigest() != record["sha256"]:
        problems.append(f"{record['file']}: does not match provinces.json (the archive is for another data version?)")
if problems:
    sys.stderr.write(f"error: {len(problems)} of {len(manifest['provinces'])} packs failed verification, nothing installed:\n  " + "\n  ".join(problems[:10]) + "\n")
    sys.exit(1)
sys.stderr.write(f"Verified {len(manifest['provinces'])} packs (data version {manifest['dataVersion']}): size and SHA-256 match provinces.json\n")
for record in manifest["provinces"]:
    print(record["file"])
PY

# Install exactly the packs the manifest lists (anything else in the archive is ignored).
count=0
while read -r name; do
  cp "$packs/$name" "$routing/.$name.part"
  mv "$routing/.$name.part" "$routing/$name"
  count=$((count + 1))
done < "$work/files.txt"
echo "Installed $count packs into $routing. Next: Tools/check.sh"
