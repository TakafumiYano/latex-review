import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const base = process.env.REVIEW_URL || 'http://127.0.0.1:4173';
const realCodex = process.env.RUN_CODEX_E2E === '1';
const output = path.join(root, 'test-output');
await fs.mkdir(output, { recursive: true });
const project = await fs.mkdtemp(path.join(output, 'review-example-'));
await fs.copyFile(path.join(root, 'examples/demo/main.tex'), path.join(project, 'main.tex'));
await fs.cp(path.join(root, 'examples/demo/sections'), path.join(project, 'sections'), { recursive: true });
let playwright;
try { playwright = await import('playwright'); }
catch { playwright = await import(path.join(os.homedir(), '.cache/codex-runtimes/codex-primary-runtime/dependencies/node/node_modules/playwright/index.mjs')); }
const browser = await playwright.chromium.launch({ channel: 'chrome', headless: true });
const page = await browser.newPage({ viewport: { width: 1440, height: 1060 }, deviceScaleFactor: 1 });
const browserErrors = [];
page.on('pageerror', error => browserErrors.push(error.message));

async function api(endpoint, body, method = body === undefined ? 'GET' : 'POST') {
  const response = await fetch(`${base}${endpoint}`, {
    method, headers: { 'Content-Type': 'application/json', Origin: base },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const data = await response.json();
  if (!response.ok) throw new Error(`${endpoint}: ${response.status} ${JSON.stringify(data)}`);
  return data;
}
async function waitJob(timeout = 180_000) {
  const start = Date.now();
  while (Date.now() - start < timeout) {
    const state = await api('/api/state');
    if (state.job && state.job.status !== 'running') {
      assert.equal(state.job.status, 'completed', state.job.error || JSON.stringify(state.job));
      return state;
    }
    await new Promise(resolve => setTimeout(resolve, 800));
  }
  throw new Error('ジョブが制限時間内に終了しませんでした。');
}
const hash = buffer => createHash('sha256').update(buffer).digest('hex');
try {
  await page.goto(base);
  await page.locator('#open-project').click();
  await page.locator('#project-root').fill(project);
  await page.locator('#main-file').fill('main.tex');
  await page.locator('#engine').selectOption('tectonic');
  await page.locator('#project-submit').click();
  await page.waitForFunction(() => !document.getElementById('project-dialog').open);
  let state = await api('/api/state');
  if (state.job?.status === 'running') state = await waitJob();
  if (!state.project.pdfUrl) {
    await page.locator('#build-button').click();
    state = await waitJob();
  }
  await page.locator('#pdf-pages canvas').first().waitFor({ timeout: 30_000 });
  await page.waitForFunction(() => document.querySelectorAll('.textLayer span').length > 20);
  console.log('PDF表示まで確認しました。');
  await page.screenshot({ path: path.join(output, 'app-before.png'), fullPage: true });
  const beforePdf = Buffer.from(await (await fetch(new URL(state.project.pdfUrl, base))).arrayBuffer());
  const quote = '逆問題とは、観測データから原因を推定する問題です。';
  const replacement = '逆問題とは、観測された結果を手がかりに、その原因を推定する問題です。';

  // Select the actual text layer, spanning PDF.js runs if needed.
  const selection = await page.evaluate(needle => {
    for (const layer of document.querySelectorAll('.textLayer')) {
      const walker = document.createTreeWalker(layer, NodeFilter.SHOW_TEXT);
      const nodes = []; let content = ''; let n;
      while ((n = walker.nextNode())) { nodes.push({ node: n, offset: content.length }); content += n.textContent; }
      const normalized = content.replace(/\s/g, '');
      const pos = normalized.indexOf(needle);
      if (pos < 0) continue;
      const offsets = []; for (let i = 0; i < content.length; i++) if (!/\s/.test(content[i])) offsets.push(i);
      const start = offsets[pos], end = offsets[pos + needle.length - 1] + 1;
      const first = nodes.findLast(item => item.offset <= start);
      const last = nodes.findLast(item => item.offset < end);
      const range = document.createRange();
      range.setStart(first.node, start - first.offset); range.setEnd(last.node, end - last.offset);
      const selected = window.getSelection(); selected.removeAllRanges(); selected.addRange(range);
      const rect = range.getBoundingClientRect();
      layer.dispatchEvent(new PointerEvent('pointerup', { bubbles: true, clientX: rect.right, clientY: rect.bottom, pointerId: 1 }));
      document.dispatchEvent(new Event('selectionchange'));
      return { text: selected.toString(), x: rect.right, y: rect.bottom };
    }
    return null;
  }, quote);
  assert.ok(selection, 'サンプル本文をPDFのテキスト層から選択できる');
  await page.locator('#comment-composer').waitFor({ state: 'visible', timeout: 10_000 });
  const instruction = `選択した一文「${quote}」だけを「${replacement}」に置き換えてください。他の文章、数式、図表、書式は変えないでください。`;
  await page.locator('#comment-text').fill(instruction);
  await page.locator('#comment-save').click();
  await page.waitForFunction(() => document.getElementById('comment-count').textContent.includes('1'));
  state = await api('/api/state');
  assert.equal(state.comments.length, 1);
  assert.equal(state.comments[0].anchor.kind, 'text');
  assert.equal(state.comments[0].source.file, 'main.tex');
  const commentId = state.comments[0].id;
  await page.reload();
  await page.locator('#pdf-pages canvas').first().waitFor();
  await page.waitForFunction(() => document.getElementById('comment-count').textContent.includes('1'));
  assert.equal((await api('/api/state')).comments[0].id, commentId, 'コメントを再読み込みできる');
  await page.screenshot({ path: path.join(output, 'app-comment.png'), fullPage: true });
  console.log('文字選択、コメント保存、原稿の特定、再読込後の保持を確認しました。');

  if (realCodex) {
    await page.locator('#select-all').check();
    await page.locator('#revise-button').click();
    console.log('実際のCodexに修正を依頼しました。');
    await new Promise(resolve => setTimeout(resolve, 500));
    state = await waitJob(300_000);
    const source = await fs.readFile(path.join(project, 'main.tex'), 'utf8');
    assert.ok(source.includes(replacement), '実際のCodexがLaTeX原稿を修正した');
    assert.ok(!source.includes(quote), '元の一文が置換された');
    assert.equal(state.comments.find(c => c.id === commentId).status, 'review');
    const afterPdf = Buffer.from(await (await fetch(new URL(state.project.pdfUrl, base))).arrayBuffer());
    assert.notEqual(hash(afterPdf), hash(beforePdf), 'PDFが実際に再生成された');
    await fs.writeFile(path.join(output, 'updated-sample.pdf'), afterPdf);
    await page.waitForFunction(expected => [...document.querySelectorAll('.textLayer')].some(layer => layer.textContent.replace(/\s/g, '').includes(expected)), replacement, { timeout: 30_000 });
    await page.screenshot({ path: path.join(output, 'app-updated.png'), fullPage: true });
  }
  assert.deepEqual(browserErrors, [], 'ブラウザに未処理JavaScriptエラーがない');
  const report = { ok: true, realCodex, project, commentId, quote, replacement: realCodex ? replacement : null,
    pdfBuildId: state.project.pdfBuildId, browserErrors, checkedAt: new Date().toISOString(),
    checks: ['project-open', 'real-tex-compile', 'pdf-render', 'text-selection', 'source-anchor', 'comment-persistence', ...(realCodex ? ['real-codex-edit', 'pdf-recompile', 'updated-pdf-visible', 'review-state'] : [])] };
  await fs.writeFile(path.join(output, 'e2e-result.json'), JSON.stringify(report, null, 2));
  console.log(JSON.stringify(report, null, 2));
} catch (error) {
  await page.screenshot({ path: path.join(output, 'e2e-failure.png'), fullPage: true }).catch(() => {});
  console.error(error);
  process.exitCode = 1;
} finally {
  await browser.close();
}
