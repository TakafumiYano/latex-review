#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
OUTPUT="${1:-$ROOT/test-output/pdf-scroll/current}"
SOURCE="${2:-$ROOT/native/Sources}"
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
SOURCE="$(cd "$SOURCE" && pwd)"
APP="$OUTPUT/PDFScrollingRegression.app"
mkdir -p "$APP/Contents/MacOS" "$OUTPUT/module-cache"
cp "$ROOT/native/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.pdf-scrolling-regression' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable PDFScrollingRegression' "$APP/Contents/Info.plist"
SOURCES=()
for source in "$SOURCE"/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -module-cache-path "$OUTPUT/module-cache" -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/PDFScrollingRegression.swift" -o "$APP/Contents/MacOS/PDFScrollingRegression"
codesign --force --sign - "$APP"
if [[ "${PDF_SCROLL_COMPILE_ONLY:-0}" == 1 ]]; then exit 0; fi
LATEX_REVIEW_SUPPORT_DIR="$OUTPUT/Support" \
LATEX_REVIEW_TEST_REPORT="$OUTPUT/pdf-scrolling-report.json" \
    "$APP/Contents/MacOS/PDFScrollingRegression"
