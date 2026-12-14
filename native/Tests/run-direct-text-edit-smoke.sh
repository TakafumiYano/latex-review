#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/direct-text-editing/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/direct-text-edit-$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" ]] || { echo "Build the app before running this test." >&2; exit 1; }
[[ ! -e "$RESULTS" ]] || { echo "Use a new test output folder." >&2; exit 1; }
mkdir -p "$RESULTS"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-text-smoke.XXXXXX)"
mkdir "$FIXTURE/project"
cp "$ROOT/examples/image-review/main.tex" "$FIXTURE/project/"
cp -R "$ROOT/examples/image-review/images" "$FIXTURE/project/"
TEST_APP="$RESULTS/DirectTextEditSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.direct-text-edit-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable DirectTextEditSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/DirectTextEditSmoke.swift" -o "$TEST_APP/Contents/MacOS/DirectTextEditSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_TEXT_PROJECT="$FIXTURE/project" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/DirectTextEditSmoke"
