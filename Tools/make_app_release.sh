#!/bin/bash
# Tools/make_app_release.sh -- builds the downloadable app: OppenGPX-<version>-macOS.zip and its .sha256.
#
#   Tools/make_app_release.sh [--keep-build <dir>] [output directory]      (default: Tools/data/dist; run from the project root)
#
# --keep-build <dir> builds in <dir> (empty or new, outside the project) and leaves the build products there. Without it the
# build folder is temporary and removed after a successful run.
#
# Needs a clean Git checkout with the 81 province packs installed (Tools/fetch_packs.sh). In order, it
#   1. refuses to run unless the working tree is clean and all 81 packs match provinces.json (size and SHA-256);
#   2. builds the Release configuration, ad-hoc signed ("Sign to Run Locally": no team, no Developer ID), universal
#      (arm64 + x86_64) if the toolchain can compile for x86_64, plus a Debug build for the control in step 3;
#   3. verifies the built app: the signature, the entitlements (sandbox on, no network access), the architectures, every
#      bundled pack, no debug harness (Tools/check.sh --marker-check) and no local paths;
#   4. zips it with ditto, writes the .sha256 next to it and prints the source commit.
# Nothing is uploaded. The app is not notarized (see "First launch" in README.md). Needs Xcode and python3.
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

usage="usage: Tools/make_app_release.sh [--keep-build <dir>] [output directory]"
out="" keep=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
        --keep-build) [ -n "${2:-}" ] || die "--keep-build needs a folder"; keep=$2; shift ;;
        -*) die "unknown argument $1" ;;
        *) [ -z "$out" ] || die "$usage"; out=$1 ;;
    esac
    shift
done
out=${out:-Tools/data/dist}

routing="OppenGPX/Resources/Routing"
[ -f Tools/check.sh ] && [ -d OppenGPX.xcodeproj ] && [ -f "$routing/provinces.json" ] || die "run from the project root"
root=$(pwd -P)
[ "$(git rev-parse --show-toplevel 2>/dev/null)" = "$root" ] || die "the project root is not the root of a Git checkout"
commit=$(git rev-parse HEAD)

# --- 1. clean tree, packs ------------------------------------------------------------------------------------------------------
check_tree() {
    local dirty extra
    [ "$(git rev-parse HEAD)" = "$commit" ] || die "HEAD changed while building"
    dirty=$(git status --porcelain --untracked-files=all)
    [ -z "$dirty" ] || die "the working tree is not clean:
$dirty"
    # Everything under OppenGPX/ is compiled or copied into the app, so an ignored file there would ship unnoticed.
    extra=$(git ls-files --others --ignored --exclude-standard -- OppenGPX \
        | grep -v -E '^OppenGPX/Resources/Routing/[^/]+\.ogpx$|(^|/)\.DS_Store$' || true)
    [ -z "$extra" ] || die "ignored files under OppenGPX/ would be built into the app:
$extra"
}

# verify_packs <folder>: the .ogpx files anywhere under <folder> are exactly the 81 of provinces.json, byte for byte.
verify_packs() {
    python3 -I - "$routing/provinces.json" "$1" <<'PY'
import hashlib, json, os, sys
manifest = json.load(open(sys.argv[1], encoding="utf-8"))
expected = {record["file"]: record for record in manifest["provinces"]}
found, problems = {}, []
for folder, _, files in os.walk(sys.argv[2]):
    for name in files:
        if name.endswith(".ogpx"):
            if name in found:
                problems.append(f"{name}: present more than once")
            found[name] = os.path.join(folder, name)
if len(manifest["provinces"]) != 81 or len(expected) != 81:
    problems.append("provinces.json does not list 81 packs")
problems += [f"{name}: not listed in provinces.json" for name in sorted(set(found) - set(expected))]
for name, record in sorted(expected.items()):
    path = found.get(name)
    if path is None or os.path.islink(path):
        problems.append(f"{name}: missing (or a symbolic link)")
        continue
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    if os.path.getsize(path) != record["bytes"] or digest.hexdigest() != record["sha256"]:
        problems.append(f"{name}: size or SHA-256 differs from provinces.json")
if problems:
    sys.stderr.write(f"error: {len(problems)} pack problem(s):\n  " + "\n  ".join(problems[:10]) + "\n")
    sys.exit(1)
print(f"packs: {len(expected)} match provinces.json (size and SHA-256), data version {manifest['dataVersion']}")
PY
}

check_tree
verify_packs "$routing"

