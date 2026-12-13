#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
OUTPUT="${1:-$ROOT/test-output/gui-redesign/current}"
SOURCE="${2:-$ROOT/native/Sources}"
mkdir -p "$OUTPUT"
OUTPUT="$(cd "$OUTPUT" && pwd)"
SOURCE="$(cd "$SOURCE" && pwd)"
APP="$OUTPUT/DesignPreview.app"
mkdir -p "$APP/Contents/MacOS" "$OUTPUT/module-cache"
cp "$ROOT/native/Info.plist" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.design-preview' "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable DesignPreview' "$APP/Contents/Info.plist"
SOURCES=()
SWIFT_FLAGS=(-swift-version 5)
if [[ "${DESIGN_CAPTURE_REDESIGN:-0}" == 1 ]]; then
    SWIFT_FLAGS+=(-D REDESIGN)
fi
for source in "$SOURCE"/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc "${SWIFT_FLAGS[@]}" -target "$(uname -m)-apple-macosx13.0" -O \
    -module-cache-path "$OUTPUT/module-cache" \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/DesignPreview.swift" -o "$APP/Contents/MacOS/DesignPreview"
codesign --force --sign - "$APP"
if [[ "${DESIGN_CAPTURE_COMPILE_ONLY:-0}" == 1 ]]; then exit 0; fi
LATEX_REVIEW_SUPPORT_DIR="$OUTPUT/Support" \
DESIGN_CAPTURE_OUTPUT="$OUTPUT" \
DESIGN_CAPTURE_PDF="${DESIGN_CAPTURE_PDF:-$ROOT/output/pdf/research-review.pdf}" \
DESIGN_CAPTURE_PROJECT="$ROOT/examples/research-review" \
    "$APP/Contents/MacOS/DesignPreview"
