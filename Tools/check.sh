#!/usr/bin/env bash
# Tools/check.sh — one-command quality gate for OppenGPX.
# Run from the project root:  Tools/check.sh [--full]
#   Steps: Xcode build (zero Swift warnings), quick Swift tests, every Swift tool type-checks, forbidden-pattern scan
#          (also: stdout/stderr output only inside OppenGPX/Features/Debug/), data budget check, legal copies, no provenance
#          metadata (C2PA manifests, generator tags) in any file of the repository. --full also
#          runs a Release build (zero warnings, no debug harness compiled in), the full Swift suite and the Python tests.
#   Needs the 81 packs in OppenGPX/Resources/Routing. Tools/.venv (README.md) is needed for the Python tests of --full;
#   without it the data check falls back to python3 (standard library only).
#   Tools/check.sh --marker-check <Debug.app> <Release.app> runs only the debug-harness marker check on two built apps
#   (used by Tools/make_app_release.sh).
# Exits non-zero if any step fails. Build outputs go to /tmp (never into the project tree).

set -u -o pipefail

FULL=0
MARKER_APPS=()
if [[ "${1:-}" == "--marker-check" ]]; then
    [[ $# -eq 3 ]] || { echo "usage: Tools/check.sh --marker-check <Debug.app> <Release.app>" >&2; exit 2; }
    MARKER_APPS=("$2" "$3")
    set --
fi
for arg in "$@"; do
    case "$arg" in
        --full) FULL=1 ;;
        -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

if [[ ! -f Tools/check.sh || ! -d OppenGPX || ! -d OppenGPX.xcodeproj ]]; then
    echo "Run Tools/check.sh from the project root (OppenGPX/, OppenGPX.xcodeproj and Tools/ must be present)." >&2
    exit 2
fi

PROJECT=OppenGPX.xcodeproj
PY="Tools/.venv/bin/python"
[[ -x "$PY" ]] || PY="python3"
ROUTING="OppenGPX/Resources/Routing"
LOG_DIR="/tmp/ogpx-check"
DERIVED="/tmp/ogpx-check/DerivedData"
TEST_BIN="/tmp/ogpx-tests"
MAX_PACK_BYTES=350000000
CORE_SOURCES="OppenGPX/Core/Routing/*.swift OppenGPX/Core/Geometry/*.swift OppenGPX/Core/ShapeMatching/*.swift OppenGPX/Core/TextShape/*.swift"
mkdir -p "$LOG_DIR"

RESULTS=()
FAILED=0
now() { date +%s; }

record() { # name status seconds [detail]
    local name="$1" status="$2" secs="$3" detail="${4:-}"
    RESULTS+=("$(printf '%-34s %-5s %4ss  %s' "$name" "$status" "$secs" "$detail")")
    [[ "$status" == "PASS" ]] || FAILED=1
}

# ---------------------------------------------------------------- 1. Xcode build
step_build() {
    local t0; t0=$(now)
    local log="$LOG_DIR/xcodebuild.log"
    # `clean build` so warnings from unchanged files are not hidden by incremental builds.
    xcodebuild -project "$PROJECT" -scheme OppenGPX -configuration Debug \
        -destination 'platform=macOS' -derivedDataPath "$DERIVED" clean build >"$log" 2>&1
    local rc=$?
    local warnings; warnings=$(grep -E '^[^ ].*: warning: ' "$log" | sort -u)
    local wcount=0; [[ -n "$warnings" ]] && wcount=$(printf '%s\n' "$warnings" | wc -l | tr -d ' ')
    local secs=$(( $(now) - t0 ))
    if [[ $rc -ne 0 ]]; then
        grep -E 'error:' "$log" | sort -u | head -10 >&2
        record "Xcode build (Debug, macOS)" FAIL "$secs" "build failed (log: $log)"
    elif [[ $wcount -gt 0 ]]; then
        printf '%s\n' "$warnings" | head -10 >&2
        record "Xcode build (Debug, macOS)" FAIL "$secs" "$wcount warning(s) (log: $log)"
    else
        record "Xcode build (Debug, macOS)" PASS "$secs" "0 warnings"
    fi
}

# ------------------------------------------------- 2. Swift tests (quick, or full)
build_tests() {
    # Every Swift file directly in Tools/tests/swift/ belongs to the test harness; the subfolders are separate tools.
    swiftc -O -swift-version 6 -warnings-as-errors $CORE_SOURCES OppenGPX/State/*.swift Tools/tests/swift/*.swift \
        -o "$TEST_BIN" >"$LOG_DIR/swiftc.log" 2>&1
}

step_swift_quick() {
    local t0; t0=$(now)
    if ! build_tests; then
        tail -15 "$LOG_DIR/swiftc.log" >&2
        record "Swift tests: compile" FAIL "$(( $(now) - t0 ))" "log: $LOG_DIR/swiftc.log"
        return
    fi
    local compiled=$(( $(now) - t0 ))
    record "Swift tests: compile" PASS "$compiled"
    t0=$(now)
    "$TEST_BIN" --quick "$ROUTING" >"$LOG_DIR/swift-quick.log" 2>&1
    local rc=$?
    local secs=$(( $(now) - t0 ))
    if [[ $rc -eq 0 ]]; then
        record "Swift tests: quick suite" PASS "$secs"
    else
        tail -15 "$LOG_DIR/swift-quick.log" >&2
        record "Swift tests: quick suite" FAIL "$secs" "log: $LOG_DIR/swift-quick.log"
    fi
}

# ------------------------------------------------------ 2b. Swift tools compile
# The tools in Tools/ are not run by the gate, but each must still compile (type-check with warnings as
# errors) against the current sources, so none can silently fall behind. A new tool folder must be added here.
step_tools() {
    local t0; t0=$(now)
    local log="$LOG_DIR/tools.log" failed="" tool sources flags
    : >"$log"
    for tool in routebench matchbench tilebench textpreview routeidentity make_app_icon; do
        flags="" sources="$CORE_SOURCES Tools/tests/swift/TestSupport.swift Tools/tests/swift/$tool/main.swift"
        case "$tool" in
            matchbench|routeidentity) flags="-parse-as-library" ;;
            tilebench) sources="$sources OppenGPX/State/*.swift" ;;
            make_app_icon) sources="Tools/make_app_icon.swift" ;;
        esac
        # shellcheck disable=SC2086
        if ! swiftc -typecheck -swift-version 6 -warnings-as-errors $flags $sources >>"$log" 2>&1; then failed+="$tool "; fi
    done
    local secs=$(( $(now) - t0 ))
    if [[ -z "$failed" ]]; then
        record "Swift tools: type-check" PASS "$secs" "6 tools"
    else
        grep -E 'error|warning' "$log" | head -10 >&2
        record "Swift tools: type-check" FAIL "$secs" "failed: $failed(log: $log)"
    fi
}

# ------------------------------------------------------ 3. Forbidden-pattern scan
# scan_sources <dir>: prints every forbidden match under <dir> (nothing if clean).
scan_sources() {
    local dir="$1" pattern found files
    # Code/text patterns anywhere under the directory.
    for pattern in "import MapKit" "import CoreLocation" "URLSession" "NWConnection" "CLLocationManager"; do
        found=$(grep -rIn --exclude-dir='*.xcassets' -e "$pattern" "$dir" 2>/dev/null)
        [[ -n "$found" ]] && printf '[%s]\n%s\n' "$pattern" "$found"
    done
    # Standard output/error and logging are allowed only inside OppenGPX/Features/Debug/ (the DEBUG-only harness):
    # print/debugPrint/dump/NSLog/NSLogv/fputs/printf/os_log... (called, or used as a value: `let p = print`, `map(print)`, `[print]`, `c ? print : nil`, `f(handler: print)`, `return print`, `?? print`, `[1: print]`, an array element on its own line; exotic multi-line forms are not detected, and a comment that contains `return print` or `x ? y : print` is flagged),
    # Logger (any use of the name: `Logger(...)`, `Logger.init(...)`, `os.Logger`, `: Logger`), OSLog, stdout/stderr,
    # FileHandle.standardOutput/Error, FileHandle(fileDescriptor:) and write(1|2, ...) are violations anywhere else. A method that merely has
    # such a name on some object (`view.print(nil)`, a `.print(` on a continuation line, `x.dump`) is not: the name must not follow a dot
    # (the qualified forms `Swift.print`, `Darwin.printf`, `os.os_log` have their own pattern).
    # Exempt: only files under <scanned dir>/Features/Debug/ (a nested Core/Features/Debug or any other Debug folder is not).
    local swift_files out_pattern
    local names='print|debugPrint|dump|NSLog|NSLogv|fputs|fprintf|printf|puts|putchar|os_log|os_signpost|vprintf|vfprintf|vsyslog|perror|syslog'
    swift_files=$(find "$dir" -type f -name '*.swift' -not -path "$dir/Features/Debug/*" 2>/dev/null)
    if [[ -n "$swift_files" ]]; then
        for out_pattern in \
            "(^|[^A-Za-z0-9_.])($names)[[:space:]]*\\(" \
            "=[[:space:]]*($names)([^A-Za-z0-9_(.]|\$)" \
            "[(,[{][[:space:]]*($names)[[:space:]]*[],)}]" \
            "\\?[[:space:]]*($names)[[:space:]]*:" \
            "(^|[^A-Za-z0-9_.])($names)[[:space:]]+as[[:space:]]" \
            "[]A-Za-z0-9_]:[[:space:]]*($names)[[:space:]]*[],);}]" \
            "\\?.*:[[:space:]]*($names)[[:space:]]*\$" \
            "(^|[^A-Za-z0-9_.])(return|\\?\\?)[[:space:]]+($names)([^A-Za-z0-9_(.]|\$)" \
            "^[[:space:]]*($names)[[:space:]]*,[[:space:]]*\$" \
            "(^|[^A-Za-z0-9_])(Swift|Darwin|Foundation|Glibc|os)[[:space:]]*\\.[[:space:]]*($names)([^A-Za-z0-9_]|\$)" \
            '(^|[^A-Za-z0-9_.])Logger([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])os[[:space:]]*\.[[:space:]]*Logger|(^|[^A-Za-z0-9_.])OSLog([^A-Za-z0-9_]|$)' \
            '(^|[^A-Za-z0-9_])(stdout|stderr)([^A-Za-z0-9_]|$)|STD(OUT|ERR)_FILENO|\.standard(Output|Error)' \
            'FileHandle[[:space:]]*\.[[:space:]]*standard(Output|Error)' \
            'FileHandle[[:space:]]*\([[:space:]]*fileDescriptor' \
            '(^|[^A-Za-z0-9_.])write[[:space:]]*\([[:space:]]*[12][[:space:]]*,'; do
            found=$(printf '%s\n' "$swift_files" | while IFS= read -r f; do grep -Hn -E "$out_pattern" "$f"; done)
            [[ -n "$found" ]] && printf '[stdout/log output outside Features/Debug/: %s]\n%s\n' "$out_pattern" "$found"
        done
    fi
    # NSLocation* keys and the network-client entitlement in plist/entitlements files.
    files=$(find "$dir" \( -name '*.plist' -o -name '*.entitlements' \) -type f 2>/dev/null)
    if [[ -n "$files" ]]; then
        found=$(printf '%s\n' "$files" | while IFS= read -r f; do grep -Hn 'NSLocation' "$f"; done)
        [[ -n "$found" ]] && printf '[NSLocation* key in plist]\n%s\n' "$found"
        found=$(printf '%s\n' "$files" | while IFS= read -r f; do
            # <key>com.apple.security.network.client</key> followed by <true/>
            awk -v F="$f" '
                /com\.apple\.security\.network\.client/ { seen=NR }
                seen && NR>seen && NR<=seen+2 && /<true\/>/ { print F ":" NR ": network.client = true"; seen=0 }
            ' "$f"
        done)
        [[ -n "$found" ]] && printf '[network-client entitlement true]\n%s\n' "$found"
    fi
}

# scan_project_file <file>: this project generates Info.plist and entitlements from build settings, so check
# those too: network client must not be YES, sandbox must be YES, no location build settings.
scan_project_file() {
    local proj="$1" found
    [[ -f "$proj" ]] || { printf '[project file %s not found]\n' "$proj"; return; }
    found=$(grep -nE '"ENABLE_OUTGOING_NETWORK_CONNECTIONS"[[:space:]]*:[[:space:]]*"(YES|1|TRUE)"' "$proj")
    [[ -n "$found" ]] && printf '[ENABLE_OUTGOING_NETWORK_CONNECTIONS is YES]\n%s\n' "$found"
    grep -qE '"ENABLE_APP_SANDBOX"[[:space:]]*:[[:space:]]*"YES"' "$proj" \
        || printf '[ENABLE_APP_SANDBOX is not YES in %s]\n' "$proj"
    found=$(grep -nE 'NSLocation' "$proj")
    [[ -n "$found" ]] && printf '[NSLocation* build setting]\n%s\n' "$found"
    return 0
}

step_forbidden() {
    local t0; t0=$(now)
    # Tools/ is deliberately not scanned.
    local hits; hits="$(scan_sources OppenGPX)$(scan_project_file "$PROJECT/project.xcproj")"
    local secs=$(( $(now) - t0 ))
    if [[ -z "$hits" ]]; then
        record "Forbidden-pattern scan (OppenGPX/)" PASS "$secs" "no matches"
    else
        printf '%s\n' "$hits" >&2
        record "Forbidden-pattern scan (OppenGPX/)" FAIL "$secs" "see matches above"
    fi
}

# Self-test: proves the scan really fails on violations and stays quiet on clean input. It scans fixtures in a
# temporary directory outside the project and never touches OppenGPX/.
step_scan_selftest() {
    local t0; t0=$(now)
    local fx; fx=$(mktemp -d /tmp/ogpx-scan-selftest.XXXXXX) || { record "Scan self-test" FAIL 0 "mktemp failed"; return; }
    local problems=""
    local patterns=("import MapKit" "import CoreLocation" "URLSession" "NWConnection" "CLLocationManager")
    local pattern index=0
    # 1. Every code pattern must be caught.
    for pattern in "${patterns[@]}"; do
        index=$((index + 1))
        mkdir -p "$fx/code$index"
        printf '%s\nlet x = 1\n' "$pattern" > "$fx/code$index/Violation.swift"
        [[ -n "$(scan_sources "$fx/code$index")" ]] || problems+="not detected: $pattern; "
    done
    # 2. NSLocation* key in a plist, network-client entitlement true.
    mkdir -p "$fx/plist" "$fx/entitlements" "$fx/entitlements-false" "$fx/clean" "$fx/project"
    printf '<plist><dict><key>NSLocationWhenInUseUsageDescription</key><string>x</string></dict></plist>\n' > "$fx/plist/Info.plist"
    [[ -n "$(scan_sources "$fx/plist")" ]] || problems+="not detected: NSLocation key; "
    printf '<plist><dict>\n<key>com.apple.security.network.client</key>\n<true/>\n</dict></plist>\n' > "$fx/entitlements/App.entitlements"
    [[ -n "$(scan_sources "$fx/entitlements")" ]] || problems+="not detected: network.client true; "
    # 3. No false positives: network.client false and ordinary code are clean.
    printf '<plist><dict>\n<key>com.apple.security.network.client</key>\n<false/>\n</dict></plist>\n' > "$fx/entitlements-false/App.entitlements"
    printf 'import Foundation\nlet url = "https://example.invalid"\n' > "$fx/clean/Clean.swift"
    [[ -z "$(scan_sources "$fx/entitlements-false")$(scan_sources "$fx/clean")" ]] || problems+="false positive on clean fixtures; "
    # 3b. stdout/logging is a violation outside Features/Debug/, allowed inside it; other folders named Debug are not exempt.
    local variant_index=0 snippet
    for snippet in 'func f() { print("x") }' 'func f() { print ("x") }' 'func f() { debugPrint(1) }' 'func f() { dump(1) }' \
                   'func f() { NSLog("x") }' 'func f() { fputs("x", stderr) }' 'func f() { printf("x") }' \
                   'import os\nlet l = Logger(subsystem: "a", category: "b")' 'import Foundation\nlet h = FileHandle.standardOutput' \
                   'import Foundation\nlet h = FileHandle.standardError' 'import Foundation\nlet h = FileHandle(fileDescriptor: 1)' \
                   'func f() { [1].forEach(print) }' 'func f() { write(1, "x", 1) }' 'let s = stdout' \
                   'import Foundation\nlet h: FileHandle = .standardError' 'func f() { write(STDERR_FILENO, "x", 1) }' 'import Darwin\nlet s = Darwin.stderr' \
                   'func f() { perror("x") }' 'func f() { syslog(1, "x") }' 'import os\nlet l: Logger = .init()' 'func f() { os_signpost(.event, log: .default, name: "x") }' \
                   'let p = Swift.print' \
                   'import os\nlet l = Logger.init(subsystem: "a", category: "b")' 'import os\nlet l = os.Logger(subsystem: "a", category: "b")' \
                   'import os\nlet l: os.Logger = .init(subsystem: "a", category: "b")' 'import os\nlet l: Logger' 'import os\nlet l = OSLog(subsystem: "a", category: "b")' \
                   'func f() { NSLogv("x", getVaList([])) }' 'let p = print' 'let p = debugPrint' 'let p = dump' 'let p = NSLog' 'let p = [print, debugPrint]' \
                   'func f() { [1].map(print) }' 'func f(_ g: (Any...) -> Void = print) {}' 'var p: (Any...) -> Void { print }' 'let p = Foundation.NSLog' \
                   'func f() { vfprintf(stderr, "x", getVaList([])) }' 'let p = os.os_log' \
                   'let p = [print]' 'let p = print as (Any...) -> Void' 'let p = true ? print : nil' 'let p = { print }' 'func f() { g(a, dump) }' \
                   'func f() { g(handler: print) }' 'var p: () -> Void { return print }' 'let f = true ? g : print' 'let h = g ?? print' 'let p = [1: print]' 'let p = [g,\n    print,\n]'; do
        variant_index=$((variant_index + 1))
        mkdir -p "$fx/out$variant_index"
        printf '%b\n' "$snippet" > "$fx/out$variant_index/Violation.swift"
        [[ -n "$(scan_sources "$fx/out$variant_index")" ]] || problems+="not detected: $snippet; "
    done
    mkdir -p "$fx/ok/Features/Debug" "$fx/other/Core/Debug"
    printf 'func f() { print("x"); _ = FileHandle.standardError; NSLog("x") }\n' > "$fx/ok/Features/Debug/Harness.swift"
    printf 'let footprint = blueprint(1)\nlet sprint = 3\nlet textOutput = standardOutputName\n' > "$fx/ok/Clean.swift"
    [[ -z "$(scan_sources "$fx/ok")" ]] || problems+="false positive: Features/Debug/ or a word ending in print; "
    # Methods that merely share a name with an output function are not violations (view.print(nil), .print( on a continuation line, a member used as a value).
    local method_index=0
    for snippet in 'func f(view: V) { view.print(nil) }' 'func f(window: W) { window.print(window) }' 'func f(d: D) { d.dump(to: 1) }' \
                   'func f(v: V) { v\n    .print(nil) }' 'func f(v: V) -> Any { let g = v.print; return g }' 'func f(p: P) { p.printf("x") }' \
                   'func f(v: V) { v.NSLog() }' '// Tap to print' '/// Shows the data dump, then' 'func f() { g(print: true) }' '// note: print' 'func f(print: Int) {}' 'func f() { h(dump: 1, x: 2) }' 'let nsLogger = 1\nlet loggerCount = 2\nlet dumpster = 3'; do
        method_index=$((method_index + 1))
        mkdir -p "$fx/method$method_index"
        printf '%b\n' "$snippet" > "$fx/method$method_index/Clean.swift"
        [[ -z "$(scan_sources "$fx/method$method_index")" ]] || problems+="false positive: $snippet; "
    done
    printf 'func f() { print("x") }\n' > "$fx/other/Core/Debug/Violation.swift"
    [[ -n "$(scan_sources "$fx/other")" ]] || problems+="not detected: print in a Debug folder outside Features/Debug; "
    mkdir -p "$fx/nested/Core/Features/Debug"
    printf 'func f() { print("x") }\n' > "$fx/nested/Core/Features/Debug/Violation.swift"
    [[ -n "$(scan_sources "$fx/nested")" ]] || problems+="not detected: print in a nested Core/Features/Debug; "
    # 4. Project-file settings: outgoing network YES, sandbox missing, and a good file stays clean.
    printf '{ "ENABLE_APP_SANDBOX": "YES", "ENABLE_OUTGOING_NETWORK_CONNECTIONS": "YES" }\n' > "$fx/project/network-yes.xcproj"
    [[ -n "$(scan_project_file "$fx/project/network-yes.xcproj")" ]] || problems+="not detected: outgoing network YES; "
    printf '{ "ENABLE_OUTGOING_NETWORK_CONNECTIONS": "NO" }\n' > "$fx/project/no-sandbox.xcproj"
    [[ -n "$(scan_project_file "$fx/project/no-sandbox.xcproj")" ]] || problems+="not detected: sandbox not YES; "
    printf '{ "ENABLE_APP_SANDBOX": "YES", "ENABLE_OUTGOING_NETWORK_CONNECTIONS": "NO" }\n' > "$fx/project/good.xcproj"
    [[ -z "$(scan_project_file "$fx/project/good.xcproj")" ]] || problems+="false positive on a good project file; "
    rm -rf "$fx"
    local secs=$(( $(now) - t0 ))
    if [[ -z "$problems" ]]; then
        record "Scan self-test (fixtures in /tmp)" PASS "$secs" "detects all violation kinds, no false positives"
    else
        printf 'Scan self-test failed: %s\n' "$problems" >&2
        record "Scan self-test (fixtures in /tmp)" FAIL "$secs" "$problems"
    fi
}

# -------------------------------------------------------------- 4. Data budget
step_data() {
    local t0; t0=$(now)
    local out
    out=$("$PY" -I - "$ROUTING" "$MAX_PACK_BYTES" <<'PYEOF'
import json, os, sys
routing, limit = sys.argv[1], int(sys.argv[2])
manifest = json.load(open(os.path.join(routing, "provinces.json")))
provinces = manifest["provinces"]
problems = []
if len(provinces) != 81:
    problems.append(f"manifest lists {len(provinces)} provinces, expected 81")
manifest_total = sum(p["bytes"] for p in provinces)
disk_total = 0
for p in provinces:
    path = os.path.join(routing, p["file"])
    if not os.path.isfile(path):
        problems.append(f"missing pack {p['file']}")
        continue
    size = os.path.getsize(path)
    disk_total += size
    if size != p["bytes"]:
        problems.append(f"{p['file']}: manifest says {p['bytes']} bytes, file is {size}")
if disk_total > limit:
    problems.append(f"packs total {disk_total} bytes > {limit}")
if manifest_total > limit:
    problems.append(f"manifest total {manifest_total} bytes > {limit}")
print(f"{len(provinces)} provinces, {disk_total} bytes on disk ({disk_total/1e6:.2f} MB), limit {limit}")
if problems:
    print("\n".join(problems), file=sys.stderr)
    sys.exit(1)
PYEOF
    )
    local rc=$?
    local secs=$(( $(now) - t0 ))
    if [[ $rc -eq 0 ]]; then
        record "Data: 81 provinces, size budget" PASS "$secs" "$out"
    else
        record "Data: 81 provinces, size budget" FAIL "$secs" "$out"
    fi
}

# ------------------------------------------------------ 4a. Legal copies
# The About screen shows OppenGPX/Resources/Legal/NOTICE.txt, GPL-3.0.txt and ODbL-1.0.txt; they must be identical to the
# project's NOTICE, LICENSE and LICENSES/ODbL-1.0.txt.
step_legal() {
    local t0; t0=$(now)
    local problems=""
    cmp -s NOTICE OppenGPX/Resources/Legal/NOTICE.txt || problems+="OppenGPX/Resources/Legal/NOTICE.txt differs from NOTICE; "
    cmp -s LICENSES/ODbL-1.0.txt OppenGPX/Resources/Legal/ODbL-1.0.txt || problems+="OppenGPX/Resources/Legal/ODbL-1.0.txt differs from LICENSES/ODbL-1.0.txt; "
    cmp -s LICENSE OppenGPX/Resources/Legal/GPL-3.0.txt || problems+="OppenGPX/Resources/Legal/GPL-3.0.txt differs from LICENSE; "
    if [[ -n "$problems" ]]; then
        record "Legal texts: bundled copies" FAIL "$(( $(now) - t0 ))" "$problems"
    else
        record "Legal texts: bundled copies" PASS "$(( $(now) - t0 ))" "identical to NOTICE, LICENSE and LICENSES/ODbL-1.0.txt"
    fi
}

# ------------------------------------------------------ 4b. Provenance metadata
# No file of the repository may carry a C2PA manifest (a JUMBF block, raw, in a PNG chunk or as base64 in an SVG) or a tag that names
# Claude as its generator. Images are searched for the name itself, text files for a generator phrase, so that ordinary mentions pass.
# scan_metadata <dir> <file with NUL-separated relative paths>: prints one line per finding (nothing if clean).
scan_metadata() {
    "$PY" -I - "$1" "$2" <<'PYEOF'
import base64, os, re, struct, sys, zlib

folder, listing = sys.argv[1], sys.argv[2]
PNG = b"\x89PNG\r\n\x1a\n"
# The patterns are written so that this script does not match itself.
box = b"jumd" + b"c2pa"      # the start of the C2PA description box
manifest = [re.compile(rb"jumb[\s\S]{4}jumd"), re.compile(re.escape(box)),
            re.compile(rb"<c2pa[:]\w+[^<>]*>\s*[A-Za-z0-9+/]|xmlns[:]c2pa\s*=", re.I)]   # markup; a text may name it
for shift in range(3):       # the same box as base64, at each of the three alignments
    whole = base64.b64encode(b"\0" * shift + box)
    manifest.append(re.compile(re.escape(whole[[0, 2, 3][shift]:(shift + len(box)) // 3 * 4])))
name = re.compile(rb"claude|anthropic", re.I)
phrase = re.compile(rb"(generat(ed|or)|creat(ed|or)|made|produced|co-authored|software|producer)([ _-]?(by|with|using|tool))?\W{0,12}(claude|anthropic)\b"
                    rb"|\b(author|tool)[\"']?\s*[:=]\s*[\"']?(claude|anthropic)\b", re.I)
IMAGES = (".png", ".svg", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".tif", ".tiff", ".pdf", ".icns", ".ico")

def inflate(data):
    try:
        return zlib.decompressobj().decompress(data)
    except zlib.error:
        return b""

def png_parts(data):
    """The chunks other than the pixels, compressed text unpacked, and anything after the last chunk."""
    parts, index = [], 8
    while index + 8 <= len(data):
        length, kind = struct.unpack(">I4s", data[index:index + 8])
        body = data[index + 8:index + 8 + length]
        if kind == b"caBX":
            yield "C2PA chunk (caBX)", None
        if kind != b"IDAT":
            parts.append(body)
        if kind in (b"zTXt", b"iTXt"):
            parts += [inflate(body[m.start():]) for m in re.finditer(rb"\x78[\x01\x5e\x9c\xda]", body)]
        index += 12 + length
        if kind == b"IEND":
            break
    parts.append(data[index:])
    yield None, b"\n".join(parts)

for path in filter(None, open(listing, "rb").read().split(b"\0")):
    path = os.fsdecode(path)
    full = os.path.join(folder, path)
    if not os.path.isfile(full):
        continue             # deleted in the working folder
    data, found = open(full, "rb").read(), set()
    if data.startswith(PNG):
        for finding, rest in png_parts(data):
            if finding:
                found.add(finding)
            else:
                data = rest
    if any(pattern.search(data) for pattern in manifest):
        found.add("C2PA/JUMBF block")
    is_image = path.lower().endswith(IMAGES) or b"\0" in data
    if (name if is_image else phrase).search(data):
        found.add("generator tag")
    for finding in sorted(found):
        print(f"{path}: {finding}")
PYEOF
}

step_metadata() {
    local t0; t0=$(now)
    local list="$LOG_DIR/files.list" hits rc fx problems="" kind
    # 1. The scan finds each kind of metadata in fixtures, and passes clean files.
    fx=$(mktemp -d /tmp/ogpx-metadata-selftest.XXXXXX) || { record "Provenance metadata" FAIL 0 "mktemp failed"; return; }
    "$PY" -I - "$fx" <<'PYEOF'
import base64, os, struct, sys, zlib
def chunk(kind, body): return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
def png(*extra): return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1, 1, 8, 0, 0, 0, 0)) + b"".join(extra) + chunk(b"IDAT", zlib.compress(b"\0\0")) + chunk(b"IEND", b"")
block = struct.pack(">I", 38) + b"jumb" + struct.pack(">I", 30) + b"jumd" + b"c2pa" + b"\0\x11\0\x10\x80\0\0\xaa\0\x38\x9b\x71\x03c2pa\0"
tool = b"Cla" + b"ude"
files = {
    "bad-chunk.png": png(chunk(b"caBX", block)), "bad-text.png": png(chunk(b"tEXt", b"Software\0" + tool)),
    "bad-packed.png": png(chunk(b"zTXt", b"Software\0\0" + zlib.compress(b"made with " + tool))), "bad-tail.png": png() + block,
    "bad-tag.svg": b"<svg><metadata><c2pa" + b":manifest>AAAA</c2pa" + b":manifest></metadata></svg>",
    "bad-name.svg": b"<svg><!-- " + tool + b" --></svg>", "bad-raw.bin": b"x" * 9 + block, "bad-phrase.md": b"Generated " + b"with " + tool + b" Code\n",
    "bad-author.json": b'{ "author" : "' + tool + b'" }', "bad-tool.json": b'{"tool": "' + tool + b'"}',
    "good-prose.md": b"The `xmlns:" + b"c2pa` attribute and the `<c2pa" + b":manifest>` element were removed.\n",
    "good.json": b'{ "author" : "xcode", "version" : 1 }',
    "good.png": png(chunk(b"tEXt", b"Title\0map")), "good.svg": b"<svg><!-- icon --><path d='M0 0'/></svg>",
    "good.md": b"A random number generator. The folder ." + tool.lower() + b"/ is private. No C2PA data.\n",
}
for shift in range(3):
    files[f"bad-base64-{shift}.svg"] = b"<svg><metadata>" + base64.b64encode(b"x" * shift + block) + b"</metadata></svg>"
for name, data in files.items():
    open(os.path.join(sys.argv[1], name), "wb").write(data)
open(os.path.join(sys.argv[1], "list"), "w").write("\0".join(files))
PYEOF
    hits=$(scan_metadata "$fx" "$fx/list") || problems+="the self-test scan failed; "
    for kind in "$fx"/bad-*; do
        kind=$(basename "$kind")
        printf '%s\n' "$hits" | grep -q -F "$kind: " || problems+="not detected: $kind; "
    done
    [[ -f "$fx/bad-chunk.png" ]] || problems+="no fixtures; "
    if printf '%s\n' "$hits" | grep -q '^good'; then problems+="false positive on a clean file; "; fi
    rm -rf "$fx"
    # 2. Every file of the repository, new files included; ignored files (packs, build products) are not.
    if ! git ls-files -z --cached --others --exclude-standard >"$list" 2>/dev/null; then
        [[ -z "$problems" ]] && record "Provenance metadata" PASS "$(( $(now) - t0 ))" "self-test only: not a Git checkout" \
            || record "Provenance metadata" FAIL "$(( $(now) - t0 ))" "$problems"
        return
    fi
    hits=$(scan_metadata . "$list"); rc=$?
    [[ $rc -eq 0 ]] || problems+="the scan failed; "
    if [[ -n "$hits" ]]; then printf '%s\n' "$hits" >&2; problems+="metadata found, see above; "; fi
    if [[ -z "$problems" ]]; then
        record "Provenance metadata" PASS "$(( $(now) - t0 ))" "$(tr -cd '\0' <"$list" | wc -c | tr -d ' ') files, no C2PA/JUMBF block or generator tag"
    else
        record "Provenance metadata" FAIL "$(( $(now) - t0 ))" "$problems"
    fi
}

# ------------------------------------------------- 4c. Release build without the debug harness
# Builds Release (clean, zero warnings) and proves that no DEBUG-only code or launch-argument handling is compiled in:
# the marker strings of OppenGPX/Features/Debug must be absent from every Mach-O in the Release app and present in the
# Debug build (the positive control proves the search can find them).
# Swift keeps string literals of 15 bytes or less inside the machine code, where `strings` cannot see them, so the flag-like
# markers must be at least 16 bytes long (checked below), and every marker must be found in the Debug build (the control).
DEBUG_MARKERS=("-ogpx-debug-scene" "-ogpx-debug-shot" "-ogpx-debug-appearance" "-ogpx-debug-bench-zooms" "SELFTEST ALL PASSED"
               "DebugScenes" "ogpx.debug.scenes" "ogpx-empty-routing" "BENCH cached cell sets"
               "APPSELFTEST ALL PASSED" "ogpx-damaged-routing" "in-process accessibility probe reached" "-ogpx-debug-cores-only"
               "-ogpx-debug-release-diagnostics" "TEXTSELFTEST ALL PASSED")
marker_hits() { # app-dir marker -> hits in its executables/dylibs
    local app="$1" marker="$2" total=0 file hits
    while IFS= read -r file; do
        hits=$(strings -a "$file" | grep -c -F -e "$marker")
        total=$(( total + hits ))
    done < <(find "$app/Contents/MacOS" "$app/Contents/Frameworks" -type f 2>/dev/null)
    echo "$total"
}

marker_problems() { # debug-app release-app -> the problems found (nothing if the Release app is clean)
    local debug_app="$1" app="$2" marker hits problems=""
    for marker in "${DEBUG_MARKERS[@]}"; do
        if [[ "$marker" == -* && ${#marker} -lt 16 ]]; then problems+="flag marker too short for strings(1): $marker; "; fi
        hits=$(marker_hits "$debug_app" "$marker")
        [[ "$hits" -ge 1 ]] || problems+="marker not found in the Debug build (control): $marker; "
        hits=$(marker_hits "$app" "$marker")
        [[ "$hits" -eq 0 ]] || problems+="$hits hit(s) of '$marker' in the Release app; "
    done
    # A missing or empty Release app would have no hits at all.
    [[ -x "$app/Contents/MacOS/OppenGPX" ]] || problems+="no executable in the Release app: $app; "
    printf '%s' "$problems"
}

step_release() {
    local t0; t0=$(now)
    local log="$LOG_DIR/xcodebuild-release.log"
    local derived="$LOG_DIR/DerivedDataRelease"
    xcodebuild -project "$PROJECT" -scheme OppenGPX -configuration Release \
        -destination 'platform=macOS' -derivedDataPath "$derived" clean build >"$log" 2>&1
    local rc=$?
    local wcount=0 warnings; warnings=$(grep -E '^[^ ].*: warning: ' "$log" | sort -u)
    [[ -n "$warnings" ]] && wcount=$(printf '%s\n' "$warnings" | wc -l | tr -d ' ')
    local app="$derived/Build/Products/Release/OppenGPX.app"
    local debug_app="$DERIVED/Build/Products/Debug/OppenGPX.app"
    if [[ $rc -ne 0 ]]; then
        grep -E 'error:' "$log" | sort -u | head -10 >&2
        record "Release build" FAIL "$(( $(now) - t0 ))" "build failed (log: $log)"; return
    fi
    if [[ $wcount -gt 0 ]]; then
        printf '%s\n' "$warnings" | head -10 >&2
        record "Release build" FAIL "$(( $(now) - t0 ))" "$wcount warning(s) (log: $log)"; return
    fi
    local problems; problems=$(marker_problems "$debug_app" "$app")
    if [[ -n "$problems" ]]; then
        record "Release build: no debug harness" FAIL "$(( $(now) - t0 ))" "$problems"
    else
        record "Release build: no debug harness" PASS "$(( $(now) - t0 ))" "0 warnings; all ${#DEBUG_MARKERS[@]} markers found in Debug, 0 hits in Release"
    fi
}

# ------------------------------------------------------- 5. Full-only steps
step_full() {
    local t0; t0=$(now)
    # The built .app (from step_build) is the second argument, so the bundle test is part of the full suite.
    local app="$DERIVED/Build/Products/Debug/OppenGPX.app"
    local rc secs
    if [[ ! -d "$app" ]]; then
        record "Swift tests: full suite + bundle" FAIL 0 "built app missing at $app (build step failed?)"
    else
        "$TEST_BIN" "$ROUTING" "$app" >"$LOG_DIR/swift-full.log" 2>&1
        rc=$?
        secs=$(( $(now) - t0 ))
        if [[ $rc -eq 0 ]] && grep -q "PASS app bundle" "$LOG_DIR/swift-full.log"; then
            record "Swift tests: full suite + bundle" PASS "$secs"
        else
            tail -15 "$LOG_DIR/swift-full.log" >&2
            record "Swift tests: full suite + bundle" FAIL "$secs" "log: $LOG_DIR/swift-full.log"
        fi
    fi

    t0=$(now)
    OGPX_ROUTING_DIR="$ROUTING" "$PY" -m unittest Tools/tests/python/test_pipeline.py >"$LOG_DIR/python.log" 2>&1
    rc=$?
    secs=$(( $(now) - t0 ))
    if [[ $rc -eq 0 ]]; then
        record "Python tests" PASS "$secs" "$(tail -3 "$LOG_DIR/python.log" | tr '\n' ' ')"
    else
        tail -15 "$LOG_DIR/python.log" >&2
        record "Python tests" FAIL "$secs" "log: $LOG_DIR/python.log"
    fi
}

if [[ ${#MARKER_APPS[@]} -gt 0 ]]; then
    problems=$(marker_problems "${MARKER_APPS[0]}" "${MARKER_APPS[1]}")
    if [[ -n "$problems" ]]; then echo "debug marker check FAILED: $problems" >&2; exit 1; fi
    echo "debug marker check: all ${#DEBUG_MARKERS[@]} markers found in Debug, 0 hits in Release"
    exit 0
fi

START=$(now)
step_build
step_swift_quick
step_tools
step_scan_selftest
step_forbidden
step_data
step_legal
step_metadata
if [[ $FULL -eq 1 ]]; then
    step_release
    if [[ -x "$TEST_BIN" ]]; then step_full; else record "Swift tests: full suite" FAIL 0 "test binary missing (compile failed)"; fi
fi

echo
echo "=== Tools/check.sh summary $( [[ $FULL -eq 1 ]] && echo '(--full)' ) ==="
printf '%s\n' "${RESULTS[@]}"
echo "Total: $(( $(now) - START ))s"
if [[ $FAILED -eq 0 ]]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
exit $FAILED
