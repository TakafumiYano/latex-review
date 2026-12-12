#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/git-preview/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/git-native-$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" ]] || { echo "Build the app before running this test." >&2; exit 1; }
[[ ! -e "$RESULTS" ]] || { echo "Use a new test output folder." >&2; exit 1; }
mkdir -p "$RESULTS"
RESULTS="$(cd "$RESULTS" && pwd)"
# A system temporary directory avoids accidentally using the source repo's .git.
FIXTURE="$(mktemp -d /private/tmp/latex-review-git-smoke.XXXXXX)"
mkdir "$FIXTURE/project"
cp "$ROOT/examples/image-review/main.tex" "$FIXTURE/project/"
cp -R "$ROOT/examples/image-review/images" "$FIXTURE/project/"
TEST_APP="$RESULTS/GitSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.git-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable GitSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/GitProjectSmoke.swift" -o "$TEST_APP/Contents/MacOS/GitSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_GIT_PROJECT="$FIXTURE/project" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/GitSmoke"
