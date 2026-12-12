#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="${LATEX_REVIEW_DIST_DIR:-$PROJECT_ROOT/dist}"
APP_NAME="LaTeX Review.app"
VARIANT="${LATEX_REVIEW_VARIANT:-standard}"
case "$VARIANT" in
    standard) ;;
    git-preview) APP_NAME="LaTeX Review Git.app" ;;
    *) echo "Unknown app variant: $VARIANT" >&2; exit 1 ;;
esac
FINAL_APP="$DIST_DIR/$APP_NAME"
TARGET_ARCH="$(uname -m)"

if [[ "$TARGET_ARCH" != arm64 && "$TARGET_ARCH" != x86_64 ]]; then
    echo "Unsupported Mac architecture: $TARGET_ARCH" >&2
    exit 1
fi

RUNTIME_NODE="${LATEX_REVIEW_NODE:-}"
if [[ -z "$RUNTIME_NODE" ]]; then
    for candidate in \
        "$HOME/.cache/codex-runtimes/codex-primary-runtime/dependencies/node/bin/node" \
        "/Applications/ChatGPT.app/Contents/Resources/node" \
        "$(command -v node || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            RUNTIME_NODE="$candidate"
            break
        fi
    done
fi
if [[ -z "$RUNTIME_NODE" || ! -x "$RUNTIME_NODE" ]]; then
    echo "Node.js was not found. Set LATEX_REVIEW_NODE to a standalone Node executable." >&2
    exit 1
fi

/usr/bin/lipo -verify_arch "$TARGET_ARCH" "$RUNTIME_NODE"
while IFS= read -r dependency; do
    case "$dependency" in
        /System/Library/*|/usr/lib/*) ;;
        *) echo "Node requires an external library and cannot be copied alone: $dependency" >&2; exit 1 ;;
    esac
done < <(/usr/bin/otool -L "$RUNTIME_NODE" | /usr/bin/tail -n +2 | /usr/bin/sed -E 's/^[[:space:]]*([^[:space:]]+).*/\1/')

