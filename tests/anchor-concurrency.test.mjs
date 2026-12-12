import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { createReviewServer } from '../server.mjs';

async function fixture() {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-anchor-concurrency-')));
  const project = path.join(root, 'document'), otherProject = path.join(root, 'other');
  for (const directory of [project, otherProject]) await fs.mkdir(directory);
  await fs.writeFile(path.join(project, 'main.tex'), '最初の説明です。\n編集対象の文章です。');
  await fs.writeFile(path.join(otherProject, 'main.tex'), '別のプロジェクトの原稿です。');
  const app = await createReviewServer({
    appRoot: root, projectRoot: project, executables: { tectonic: 'fixture-compiler' },
    runProcess: async (_command, args) => {
      const outdir = args[args.indexOf('--outdir') + 1];
      await fs.writeFile(path.join(outdir, 'main.pdf'), '%PDF-1.4\nfixture');
      return { code: 0, stdout: '', stderr: '' };
    }
  });
  app.server.listen(0, '127.0.0.1');
  await once(app.server, 'listening');
  const base = `http://127.0.0.1:${app.server.address().port}`;
  async function request(route, body, method = 'POST') {
    const response = await fetch(base + route, {
      method, headers: { 'Content-Type': 'application/json', Origin: base },
      body: JSON.stringify(body), signal: AbortSignal.timeout(5000)
    });
    return { status: response.status, data: await response.json() };
  }
  async function build() {
    assert.equal((await request('/api/build', {})).status, 202);
    for (let attempt = 0; attempt < 200; attempt++) {
      const state = await app.getState();
      if (state.job?.finishedAt) { assert.equal(state.job.status, 'completed'); return state; }
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error('Fixture build timed out');
  }
  const state = await build();
  const anchor = { kind: 'text', page: 1, buildId: state.project.pdfBuildId, quote: '編集対象の文章です。', rects: [{ x: 0.1, y: 0.2, width: 0.4, height: 0.04 }] };
  return { app, project, otherProject, anchor, request, build, cleanup: async () => { await app.close(); await fs.rm(root, { recursive: true, force: true }); } };
}

// Hold actual source I/O, rather than relying on machine speed or a large document.
// Other reads continue, so the concurrent HTTP request can complete normally.
function holdNextSourceRead(t, project) {
  const original = fs.readFile;
  let entered, release, held = false;
  const started = new Promise(resolve => { entered = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  const mock = t.mock.method(fs, 'readFile', async function (file, ...args) {
    if (!held && file === path.join(project, 'main.tex') && args[0] === 'utf8') {
      held = true; entered(); await gate;
    }
    return original.call(this, file, ...args);
  });
  return { started, release, restore: () => mock.mock.restore() };
}

test('位置照合の読み取り中もコメントを保存・更新できる', { timeout: 10000 }, async t => {
  const setup = await fixture(), hold = holdNextSourceRead(t, setup.project);
  const anchor = { ...setup.anchor, kind: 'region', quote: '' };
  let preview;
  try {
    preview = setup.request('/api/anchor', { anchor });
    await hold.started;
    const saved = await setup.request('/api/comments', { text: '説明を追加', anchor });
    assert.equal(saved.status, 201, '読み取り専用の位置照合が保存ロックを保持しない');
    const comment = saved.data.comments[0];
    assert.equal(comment.source.file, 'main.tex');
    assert.equal(comment.source.line, 1);
    assert.equal(comment.source.method, 'unmapped', '画像選択の対応候補がなくてもコメントを保存できる');
    const updated = await setup.request(`/api/comments/${comment.id}`, { text: '初学者向けに説明を追加' }, 'PATCH');
    assert.equal(updated.status, 200);
    const stored = JSON.parse(await fs.readFile(path.join(setup.project, '.latex-review/comments.json'), 'utf8'));
    assert.equal(stored[0].text, '初学者向けに説明を追加');
    hold.release();
    const result = await preview;
    assert.equal(result.status, 200);
    assert.deepEqual(result.data, comment.source);
  } finally { hold.release(); await preview?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});

test('コメント保存が原稿を読み取り中でも位置照合を行える', { timeout: 10000 }, async t => {
  const setup = await fixture(), hold = holdNextSourceRead(t, setup.project);
  let saving;
  try {
    saving = setup.request('/api/comments', { text: '説明を追加', anchor: setup.anchor });
    await hold.started;
    const preview = await setup.request('/api/anchor', { anchor: setup.anchor });
    assert.equal(preview.status, 200, '位置照合は既存の保存ロックにも妨げられない');
    assert.equal(preview.data.line, 2);
    hold.release();
    assert.equal((await saving).status, 201);
  } finally { hold.release(); await saving?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});

test('照合中にプロジェクトを切り替えたら旧プロジェクトの候補を返さない', { timeout: 10000 }, async t => {
  const setup = await fixture(), hold = holdNextSourceRead(t, setup.project);
  let preview;
  try {
    preview = setup.request('/api/anchor', { anchor: setup.anchor });
    await hold.started;
    assert.equal((await setup.request('/api/project', { root: setup.otherProject })).status, 200);
    hold.release();
    const result = await preview;
    assert.equal(result.status, 409);
    assert.equal(result.data.file, undefined);
    const current = await setup.request('/api/anchor', { anchor: { kind: 'document' } });
    assert.equal(current.status, 200);
    assert.match(current.data.excerpt, /別のプロジェクト/);
  } finally { hold.release(); await preview?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});

test('照合中のPDF再生成と最初から古いbuildIdの照合を拒否する', { timeout: 10000 }, async t => {
  const setup = await fixture(), hold = holdNextSourceRead(t, setup.project);
  let preview;
  try {
    preview = setup.request('/api/anchor', { anchor: setup.anchor });
    await hold.started;
    const state = await setup.build();
    assert.notEqual(state.project.pdfBuildId, setup.anchor.buildId);
    hold.release();
    assert.equal((await preview).status, 409);
    const stale = await setup.request('/api/anchor', { anchor: setup.anchor });
    assert.equal(stale.status, 409);
    assert.equal(stale.data.file, undefined);
    const current = await setup.request('/api/anchor', { anchor: { ...setup.anchor, buildId: state.project.pdfBuildId } });
    assert.equal(current.status, 200);
    assert.equal(current.data.line, 2);
  } finally { hold.release(); await preview?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});

test('照合中に原稿が変更されPDFが古くなったら候補を返さない', { timeout: 10000 }, async t => {
  const setup = await fixture(), hold = holdNextSourceRead(t, setup.project);
  let preview;
  try {
    preview = setup.request('/api/anchor', { anchor: setup.anchor });
    await hold.started;
    await fs.writeFile(path.join(setup.project, 'main.tex'), '外部で追記された前置き。\n編集対象の文章です。');
    hold.release();
    const result = await preview;
    assert.equal(result.status, 409);
    assert.equal(result.data.file, undefined);
    assert.equal((await setup.request('/api/anchor', { anchor: setup.anchor })).status, 409);
  } finally { hold.release(); await preview?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});