# --- 2. build ------------------------------------------------------------------------------------------------------------------
if [ -n "$keep" ]; then
    # Refuse a folder inside the project before creating it: resolve the nearest existing parent, add what is missing.
    existing=$keep missing=""
    while [ ! -d "$existing" ]; do
        missing="/$(basename "$existing")$missing"
        existing=$(dirname "$existing")
    done
    case "$(cd "$existing" && pwd -P)$missing/" in "$root"/*) die "the build folder must be outside the project: $keep" ;; esac
    mkdir -p "$keep"
    work=$(cd "$keep" && pwd -P)
    case "$work/" in "$root"/*) die "the build folder must be outside the project: $work" ;; esac
    [ -z "$(ls -A "$work")" ] || die "the build folder is not empty: $work"
else
    work=$(mktemp -d "${TMPDIR:-/tmp}/ogpx-release.XXXXXX")
    work=$(cd "$work" && pwd -P)
fi
done_ok=0
cleanup() {
    if [ -n "$keep" ]; then echo "build folder: $work" >&2
    elif [ "$done_ok" -eq 1 ]; then rm -rf "$work"
    else echo "the build folder is kept for inspection: $work" >&2
    fi
}
trap cleanup EXIT

archs="arm64 x86_64"
printf 'let probe = 1\n' > "$work/probe.swift"
if ! xcrun swiftc -target x86_64-apple-macos14.0 "$work/probe.swift" -o "$work/probe" >"$work/probe.log" 2>&1; then
    archs=$(uname -m)
    echo "note: this toolchain cannot compile for x86_64; building for $archs only (not universal)"
fi

build() { # configuration, extra build settings...
    local configuration=$1; shift
    local log="$work/xcodebuild-$configuration.log" warnings
    echo "building $configuration ..."
    if ! xcodebuild -project OppenGPX.xcodeproj -scheme OppenGPX -configuration "$configuration" \
            -destination 'generic/platform=macOS' -derivedDataPath "$work/$configuration" \
            CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= PROVISIONING_PROFILE_SPECIFIER= \
            "$@" clean build >"$log" 2>&1; then
        grep -E 'error:' "$log" | sort -u | head -10 >&2
        die "$configuration build failed (log: $log)"
    fi
    warnings=$(grep -E '^[^ ].*: warning: ' "$log" | sort -u || true)
    [ -z "$warnings" ] || die "$configuration build has warnings (log: $log):
$(printf '%s\n' "$warnings" | head -10)"
}

# Deployment postprocessing strips the debug symbols (they hold local paths) before signing and leaves get-task-allow out.
# Do not use CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO for that: with Xcode 27.2 it drops the sandbox entitlements too.
build Release "ARCHS=$archs" ONLY_ACTIVE_ARCH=NO DEBUG_INFORMATION_FORMAT=dwarf-with-dsym DEPLOYMENT_POSTPROCESSING=YES STRIP_INSTALLED_PRODUCT=YES
build Debug
app="$work/Release/Build/Products/Release/OppenGPX.app"
debug_app="$work/Debug/Build/Products/Debug/OppenGPX.app"
binary="$app/Contents/MacOS/OppenGPX"
[ -x "$binary" ] || die "no executable in $app"

# --- 3. verify -----------------------------------------------------------------------------------------------------------------
codesign --verify --deep --strict "$app" || die "codesign --verify failed"
signature=$(codesign -dv --verbose=4 "$app" 2>&1)
grep -q '^Signature=adhoc$' <<<"$signature" || die "the app is not ad-hoc signed"
grep -q '^TeamIdentifier=not set$' <<<"$signature" || die "the app is signed with a team"
echo "signature: valid (codesign --verify --deep --strict), ad-hoc, no team"

codesign -d --entitlements - --xml "$app" >"$work/entitlements.plist" 2>/dev/null || die "cannot read the entitlements"
[ -s "$work/entitlements.plist" ] || die "the app has no entitlements (no sandbox)"
python3 -I - "$work/entitlements.plist" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as handle:
    entitlements = plistlib.load(handle)
required = {"com.apple.security.app-sandbox", "com.apple.security.files.user-selected.read-write"}
enabled = {key for key, value in entitlements.items() if value}
problems = [f"missing: {key}" for key in sorted(required - enabled)]
# Anything else is refused: network client or server, location, get-task-allow, ...
problems += [f"not allowed: {key}" for key in sorted(enabled - required)]
if problems:
    sys.stderr.write("error: entitlements: " + "; ".join(problems) + "\n")
    sys.exit(1)
print("entitlements: " + ", ".join(sorted(enabled)) + " (no network, nothing else)")
PY

lipo -info "$binary" | sed "s|$app/||"
for arch in $archs; do
    lipo "$binary" -verify_arch "$arch" || die "the executable has no $arch slice"
done

verify_packs "$app"
for file in provinces.json data-version.json; do
    bundled=$(find "$app/Contents/Resources" -type f -name "$file")
    [ -n "$bundled" ] && cmp -s "$routing/$file" "$bundled" || die "$file in the app differs from $routing/$file"
done

Tools/check.sh --marker-check "$debug_app" "$app" || die "debug marker check failed"

# The first pattern is written in two pieces so this file does not contain it. Compilers record /private/tmp as /tmp.
leaks=$(grep -r -a -l -F -e "/Users""/" -e "${root#/private}" "$app" || true)
[ -z "$leaks" ] || die "local paths inside the app:
$(printf '%s\n' "$leaks" | sed "s|$app/||")"
echo "local paths: none in the app"

# --- 4. zip --------------------------------------------------------------------------------------------------------------------
check_tree
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
minimum=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$app/Contents/Info.plist")
name="OppenGPX-$version-macOS.zip"
# Without extended attributes: they would become ._ files, which break the signature when the zip is opened with unzip(1).
ditto -c -k --keepParent --norsrc --noextattr --noacl "$app" "$work/$name"
mkdir -p "$out"
mv "$work/$name" "$out/$name"
(cd "$out" && shasum -a 256 "$name" > "$name.sha256")
done_ok=1

echo
echo "version $version, macOS $minimum or later, architectures: $(echo $archs)"
echo "$out/$name ($(wc -c < "$out/$name" | tr -d ' ') bytes)"
cat "$out/$name.sha256"
echo "source commit: $commit"
