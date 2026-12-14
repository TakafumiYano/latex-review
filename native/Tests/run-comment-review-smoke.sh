#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:?Supply the freshly built application}"
RESULTS="${2:-$ROOT/test-output/comment-review/$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" && ! -e "$RESULTS" ]] || { echo 'Use an existing app and a fresh output folder.' >&2; exit 1; }
mkdir -p "$RESULTS/module-cache" "$RESULTS/source"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-comment-review.XXXXXX)"
cp -R "$ROOT/examples/demo" "$FIXTURE/project"
TEST_APP="$RESULTS/CommentReviewSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
# No LLM may run in this regression, even if a future UI change dispatches it.
cat > "$TEST_APP/Contents/Resources/runtime/codex" <<'SENTINEL'
#!/bin/sh
if [ "${1:-}" = '--version' ]; then echo 'codex isolated test sentinel'; exit 0; fi
printf '%s\n' 'Unexpected Codex invocation' > "$LATEX_REVIEW_CODEX_SENTINEL"
exit 99
SENTINEL
chmod 755 "$TEST_APP/Contents/Resources/runtime/codex"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.comment-review-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable CommentReviewSmoke' "$TEST_APP/Contents/Info.plist"
# Freeze every Swift input before compiling so subsequent unrelated edits cannot
# create a mixed-version binary or trigger Swift's input-modified error.
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] && continue
    cp "$source" "$RESULTS/source/"
    SOURCES+=("$RESULTS/source/$(basename "$source")")
done
cp "$ROOT/native/Tests/CommentReviewSmoke.swift" "$RESULTS/source/"
shasum -a 256 "$RESULTS/source/"*.swift > "$RESULTS/source-sha256.txt"
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -module-cache-path "$RESULTS/module-cache" -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$RESULTS/source/CommentReviewSmoke.swift" -o "$TEST_APP/Contents/MacOS/CommentReviewSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_COMMENT_FIXTURE="$FIXTURE/project" \
LATEX_REVIEW_CODEX_SENTINEL="$RESULTS/unexpected-codex.txt" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/CommentReviewSmoke"