shopt -s nullglob
SWIFT_SOURCES=("$SCRIPT_DIR"/Sources/*.swift)
LIB_SOURCES=("$PROJECT_ROOT"/lib/*.mjs)
for expected_source in App.swift ReviewModel.swift ReviewUI.swift PDFReviewView.swift; do
    if [[ ! -f "$SCRIPT_DIR/Sources/$expected_source" ]]; then
        echo "Native source is not ready: $expected_source" >&2
        exit 1
    fi
done
if [[ ${#SWIFT_SOURCES[@]} -eq 0 || ${#LIB_SOURCES[@]} -eq 0 || ! -f "$SCRIPT_DIR/backend-launcher.mjs" ]]; then
    echo "Native sources or the backend launcher are missing. Finish generating the sources before building." >&2
    exit 1
fi

mkdir -p "$DIST_DIR"
STAGE_DIR="$(mktemp -d "$DIST_DIR/.latex-review-build.XXXXXX")"
STAGE_APP="$STAGE_DIR/$APP_NAME"
BACKUP_APP=""
cleanup() {
    result=$?
    if [[ $result -ne 0 && -n "$BACKUP_APP" && -d "$BACKUP_APP" && ! -e "$FINAL_APP" ]]; then
        mv "$BACKUP_APP" "$FINAL_APP"
    fi
    rm -rf "$STAGE_DIR"
    exit "$result"
}
trap cleanup EXIT

CONTENTS="$STAGE_APP/Contents"
RESOURCES="$CONTENTS/Resources"
BACKEND="$RESOURCES/backend"
mkdir -p "$CONTENTS/MacOS" "$RESOURCES/runtime" "$BACKEND/lib" "$BACKEND/examples/demo"
cp "$SCRIPT_DIR/Info.plist" "$CONTENTS/Info.plist"
if [[ "$VARIANT" == git-preview ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.desktop.git-preview' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName LaTeXレビュー Git' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName LaTeXレビュー Git' "$CONTENTS/Info.plist"
    /usr/libexec/PlistBuddy -c 'Add :LaTeXReviewSupportDirectory string LaTeX Review Git' "$CONTENTS/Info.plist"
fi
/usr/bin/plutil -lint "$CONTENTS/Info.plist"
# The included Node runtime currently requires macOS 13.5. Do not advertise an
# older deployment target than either the UI or the selected runtime supports.
NODE_MIN_OS="$(/usr/bin/otool -l "$RUNTIME_NODE" | /usr/bin/awk '/LC_BUILD_VERSION/{flag=1;next} flag && /minos/{print $2;exit}')"
if [[ -n "$NODE_MIN_OS" ]]; then
    APP_MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$CONTENTS/Info.plist")"
    EFFECTIVE_MIN_OS="$("$RUNTIME_NODE" -e 'const values=process.argv.slice(1);values.sort((a,b)=>{const x=a.split(".").map(Number),y=b.split(".").map(Number);for(let i=0;i<Math.max(x.length,y.length);i++){const d=(x[i]||0)-(y[i]||0);if(d)return d}return 0});process.stdout.write(values.at(-1))' "$APP_MIN_OS" "$NODE_MIN_OS")"
    /usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $EFFECTIVE_MIN_OS" "$CONTENTS/Info.plist"
fi
cp "$PROJECT_ROOT/server.mjs" "$BACKEND/server.mjs"
cp "${LIB_SOURCES[@]}" "$BACKEND/lib/"
cp "$SCRIPT_DIR/backend-launcher.mjs" "$BACKEND/native-launcher.mjs"

# The bundled sample contains editable source only, never project/user state.
while IFS= read -r -d '' source_file; do
    relative="${source_file#"$PROJECT_ROOT/examples/demo/"}"
    mkdir -p "$BACKEND/examples/demo/$(dirname -- "$relative")"
    cp "$source_file" "$BACKEND/examples/demo/$relative"
done < <(/usr/bin/find "$PROJECT_ROOT/examples/demo" -type d -name '.latex-review' -prune -o -type f -name '*.tex' -print0)

cp -L "$RUNTIME_NODE" "$RESOURCES/runtime/node"
chmod 755 "$RESOURCES/runtime/node"
NODE_ROOT="$(cd -- "$(dirname -- "$RUNTIME_NODE")/.." && pwd)"
for license_source in "$NODE_ROOT/LICENSE" "$NODE_ROOT/LICENSE.txt" "$NODE_ROOT/share/doc/node/LICENSE" "$SCRIPT_DIR/NODE-LICENSE.txt"; do
    if [[ -f "$license_source" ]]; then
        cp "$license_source" "$RESOURCES/runtime/NODE-LICENSE.txt"
        break
    fi
done
cp "$SCRIPT_DIR/README.md" "$RESOURCES/README.md"

echo "Drawing app icon…"
/usr/bin/xcrun swift "$SCRIPT_DIR/make-icon.swift" "$STAGE_DIR/AppIcon.iconset"
/usr/bin/iconutil -c icns "$STAGE_DIR/AppIcon.iconset" -o "$RESOURCES/AppIcon.icns"
echo "Compiling native app ($TARGET_ARCH)…"
/usr/bin/xcrun swiftc -swift-version 5 -target "$TARGET_ARCH-apple-macosx13.0" -O \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SWIFT_SOURCES[@]}" -o "$CONTENTS/MacOS/LaTeXReview"

# Local ad-hoc signing. This is not a notarized distribution build.
/usr/bin/codesign --force --sign - "$RESOURCES/runtime/node"
/usr/bin/codesign --force --deep --sign - "$STAGE_APP"
/usr/bin/codesign --verify --deep --strict "$STAGE_APP"

# Do not replace a previous working app until compilation and signing succeed.
if [[ -e "$FINAL_APP" ]]; then
    BACKUP_APP="$STAGE_DIR/previous.app"
    mv "$FINAL_APP" "$BACKUP_APP"
fi
mv "$STAGE_APP" "$FINAL_APP"
BACKUP_APP=""
echo "Built: $FINAL_APP"
