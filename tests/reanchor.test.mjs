import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { createReviewServer } from '../server.mjs';

const pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';

async function fixture() {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-reanchor-test-')));
  const project = path.join(root, 'document');
  await fs.mkdir(project);
  await fs.writeFile(path.join(project, 'main.tex'), '最初の説明です。\n編集対象の文章です。');
  await fs.writeFile(path.join(project, 'alternate.tex'), '別のメイン原稿です。');
  const runner = async (_command, args) => {
    const outdir = args[args.indexOf('--outdir') + 1];
    const stem = path.basename(args.at(-1), '.tex');
    await fs.mkdir(outdir, { recursive: true });
    await fs.writeFile(path.join(outdir, `${stem}.pdf`), '%PDF-1.4\nfixture');
    return { code: 0, stdout: '', stderr: '' };
  };
  const app = await createReviewServer({ appRoot: root, projectRoot: project, executables: { tectonic: 'fixture-compiler', codex: 'fixture-codex' }, runProcess: runner });
  app.server.listen(0, '127.0.0.1');
  await once(app.server, 'listening');
  const base = `http://127.0.0.1:${app.server.address().port}`;
  async function request(route, body, method = 'POST') {
    const response = await fetch(base + route, { method, headers: { 'Content-Type': 'application/json', Origin: base }, body: JSON.stringify(body) });
    return { status: response.status, data: await response.json() };
  }
  async function build() {
    assert.equal((await request('/api/build', {})).status, 202);
    for (let attempt = 0; attempt < 200; attempt++) {
      const state = await app.getState();
      if (state.job?.status !== 'running' && state.job?.finishedAt) { assert.equal(state.job.status, 'completed'); return state; }
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error('Fixture build timed out');
  }
  return { project, app, request, build, cleanup: async () => { await app.close(); await fs.rm(root, { recursive: true, force: true }); } };
}

test('メイン原稿またはコンパイラの変更は以前のPDFを未更新として扱う', async () => {
  const setup = await fixture();
  try {
    let state = await setup.build();
    assert.equal(state.project.pdfStale, false);
    const mainBuild = state.project.pdfBuildId;
    let response = await setup.request('/api/project', { root: setup.project, mainFile: 'alternate.tex' });
    assert.equal(response.status, 200);
    assert.equal(response.data.project.pdfBuildId, mainBuild, '以前のPDFは再コンパイルまで表示できる');
    assert.equal(response.data.project.pdfStale, true, '別のmainFileに古いPDFを対応させない');
    assert.equal(response.data.project.pdfReviewReady, false);
    state = await setup.build();
    assert.equal(state.project.mainFile, 'alternate.tex');
    assert.equal(state.project.pdfStale, false);
    response = await setup.request('/api/project', { root: setup.project, engine: 'tectonic' });
    assert.equal(response.data.project.pdfStale, true, 'autoから明示的なエンジン選択へ変えた場合も再生成を要求する');
    assert.equal(response.data.project.pdfReviewReady, false);
    state = await setup.build();
    assert.equal(state.project.pdfStale, false);
    response = await setup.request('/api/project', { root: setup.project });
    assert.equal(response.data.project.engine, 'tectonic');
    assert.equal(response.data.project.mainFile, 'alternate.tex');
    assert.equal(response.data.project.pdfStale, false, '同じ設定で開き直す場合はPDFをそのまま利用できる');
    assert.equal(response.data.project.pdfReviewReady, true);
  } finally { await setup.cleanup(); }
});

test('古いコメントの位置を最新PDF上で選び直すと同じIDで保存され画像と原稿候補も更新する', async () => {
  const setup = await fixture();
  try {
    let state = await setup.build();
    const anchor = { kind: 'text', page: 1, buildId: state.project.pdfBuildId, quote: '編集対象の文章です。', rects: [{ x: 0.1, y: 0.2, width: 0.4, height: 0.04 }] };
    let response = await setup.request('/api/comments', { text: '説明を詳しく', anchor, imageData: pixel });
    assert.equal(response.status, 201);
    const id = response.data.comments[0].id;
    const storeFile = path.join(setup.project, '.latex-review/comments.json');
    const persisted = async () => JSON.parse(await fs.readFile(storeFile, 'utf8'))[0];
    const previousImage = (await persisted()).imageFile;
    await fs.writeFile(path.join(setup.project, 'main.tex'), '新しい前置き。\n最初の説明です。\n編集対象の文章です。');
    state = await setup.build();
    assert.equal(state.comments[0].stale, true);
    response = await setup.request(`/api/comments/${id}`, { anchor }, 'PATCH');
    assert.equal(response.status, 409, '旧buildIdへの選び直しを受け付けない');
    assert.equal((await persisted()).imageFile, previousImage, '拒否された更新で保存内容を変えない');
    const currentAnchor = { ...anchor, kind: 'region', buildId: state.project.pdfBuildId, rects: [{ x: 0.1, y: 0.3, width: 0.4, height: 0.04 }] };
    response = await setup.request(`/api/comments/${id}`, { anchor: currentAnchor, imageData: pixel }, 'PATCH');
    assert.equal(response.status, 200);
    const updated = response.data.comments[0];
    assert.equal(updated.id, id);
    assert.equal(updated.text, '説明を詳しく');
    assert.equal(updated.anchor.kind, 'region', '以前の本文コメントを範囲指定へ移行できる');
    assert.equal(updated.anchor.quote, anchor.quote, '範囲内の引用を原稿照合と再表示に保持する');
    assert.equal(updated.status, 'open');
    assert.equal(updated.stale, false);
    assert.equal(updated.source.file, 'main.tex');
    assert.equal(updated.source.line, 3);
    assert.equal(updated.hasImage, true);
    const currentImage = (await persisted()).imageFile;
    assert.notEqual(currentImage, previousImage);
    await assert.rejects(fs.access(path.join(setup.project, previousImage)), { code: 'ENOENT' });
    await fs.access(path.join(setup.project, currentImage));
    response = await setup.request(`/api/comments/${id}`, { text: '初学者向けに詳しく' }, 'PATCH');
    assert.equal(response.status, 200);
    assert.equal((await persisted()).imageFile, currentImage, '文章だけの編集では画像を維持する');
    response = await setup.request(`/api/comments/${id}`, { anchor: currentAnchor }, 'PATCH');
    assert.equal(response.status, 200);
    assert.equal(response.data.comments[0].hasImage, false, '新しい対象に古い切り抜きを流用しない');
    await assert.rejects(fs.access(path.join(setup.project, currentImage)), { code: 'ENOENT' });
    await fs.appendFile(path.join(setup.project, 'main.tex'), '\n未コンパイルの変更。');
    response = await setup.request(`/api/comments/${id}`, { anchor: currentAnchor }, 'PATCH');
    assert.equal(response.status, 409, '原稿だけ変わってPDFが古くなった場合も再対応を拒否する');
  } finally { await setup.cleanup(); }
});
