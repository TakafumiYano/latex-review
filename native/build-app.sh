#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="${LATEX_REVIEW_DIST_DIR:-$PROJECT_ROOT/dist}"
SYMBOLS_DIR="${LATEX_REVIEW_SYMBOLS_DIR:-$PROJECT_ROOT/output/symbols}"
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
SYMBOL_STAGE=""
cleanup() {
    result=$?
    if [[ $result -ne 0 && -n "$BACKUP_APP" && -d "$BACKUP_APP" && ! -e "$FINAL_APP" ]]; then
        mv "$BACKUP_APP" "$FINAL_APP"
    fi
    if [[ -n "$SYMBOL_STAGE" ]]; then rm -rf "$SYMBOL_STAGE"; fi
    rm -rf "$STAGE_DIR"
    exit "$result"
}
trap cleanup EXIT

# Freeze only build inputs before compiling. The archive records the exact
# sources used, including uncommitted changes, and never includes user projects,
# repository history, credentials, tests, or diagnostic records.
SOURCE_ROOT="$STAGE_DIR/source"
SOURCE_INPUTS=("${SWIFT_SOURCES[@]}" "${LIB_SOURCES[@]}"
    "$PROJECT_ROOT/server.mjs" "$PROJECT_ROOT/package.json"
    "$SCRIPT_DIR/backend-launcher.mjs" "$SCRIPT_DIR/build-app.sh"
    "$SCRIPT_DIR/Info.plist" "$SCRIPT_DIR/make-icon.swift" "$SCRIPT_DIR/README.md")
if [[ -f "$SCRIPT_DIR/NODE-LICENSE.txt" ]]; then SOURCE_INPUTS+=("$SCRIPT_DIR/NODE-LICENSE.txt"); fi
while IFS= read -r -d '' source_file; do
    SOURCE_INPUTS+=("$source_file")
