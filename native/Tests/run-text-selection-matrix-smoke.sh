#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/two-modes-final-0.5.1/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/text-selection-matrix/$(date +%Y%m%d-%H%M%S)}"
SOURCE="${3:-$ROOT/native/Sources}"
[[ -d "$APP/Contents/Resources" && ! -e "$RESULTS" ]] || { echo "Use an existing app and a fresh output folder." >&2; exit 1; }
mkdir -p "$RESULTS"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-selection-matrix.XXXXXX)"
mkdir "$FIXTURE/projects"
cp -R "$ROOT/examples/demo" "$FIXTURE/projects/demo"
cp -R "$ROOT/examples/image-review" "$FIXTURE/projects/image-review"
cp -R "$ROOT/examples/research-review" "$FIXTURE/projects/research-review"
TEST_APP="$RESULTS/TextSelectionMatrixSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.text-selection-matrix' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable TextSelectionMatrixSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$SOURCE"/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/TextSelectionMatrixSmoke.swift" -o "$TEST_APP/Contents/MacOS/TextSelectionMatrixSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_MATRIX_FIXTURES="$FIXTURE/projects" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/TextSelectionMatrixSmoke"
