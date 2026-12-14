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

test('待機中のpreviewは直接修正後のrevisionを上書きせず古い候補を返さない', { timeout: 10000 }, async t => {
  const setup = await fixture();
  const prepared = await setup.request('/api/text-edits/prepare', { anchor: setup.anchor });
  assert.equal(prepared.data.supported, true, prepared.data.reason);
  const hold = holdNextSourceRead(t, setup.project);
  let preview;
  try {
    preview = setup.request('/api/anchor', { anchor: setup.anchor });
    await hold.started;
    const applied = await setup.request('/api/text-edits/apply', { id: prepared.data.id, replacement: '修正された本文の新しい内容です。' });
    assert.equal(applied.status, 200);
    const revision = applied.data.project.textEditRevision;
    hold.release();
    const response = await preview;
    assert.equal(response.status, 409); assert.equal(response.data.file, undefined);
    const state = await setup.app.getState();
    assert.equal(state.project.textEditRevision, revision);
    assert.equal(state.project.pdfReviewReady, true);
    assert.equal(state.textEditPending[0].replacement, '修正された本文の新しい内容です。');
    const current = await setup.request('/api/anchor', { anchor: setup.anchor });
    assert.equal(current.status, 200); assert.equal(current.data, null);
  } finally { hold.release(); await preview?.catch(() => {}); hold.restore(); await setup.cleanup(); }
});

test('コメント作成と再選択のJSON確定直前に外部変更されたら本文・位置・画像を一切変更しない', { timeout: 10000 }, async t => {
  const pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';
  for (const reanchor of [false, true]) {
    const setup = await fixture();
    let pending, release;
    const originalWrite = fs.writeFile;
    let entered, held = false;
    const started = new Promise(resolve => { entered = resolve; });
    const gate = new Promise(resolve => { release = resolve; });
    let mock;
    try {
      const added = await setup.request('/api/comments', { text: '保持する元のコメントです。', anchor: setup.anchor, imageData: pixel });
      assert.equal(added.status, 201);
      const id = added.data.comments[0].id, store = path.join(setup.project, '.latex-review/comments.json');
      const before = await fs.readFile(store), beforeImages = await fs.readdir(path.join(setup.project, '.latex-review/images'));
      mock = t.mock.method(fs, 'writeFile', async function(file, ...args) {
        const result = await originalWrite.call(this, file, ...args);
        if (!held && path.dirname(file) === path.join(setup.project, '.latex-review') && path.basename(file).startsWith('.comments-')) {
          held = true; entered(); await gate;
        }
        return result;
      });
      const anchor = { ...setup.anchor, kind: 'region', rects: [{ x: 0.2, y: 0.3, width: 0.4, height: 0.08 }] };
      pending = setup.request(reanchor ? `/api/comments/${id}` : '/api/comments', { anchor, imageData: pixel, text: '確定前なので保存してはいけないコメントです。' }, reanchor ? 'PATCH' : 'POST');
      await started;
      assert.deepEqual((await setup.app.getState()).comments, added.data.comments, '未確定レコードをpollへ公開しない');
      const file = path.join(setup.project, 'main.tex'), stat = await fs.stat(file), contents = await fs.readFile(file, 'utf8');
      await fs.writeFile(file, contents.replace('最初', '外部'));
      await fs.utimes(file, stat.atime, stat.mtime);
      release();
      const response = await pending;
      assert.equal(response.status, 409);
      assert.deepEqual(await fs.readFile(store), before);
      assert.deepEqual(await fs.readdir(path.join(setup.project, '.latex-review/images')), beforeImages, '拒否した新画像を残さず、元画像を保持');
      const state = await setup.app.getState();
      assert.equal(state.comments.length, 1); assert.equal(state.comments[0].text, '保持する元のコメントです。');
      assert.deepEqual(state.comments[0].anchor, added.data.comments[0].anchor);
      assert.equal((await fs.readdir(path.join(setup.project, '.latex-review'))).some(name => name.startsWith('.comments-')), false);
    } finally { release(); await pending?.catch(() => {}); mock?.mock.restore(); await setup.cleanup(); }
  }
});
