import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { createReviewServer } from '../server.mjs';
import { safePath, findQuoteMatches, codexPublicEvent } from '../lib/backend.mjs';

test('引用照合は日本語の改行と書式を扱い、同一引用の複数候補を隠さない', () => {
  const source = '\\section{例}\nこれは\\textbf{日本語}の\n説明です。\n% これは日本語の説明です。\nこれは日本語の説明です。';
  assert.deepEqual(findQuoteMatches(source, 'これは日本語の説明です。').map(m => m.line), [2, 5]);
  assert.deepEqual(findQuoteMatches(source, '存在しない文章'), []);
});

test('プロジェクト外パスと外部へのsymlinkを拒否する', async () => {
  const base = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-path-test-')));
  try {
    const root = path.join(base, 'project'); await fs.mkdir(root);
    await fs.writeFile(path.join(base, 'outside.tex'), 'outside');
    await fs.symlink(path.join(base, 'outside.tex'), path.join(root, 'linked.tex'));
    await assert.rejects(safePath(root, '../outside.tex'), e => e.status === 403);
    await assert.rejects(safePath(root, 'linked.tex'), e => e.status === 403);
    assert.equal(await safePath(root, 'new/build.pdf', { mustExist: false }), path.join(root, 'new/build.pdf'));
  } finally { await fs.rm(base, { recursive: true, force: true }); }
});

test('Codexの非公開推論・ツール出力を画面用イベントに出さない', () => {
  for (const type of ['reasoning', 'reasoning_summary', 'command_execution', 'mcp_tool_call']) {
    assert.equal(codexPublicEvent(JSON.stringify({ type: 'item.completed', item: { type, text: 'internal', aggregated_output: 'internal' } })), null);
  }
  assert.equal(codexPublicEvent(JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: '修正しました' } })).summary, '修正しました');
});

test('HTTPフローは保存・失敗時のPDF維持・古い位置の拒否・キャンセル中の排他を守る', async () => {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-http-test-')));
  const project = path.join(root, 'examples/demo');
  await fs.mkdir(project, { recursive: true });
  await fs.writeFile(path.join(project, 'main.tex'), '日本語の原稿です。');
  await fs.mkdir(path.join(root, 'public'));
  await fs.writeFile(path.join(root, 'public/index.html'), '<html>test</html>');
  let mode = 'ok'; let release; let sequence = 0;
  const runner = async (_command, args) => {
    if (mode === 'hold') await new Promise(resolve => { release = resolve; });
    if (mode === 'fail') return { code: 1, stdout: '', stderr: 'intentional compile error' };
    const outdir = args[args.indexOf('--outdir') + 1];
    await fs.mkdir(outdir, { recursive: true });
    await fs.writeFile(path.join(outdir, 'main.pdf'), `%PDF-1.4\nfixture-${++sequence}`);
    return { code: 0, stdout: '', stderr: '' };
  };
  const app = await createReviewServer({ appRoot: root, projectRoot: project, executables: { tectonic: 'fixture-compiler', codex: 'fixture-codex' }, runProcess: runner });
  app.server.listen(0, '127.0.0.1'); await once(app.server, 'listening');
  const url = `http://127.0.0.1:${app.server.address().port}`;
  async function request(route, body, method = body ? 'POST' : 'GET', origin = url) {
    const response = await fetch(url + route, { method, headers: { 'Content-Type': 'application/json', Origin: origin }, body: body ? JSON.stringify(body) : undefined });
    return { status: response.status, data: await response.json() };
  }
  async function terminal() {
    for (let i = 0; i < 100; i++) { const state = await app.getState(); if (state.job?.status !== 'running') { await new Promise(r => setTimeout(r, 20)); return state; } await new Promise(r => setTimeout(r, 10)); }
    throw new Error('fixture job did not finish');
  }
  try {
    assert.equal((await request('/api/build', {}, 'POST', 'https://unrelated.example')).status, 403);
    assert.equal((await request('/api/build', {})).status, 202);
    let state = await terminal(); assert.equal(state.job.status, 'completed');
    const firstBuild = state.project.pdfBuildId;
    const firstPdf = await (await fetch(url + state.project.pdfUrl)).text();
    const anchor = { kind: 'text', page: 1, buildId: firstBuild, quote: '日本語の原稿です。', rects: [{ x: 0.1, y: 0.2, width: 0.3, height: 0.04 }] };
    let saved = await request('/api/comments', { text: '説明を追加', anchor });
    assert.equal(saved.status, 201); const id = saved.data.comments[0].id;
    assert.equal(saved.data.comments[0].source.file, 'main.tex');
    assert.equal((await request('/api/project', { root: project })).data.comments[0].id, id);
    assert.equal((await request('/api/source?file=../../outside.tex')).status, 403);
    mode = 'fail'; await request('/api/build', {}); state = await terminal();
    assert.equal(state.job.status, 'failed'); assert.equal(state.project.pdfBuildId, firstBuild);
    assert.equal(await (await fetch(url + state.project.pdfUrl)).text(), firstPdf);
    mode = 'ok'; await fs.appendFile(path.join(project, 'main.tex'), '\n外部で追加');
    assert.equal((await app.getState()).project.pdfStale, true);
    assert.equal((await request('/api/revise', { commentIds: [id] })).status, 409);
    await request('/api/build', {}); state = await terminal();
    assert.notEqual(state.project.pdfBuildId, firstBuild); assert.equal(state.comments[0].stale, true);
    assert.equal((await request('/api/comments', { text: '古い選択', anchor })).status, 409);
    mode = 'hold'; await request('/api/build', {});
    for (let i = 0; i < 100 && !release; i++) await new Promise(r => setTimeout(r, 5));
    assert.ok(release);
    assert.equal((await request('/api/project', { root: project })).status, 409);
    await request('/api/jobs/cancel', {});
    assert.equal((await request('/api/build', {})).status, 409, '中止の後始末中に次の処理を開始しない');
    release(); await new Promise(r => setTimeout(r, 50));
    assert.equal((await app.getState()).job.status, 'cancelled');
    assert.equal((await request('/api/project', { root: project })).status, 200);
  } finally { release?.(); await app.close(); await fs.rm(root, { recursive: true, force: true }); }
});
