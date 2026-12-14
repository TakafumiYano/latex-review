#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/direct-text-editing/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/manual-pdf-update/$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" && ! -e "$RESULTS" ]] || { echo "Use an existing app and a fresh output folder." >&2; exit 1; }
mkdir -p "$RESULTS/module-cache"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-manual-update.XXXXXX)"
mkdir "$FIXTURE/projects"
cp -R "$ROOT/examples/demo" "$FIXTURE/projects/demo"
cp -R "$ROOT/examples/image-review" "$FIXTURE/projects/image-review"
TEST_APP="$RESULTS/ManualPDFUpdateSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.manual-pdf-update-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable ManualPDFUpdateSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -module-cache-path "$RESULTS/module-cache" -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/ManualPDFUpdateSmoke.swift" -o "$TEST_APP/Contents/MacOS/ManualPDFUpdateSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_MANUAL_FIXTURES="$FIXTURE/projects" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/ManualPDFUpdateSmoke"
