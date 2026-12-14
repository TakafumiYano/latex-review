#!/bin/bash
set -euo pipefail
ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${1:-$ROOT/dist/codex-review-0.6.2/LaTeX Review Git.app}"
RESULTS="${2:-$ROOT/test-output/mixed-review/$(date +%Y%m%d-%H%M%S)}"
[[ -d "$APP/Contents/Resources" && ! -e "$RESULTS" ]] || { echo 'Use an existing app and a fresh output folder.' >&2; exit 1; }
mkdir -p "$RESULTS/module-cache"
RESULTS="$(cd "$RESULTS" && pwd)"
FIXTURE="$(mktemp -d /private/tmp/latex-review-mixed.XXXXXX)"
mkdir "$FIXTURE/projects"
for name in demo image-review research-review; do cp -R "$ROOT/examples/$name" "$FIXTURE/projects/$name"; done
for name in codex-stale codex-pending; do cp -R "$ROOT/examples/image-review" "$FIXTURE/projects/$name"; done
TEST_APP="$RESULTS/MixedReviewWorkflowSmoke.app"
mkdir -p "$TEST_APP/Contents/MacOS"
cp -R "$APP/Contents/Resources" "$TEST_APP/Contents/"
cp "$APP/Contents/Info.plist" "$TEST_APP/Contents/"
# This executable exists only in this isolated test app. The production backend
# discovers it first in its runtime PATH and launches a real child process.
cat > "$TEST_APP/Contents/Resources/runtime/codex" <<'FAKE_CODEX'
#!/usr/bin/env node
// LATEX_REVIEW_TEST_FAKE_CODEX — deterministic fixture editor, never an LLM.
import fs from 'node:fs';
import path from 'node:path';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
const digest = data => crypto.createHash('sha256').update(data).digest('hex');
if (process.argv.includes('--version')) { process.stdout.write('codex test-only fixture\n'); process.exit(0); }
const config = JSON.parse(fs.readFileSync(process.env.LATEX_REVIEW_FAKE_CODEX_CONFIG, 'utf8'));
let evidence = { status: 'started', fakeCLI: true, executable: fs.realpathSync(process.argv[1]), arguments: process.argv.slice(2) };
const writeEvidence = () => fs.writeFileSync(config.witness, JSON.stringify(evidence, null, 2));
try {
  assert.equal(config.testOnly, true);
  const project = fs.realpathSync(config.project);
  assert.equal(fs.realpathSync(process.cwd()), project);
  const argv = process.argv.slice(2);
  assert(argv.includes('exec') && argv.includes('--json') && argv.at(-1) === '-');
  assert.equal(fs.realpathSync(argv[argv.indexOf('-C') + 1]), project);
  const prompt = fs.readFileSync(0, 'utf8');
  evidence.prompt = prompt;
  const jsonStart = prompt.lastIndexOf('\n{');
  assert(jsonStart >= 0, 'Missing structured saved-comment evidence');
  const payload = JSON.parse(prompt.slice(jsonStart + 1));
  evidence.payload = payload;
  assert.equal(payload.currentSource.displayedPDFBuildId, config.expectedBuildID);
  assert.equal(payload.comments.length, 1);
  const comment = payload.comments[0];
  assert.equal(comment.id, config.comment.id);
  assert.equal(comment.instruction, config.comment.instruction);
  assert.equal(comment.historical, true, 'Saved PDF evidence was presented as current source geometry');
  assert.deepEqual(comment.savedPDFSelection, config.comment.anchor);
  assert.deepEqual(comment.savedSourceCandidate ?? null, config.comment.source ?? null);
  assert.equal(comment.currentSourceCandidate ?? null, null, 'Historical selection exposed a current source candidate');
  const images = argv.flatMap((arg, index) => arg === '--image' ? [argv[index + 1]] : []);
  assert.equal(images.length, 1);
  assert.equal(fs.realpathSync(images[0]), fs.realpathSync(comment.image));
  assert.equal(comment.imageUnavailable, false);
  const image = fs.readFileSync(images[0]);
  assert.equal(digest(image), config.comment.imageSHA256);
  assert.deepEqual(Array.from(image.subarray(0, 4)), [137, 80, 78, 71]);
  assert.equal(payload.savedDirectEdits.length, config.expectedPendingCount);
  if (config.expectedPendingCount) {
    const pending = payload.savedDirectEdits[0];
    assert.equal(pending.file, config.directEdit.file);
    assert.equal(pending.original, config.directEdit.original);
    assert.equal(pending.replacement, config.directEdit.replacement);
  }
  const metadata = JSON.parse(fs.readFileSync(path.join(project, '.latex-review/project.json'), 'utf8'));
  assert.equal(metadata.build.id, config.expectedBuildID, 'PDF was compiled before Codex launch');
  let builds = 0;
  for (const name of fs.readdirSync(process.env.LATEX_REVIEW_DIAGNOSTICS_DIR)) {
    if (!name.startsWith('backend-') || !name.endsWith('.jsonl')) continue;
    for (const line of fs.readFileSync(path.join(process.env.LATEX_REVIEW_DIAGNOSTICS_DIR, name), 'utf8').trim().split('\n')) {
      try { if (JSON.parse(line).event === 'build.started') builds++; } catch {}
    }
  }
  assert.equal(builds, config.expectedCompileCount, 'An implicit compile preceded Codex');
  const file = path.join(project, config.edit.file);
  assert.equal(path.dirname(file), project, 'Fake editor only supports a root fixture file');
  const before = fs.readFileSync(file);
  assert.equal(digest(before), config.sourceBeforeSHA256, 'Pending source changed before Codex launch');
  const text = before.toString('utf8');
  assert.equal(text.split(config.edit.original).length, 2, 'Caption fixture must be unique');
  evidence = { ...evidence, status: 'validated', buildIDAtLaunch: metadata.build.id, compileCountAtLaunch: builds,
    imageSHA256: digest(image), sourceBeforeSHA256: digest(before), savedSelectionPreserved: true,
    pendingSourcePreserved: true, noPrecompile: true };
  writeEvidence();
  process.stdout.write(JSON.stringify({ type: 'thread.started', thread_id: 'isolated-fake-codex' }) + '\n');
  fs.writeFileSync(file, text.replace(config.edit.original, config.edit.replacement));
  const summary = `${comment.id}: main.tex の図の説明を更新しました。保存済みの本文修正を保持しました。`;
  process.stdout.write(JSON.stringify({ type: 'item.completed', item: { type: 'file_change' } }) + '\n');
  process.stdout.write(JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: summary } }) + '\n');
  evidence.status = 'passed'; evidence.sourceAfterSHA256 = digest(fs.readFileSync(file)); writeEvidence();
} catch (error) {
  evidence.status = 'failed'; evidence.error = error.stack; writeEvidence();
  process.stderr.write(String(error.stack) + '\n'); process.exitCode = 1;
}
FAKE_CODEX
chmod 755 "$TEST_APP/Contents/Resources/runtime/codex"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.latexreview.mixed-review-workflow-smoke' "$TEST_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable MixedReviewWorkflowSmoke' "$TEST_APP/Contents/Info.plist"
SOURCES=()
for source in "$ROOT"/native/Sources/*.swift; do
    [[ "$(basename "$source")" == App.swift ]] || SOURCES+=("$source")
done
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx13.0" -O \
    -module-cache-path "$RESULTS/module-cache" -framework SwiftUI -framework AppKit -framework PDFKit \
    "${SOURCES[@]}" "$ROOT/native/Tests/MixedReviewWorkflowSmoke.swift" -o "$TEST_APP/Contents/MacOS/MixedReviewWorkflowSmoke"
codesign --force --deep --sign - "$TEST_APP"
LATEX_REVIEW_SUPPORT_DIR="$FIXTURE/support" \
LATEX_REVIEW_MIXED_FIXTURES="$FIXTURE/projects" \
LATEX_REVIEW_FAKE_CODEX_CONFIG="$RESULTS/fake-codex-config.json" \
LATEX_REVIEW_TEST_OUTPUT="$RESULTS" \
    "$TEST_APP/Contents/MacOS/MixedReviewWorkflowSmoke"