done < <(/usr/bin/find "$PROJECT_ROOT/examples/demo" -type d -name '.latex-review' -prune -o -type f -name '*.tex' -print0)
"$RUNTIME_NODE" --input-type=module - "$PROJECT_ROOT" "$SOURCE_ROOT" "$STAGE_DIR/source-sha256.txt" "${SOURCE_INPUTS[@]}" <<'NODE'
import fs from 'node:fs';
import path from 'node:path';
import { createHash } from 'node:crypto';
const [root, destination, digestFile, ...inputs] = process.argv.slice(2);
const digest = createHash('sha256');
const realRoot = fs.realpathSync(root);
for (const file of [...new Set(inputs)].sort()) {
    const relative = path.relative(root, file);
    const realRelative = path.relative(realRoot, fs.realpathSync(file));
    if (relative.startsWith('../') || path.isAbsolute(relative) || realRelative.startsWith('../') || path.isAbsolute(realRelative) || fs.lstatSync(file).isSymbolicLink()) {
        throw new Error('Build inputs must be ordinary files within the source tree.');
    }
    const bytes = fs.readFileSync(file);
    const target = path.join(destination, relative);
    fs.mkdirSync(path.dirname(target), { recursive: true });
    fs.writeFileSync(target, bytes);
    digest.update(relative + '\0' + bytes.length + '\0');
    digest.update(bytes);
}
fs.writeFileSync(digestFile, digest.digest('hex'));
NODE
SOURCE_COMMIT="$(git -C "$PROJECT_ROOT" rev-parse --verify HEAD 2>/dev/null || true)"
SOURCE_DIRTY=true
if git -C "$PROJECT_ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [[ -z "$(git -C "$PROJECT_ROOT" status --porcelain --untracked-files=normal)" ]]; then SOURCE_DIRTY=false; fi
fi
SWIFT_SOURCES=("$SOURCE_ROOT"/native/Sources/*.swift)
LIB_SOURCES=("$SOURCE_ROOT"/lib/*.mjs)

CONTENTS="$STAGE_APP/Contents"
RESOURCES="$CONTENTS/Resources"
BACKEND="$RESOURCES/backend"
mkdir -p "$CONTENTS/MacOS" "$RESOURCES/runtime" "$BACKEND/lib" "$BACKEND/examples/demo"
cp "$SOURCE_ROOT/native/Info.plist" "$CONTENTS/Info.plist"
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
cp "$SOURCE_ROOT/server.mjs" "$BACKEND/server.mjs"
cp "${LIB_SOURCES[@]}" "$BACKEND/lib/"
cp "$SOURCE_ROOT/native/backend-launcher.mjs" "$BACKEND/native-launcher.mjs"

# The bundled sample contains editable source only, never project/user state.
while IFS= read -r -d '' source_file; do
    relative="${source_file#"$SOURCE_ROOT/examples/demo/"}"
    mkdir -p "$BACKEND/examples/demo/$(dirname -- "$relative")"
    cp "$source_file" "$BACKEND/examples/demo/$relative"
done < <(/usr/bin/find "$SOURCE_ROOT/examples/demo" -type f -name '*.tex' -print0)

cp -L "$RUNTIME_NODE" "$RESOURCES/runtime/node"
chmod 755 "$RESOURCES/runtime/node"
NODE_ROOT="$(cd -- "$(dirname -- "$RUNTIME_NODE")/.." && pwd)"
for license_source in "$NODE_ROOT/LICENSE" "$NODE_ROOT/LICENSE.txt" "$NODE_ROOT/share/doc/node/LICENSE" "$SCRIPT_DIR/NODE-LICENSE.txt"; do
    if [[ -f "$license_source" ]]; then
        cp "$license_source" "$RESOURCES/runtime/NODE-LICENSE.txt"
        break
    fi
done
cp "$SOURCE_ROOT/native/README.md" "$RESOURCES/README.md"

echo "Drawing app icon…"
/usr/bin/xcrun swift "$SOURCE_ROOT/native/make-icon.swift" "$STAGE_DIR/AppIcon.iconset"
/usr/bin/iconutil -c icns "$STAGE_DIR/AppIcon.iconset" -o "$RESOURCES/AppIcon.icns"
echo "Compiling native app ($TARGET_ARCH)…"
/usr/bin/xcrun swiftc -swift-version 5 -target "$TARGET_ARCH-apple-macosx13.0" -O -g \
    -module-name LaTeXReview -debug-prefix-map "$SOURCE_ROOT=/LaTeXReviewSource" \
    -file-compilation-dir /LaTeXReviewSource \
    -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SWIFT_SOURCES[@]}" -o "$STAGE_DIR/LaTeXReview"

# swiftc's link step runs dsymutil while its temporary object files still exist.
# Keep its .dSYM outside the app, and reject incomplete or mismatched symbols.
DSYM="$STAGE_DIR/LaTeXReview.dSYM"
if [[ ! -f "$DSYM/Contents/Resources/DWARF/LaTeXReview" ]]; then
    echo "The compiler did not produce the required release dSYM." >&2; exit 1
fi
BINARY_UUID="$(/usr/bin/xcrun dwarfdump --uuid "$STAGE_DIR/LaTeXReview" | /usr/bin/awk '{print $2}')"
DSYM_UUID="$(/usr/bin/xcrun dwarfdump --uuid "$DSYM" | /usr/bin/awk '{print $2}')"
if [[ -z "$BINARY_UUID" || "$BINARY_UUID" != "$DSYM_UUID" ]]; then
    echo "Executable and dSYM UUIDs do not match." >&2; exit 1
fi
mv "$STAGE_DIR/LaTeXReview" "$CONTENTS/MacOS/LaTeXReview"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$CONTENTS/Info.plist")"
APP_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$CONTENTS/Info.plist")"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$CONTENTS/Info.plist")"
"$RUNTIME_NODE" --input-type=module - "$RESOURCES/build-info.json" "$APP_VERSION" "$APP_BUILD" "$VARIANT" "$SOURCE_COMMIT" "$SOURCE_DIRTY" "$STAGE_DIR/source-sha256.txt" "$BINARY_UUID" "$TARGET_ARCH" "$BUNDLE_ID" <<'NODE'
import fs from 'node:fs';
import { randomUUID } from 'node:crypto';
const [output, version, build, variant, commit, dirty, hashFile, binaryUUID, architecture, bundleID] = process.argv.slice(2);
fs.writeFileSync(output, JSON.stringify({
    schema_version: 1, version, build, variant, bundle_id: bundleID,
    source_commit: /^[0-9a-f]{40}$/.test(commit) ? commit : null,
    source_dirty: dirty === 'true', source_sha256: fs.readFileSync(hashFile, 'utf8'),
    binary_uuid: binaryUUID, architecture, built_at: new Date().toISOString(),
    archive_id: randomUUID()
}, null, 2) + '\n');
NODE

# Local ad-hoc signing. This is not a notarized distribution build.
/usr/bin/codesign --force --sign - "$RESOURCES/runtime/node"
/usr/bin/codesign --force --deep --sign - "$STAGE_APP"
/usr/bin/codesign --verify --deep --strict "$STAGE_APP"

# Publish the private archive first. Each build has its own immutable directory,
# even when the compiler reuses a UUID for identical executable code.
ARCHIVE_ID="$("$RUNTIME_NODE" -e 'process.stdout.write(require(process.argv[1]).archive_id)' "$RESOURCES/build-info.json")"
mkdir -p -m 700 "$SYMBOLS_DIR/$BINARY_UUID"
SYMBOL_STAGE="$(mktemp -d "$SYMBOLS_DIR/$BINARY_UUID/.pending.XXXXXX")"
cp -R "$DSYM" "$SYMBOL_STAGE/LaTeXReview.dSYM"
cp "$CONTENTS/MacOS/LaTeXReview" "$SYMBOL_STAGE/LaTeXReview"
cp "$RESOURCES/build-info.json" "$SYMBOL_STAGE/build-info.json"
cp -R "$SOURCE_ROOT" "$SYMBOL_STAGE/source"
SYMBOL_ARCHIVE="$SYMBOLS_DIR/$BINARY_UUID/$ARCHIVE_ID"
if [[ -e "$SYMBOL_ARCHIVE" ]]; then echo "Symbol archive already exists; refusing to overwrite it." >&2; exit 1; fi
mv "$SYMBOL_STAGE" "$SYMBOL_ARCHIVE"
SYMBOL_STAGE=""

# Do not replace a previous working app until compilation and signing succeed.
if [[ -e "$FINAL_APP" ]]; then
    BACKUP_APP="$STAGE_DIR/previous.app"
    mv "$FINAL_APP" "$BACKUP_APP"
fi
mv "$STAGE_APP" "$FINAL_APP"
BACKUP_APP=""
echo "Built: $FINAL_APP"
echo "Private symbols and source: $SYMBOL_ARCHIVE"
