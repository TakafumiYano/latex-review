#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
OUTPUT="${1:-$ROOT/test-output/direct-text-edit/model-regression}"
mkdir -p "$OUTPUT/module-cache"
OUTPUT="$(cd "$OUTPUT" && pwd)"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" \
    -module-cache-path "$OUTPUT/module-cache" -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/TextEditModelRegression.swift" -o "$OUTPUT/TextEditModelRegression"
LATEX_REVIEW_SUPPORT_DIR="$OUTPUT/Support" \
LATEX_REVIEW_TEST_REPORT="$OUTPUT/text-edit-model-report.json" \
    "$OUTPUT/TextEditModelRegression"
