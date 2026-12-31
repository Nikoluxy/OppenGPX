#!/usr/bin/env bash
# Tools/route_identity.sh — proves that a change did not alter any route or score.
# Run from the project root:  Tools/route_identity.sh [git revision, default: main]
#
# Builds Tools/tests/swift/routeidentity/main.swift twice, once against the core sources of the given revision (taken
# with `git archive`, so the working tree is not touched) and once against the working tree, runs both on the packs in
# OppenGPX/Resources/Routing and compares the outputs byte for byte (routes, scores, placements and per-letter values at
# full precision for a fixed set of drawing and text searches). Exits non-zero on any difference.
# Build outputs go to /tmp/ogpx-identity (never into the project tree). Takes about a minute.

set -eu -o pipefail

REVISION="${1:-main}"
ROUTING="OppenGPX/Resources/Routing"
WORK="/tmp/ogpx-identity"
TOOL="Tools/tests/swift/routeidentity/main.swift"

if [[ ! -f "$TOOL" || ! -d "$ROUTING" ]]; then
    echo "Run Tools/route_identity.sh from the project root (needs $TOOL and the packs in $ROUTING)." >&2
    exit 2
fi

rm -rf "$WORK"
mkdir -p "$WORK/base"
folder=OppenGPX
git cat-file -e "$REVISION:$folder/Core" 2>/dev/null || { echo "No $folder/Core in $REVISION." >&2; exit 2; }
git archive "$REVISION" "$folder/Core" | tar -x -C "$WORK/base"

build() { # source root, output binary
    local root="$1" out="$2"
    swiftc -O -swift-version 6 -warnings-as-errors -parse-as-library "$root"/Core/Routing/*.swift "$root"/Core/Geometry/*.swift \
        "$root"/Core/ShapeMatching/*.swift "$root"/Core/TextShape/*.swift "$TOOL" -o "$out"
}
build "$WORK/base/$folder" "$WORK/identity-base"
build OppenGPX "$WORK/identity-tree"

"$WORK/identity-base" "$ROUTING" >"$WORK/base.txt"
"$WORK/identity-tree" "$ROUTING" >"$WORK/tree.txt"

routes=$(grep -c ' rank ' "$WORK/tree.txt" || true)
if cmp -s "$WORK/base.txt" "$WORK/tree.txt"; then
    echo "IDENTICAL: $(wc -l <"$WORK/tree.txt" | tr -d ' ') lines, $routes routes, same as $REVISION ($WORK/tree.txt)"
else
    diff "$WORK/base.txt" "$WORK/tree.txt" | head -20 >&2
    echo "DIFFERENT from $REVISION: see $WORK/base.txt and $WORK/tree.txt" >&2
    exit 1
fi
