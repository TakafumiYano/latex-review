#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/git-preview/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/diagnostics-native-$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" && ! -e "$RESULTS" ]] || { echo "Build the app and use a new results directory." >&2; exit 1; }
mkdir -p "$RESULTS"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-diagnostics-smoke.XXXXXX)"
mkdir "$FIXTURE/project"
cp "$ROOT/examples/research-review/main.tex" "$ROOT/examples/research-review/references.tex" "$FIXTURE/project/"
cp -R "$ROOT/examples/research-review/images" "$ROOT/examples/research-review/sections" "$FIXTURE/project/"
TEST_APP="$RESULTS/DiagnosticsSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.diagnostics-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable DiagnosticsSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/DiagnosticsSmoke.swift" -o "$TEST_APP/Contents/MacOS/DiagnosticsSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" LATEX_REVIEW_TEST_PROJECT="$FIXTURE/project" LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/DiagnosticsSmoke"
