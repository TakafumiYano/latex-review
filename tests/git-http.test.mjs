import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { createReviewServer } from '../server.mjs';

const pause = milliseconds => new Promise(resolve => setTimeout(resolve, milliseconds));

async function fixture({ openProject = true } = {}) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-git-http-')));
  const project = path.join(root, 'document');
  await fs.mkdir(project);
  await fs.writeFile(path.join(project, 'main.tex'), '最初の原稿です。\n');
  await fs.writeFile(path.join(project, '図の説明.tex'), '図の説明です。\n');
  let mode = 'ok', held = null, release = null, latestPrompt = '';
  const runner = async (command, args, options) => {
    const phase = command === 'fixture-codex' ? 'revise' : 'build';
    if (phase === 'revise') latestPrompt = options.input;
    if (mode === `hold-${phase}`) {
      held = phase;
      await new Promise(resolve => { release = resolve; });
      held = null; release = null;
    }
    if (mode === 'fail-build' && phase === 'build') return { code: 1, stdout: '', stderr: 'intentional branch compile failure' };
    if (phase === 'build') {
      const outdir = args[args.indexOf('--outdir') + 1];
      await fs.mkdir(outdir, { recursive: true });
      await fs.writeFile(path.join(outdir, 'main.pdf'), `%PDF-1.4\n${await fs.readFile(path.join(project, 'main.tex'), 'utf8')}`);
    }
    return { code: 0, stdout: '', stderr: '' };
  };
  const app = await createReviewServer({
    appRoot: root, projectRoot: openProject ? project : path.join(root, 'absent'),
    executables: { tectonic: 'fixture-compiler', codex: 'fixture-codex' }, runProcess: runner
  });
  app.server.listen(0, '127.0.0.1');
  await once(app.server, 'listening');
  const base = `http://127.0.0.1:${app.server.address().port}`;
  async function request(route, body, method = body === undefined ? 'GET' : 'POST', origin = base) {
    const response = await fetch(base + route, {
      method, headers: { 'Content-Type': 'application/json', Origin: origin },
      body: body === undefined ? undefined : JSON.stringify(body)
    });
    return { status: response.status, data: await response.json() };
  }
  async function terminal() {
    for (let attempt = 0; attempt < 300; attempt++) {
      const state = await app.getState();
      if (state.job?.status !== 'running' && state.job?.finishedAt) return state;
      await pause(10);
    }
    throw new Error('Fixture job did not finish');
  }
  async function waitHeld(phase) {
    for (let attempt = 0; attempt < 300; attempt++) {
      if (held === phase) return;
      await pause(10);
    }
    throw new Error(`Fixture did not reach ${phase}`);
  }
  async function status() {
    const result = await request('/api/git');
    assert.equal(result.status, 200, JSON.stringify(result.data));
    return result.data;
  }
  async function commitAll(message) {
    const before = await status();
    const result = await request('/api/git/commit', { message, paths: before.changes.filter(change => change.selectable).map(change => change.path), snapshot: before.snapshot });
    assert.equal(result.status, 200, JSON.stringify(result.data));
    return await status();
  }
  async function init() {
    const result = await request('/api/git/init', { name: 'Git HTTP Test', email: 'git-http@example.test' });
    assert.equal(result.status, 200, JSON.stringify(result.data));
    return await commitAll('原稿の初期状態');
  }
  return {
    root, project, base, app, request, terminal, status, commitAll, init, waitHeld,
    setMode(value) { mode = value; },
    release() { release?.(); },
    prompt() { return latestPrompt; },
    async cleanup() { release?.(); await app.close(); await fs.rm(root, { recursive: true, force: true }); }
  };
}

test('Git APIは未選択プロジェクトと外部サイトからの操作を拒否する', async () => {
  const setup = await fixture({ openProject: false });
  try {
    for (const route of ['/api/git', '/api/git/diff?path=main.tex']) assert.equal((await setup.request(route)).status, 400);
    for (const route of ['/api/git/init', '/api/git/commit', '/api/git/branch', '/api/git/switch']) assert.equal((await setup.request(route, {})).status, 400);
    assert.equal((await setup.request('/api/project', { root: setup.project })).status, 200);
    assert.equal((await setup.request('/api/git/init', {}, 'POST', 'https://unrelated.example')).status, 403);
    assert.equal((await setup.status()).initialized, false);
    assert.equal((await setup.request('/api/git/init', {}, 'PATCH')).status, 404);
  } finally { await setup.cleanup(); }
});

test('Git APIで初期化・選択コミット・履歴・日本語ファイル差分を扱い、古い一覧は拒否する', async () => {
  const setup = await fixture();
  try {
    const initial = await setup.init();
    assert.equal(initial.initialized, true);
    assert.equal(initial.clean, true);
    assert.equal(initial.history[0].message, '原稿の初期状態');
    await fs.appendFile(path.join(setup.project, 'main.tex'), '本文に追加。\n');
    await fs.appendFile(path.join(setup.project, '図の説明.tex'), '図の注記に追加。\n');
    let state = await setup.status();
    const diff = await setup.request(`/api/git/diff?path=${encodeURIComponent('図の説明.tex')}`);
    assert.equal(diff.status, 200);
    assert.match(diff.data.text, /図の注記に追加/);
    assert.equal(diff.data.binary, false);
    const result = await setup.request('/api/git/commit', { message: '図の説明を補足', paths: ['図の説明.tex'], snapshot: state.snapshot });
    assert.equal(result.status, 200, JSON.stringify(result.data));
    assert.equal(result.data.project.root, setup.project, 'Gitの更新も通常のReviewStateを返す');
    state = await setup.status();
    assert.equal(state.history[0].message, '図の説明を補足');
    assert.deepEqual(state.changes.map(change => change.path), ['main.tex'], '選択していない原稿を記録しない');
    const historicalDiff = await setup.request(`/api/git/diff?commit=${state.head}`);
    assert.equal(historicalDiff.status, 200);
    assert.match(historicalDiff.data.text, /図の注記に追加/);
    assert.doesNotMatch(historicalDiff.data.text, /本文に追加/);
    const oldSnapshot = state.snapshot;
    await fs.appendFile(path.join(setup.project, 'main.tex'), '一覧の確認後に追加。\n');
    assert.equal((await setup.request('/api/git/commit', { message: '古い確認からの保存', paths: ['main.tex'], snapshot: oldSnapshot })).status, 409);
    assert.equal((await setup.request('/api/git/diff?path=../outside.tex')).status, 403);
    state = await setup.commitAll('本文を補足');
    assert.equal(state.clean, true);
    assert.equal(state.history.length, 3);
  } finally { await setup.cleanup(); }
});

test('ブランチ操作は同一内容でもPDFの対応を無効化し、履歴からの復元と失敗後もコメントを保護する', async () => {
  const setup = await fixture();
  try {
    const initial = await setup.init();
    assert.equal((await setup.request('/api/build', {})).status, 202);
    let state = await setup.terminal();
    assert.equal(state.job.status, 'completed');
    const firstBuild = state.project.pdfBuildId;
    const firstPdf = await (await fetch(setup.base + state.project.pdfUrl)).text();
    const anchor = { kind: 'text', page: 1, buildId: firstBuild, quote: '最初の原稿です。', rects: [{ x: 0.1, y: 0.2, width: 0.3, height: 0.04 }] };
    const comment = await setup.request('/api/comments', { text: '説明を詳しく', anchor });
    assert.equal(comment.status, 201);
    const commentID = comment.data.comments[0].id;

    setup.setMode('hold-build');
    const sameBytesBranch = await setup.request('/api/git/branch', { name: 'codex/編集', snapshot: (await setup.status()).snapshot });
    assert.equal(sameBytesBranch.status, 202, JSON.stringify(sameBytesBranch.data));
    await setup.waitHeld('build');
    state = await setup.app.getState();
    assert.equal(state.project.pdfBuildId, firstBuild, '更新中も前のPDFを表示できる');
    assert.equal(state.project.pdfStale, true, '原稿内容が同じでも前ブランチのPDFは再対応が必要');
    assert.equal(state.comments[0].stale, true);
    assert.equal((await setup.request('/api/anchor', { anchor })).status, 409);
    assert.equal((await setup.request('/api/comments', { text: '更新中の古い対象', anchor })).status, 409);
    setup.setMode('ok'); setup.release(); state = await setup.terminal();
    assert.notEqual(state.project.pdfBuildId, firstBuild);
    assert.equal(state.project.pdfStale, false);
    assert.equal(state.comments[0].id, commentID);
    assert.equal(state.comments[0].stale, true, '新しいPDFへ古いコメントを自動対応させない');

    await fs.appendFile(path.join(setup.project, 'main.tex'), '別ブランチの追加原稿。\n');
    await setup.commitAll('別ブランチの本文を追加');
    const restore = await setup.request('/api/git/branch', { name: 'codex/履歴から復元', from: initial.head, snapshot: (await setup.status()).snapshot });
    assert.equal(restore.status, 202, JSON.stringify(restore.data));
    state = await setup.terminal();
    assert.equal(state.job.status, 'completed');
    assert.equal(await fs.readFile(path.join(setup.project, 'main.tex'), 'utf8'), '最初の原稿です。\n');
    assert.equal(await (await fetch(setup.base + state.project.pdfUrl)).text(), firstPdf);
    assert.equal((await setup.status()).branch, 'codex/履歴から復元');

    setup.setMode('fail-build');
    const previousBuild = state.project.pdfBuildId;
    const switched = await setup.request('/api/git/switch', { branch: 'codex/編集', snapshot: (await setup.status()).snapshot });
    assert.equal(switched.status, 202, JSON.stringify(switched.data));
    state = await setup.terminal();
    assert.equal(state.job.status, 'failed');
    assert.equal(state.project.pdfBuildId, previousBuild);
    assert.equal(state.project.pdfStale, true, 'コンパイル失敗後も別ブランチの旧PDFを最新と表示しない');
    assert.equal(state.comments[0].stale, true);
    const oldAnchor = { ...anchor, buildId: previousBuild };
    assert.equal((await setup.request('/api/anchor', { anchor: oldAnchor })).status, 409);
    assert.equal((await setup.request('/api/comments', { text: 'コンパイル失敗後の古い対象', anchor: oldAnchor })).status, 409);
    assert.equal((await setup.request('/api/export/prepare', {})).status, 409);
    const reopened = await setup.request('/api/project', { root: setup.project });
    assert.equal(reopened.data.project.pdfStale, true, '再度開いても無効化を維持する');
  } finally { await setup.cleanup(); }
});

test('ビルドとCodex実行中はGit更新を排他し、Codexへ原稿変更のみを依頼する', async () => {
  const setup = await fixture();
  try {
    await setup.init();
    const current = await setup.status();
    const operations = [
      ['/api/git/init', { name: 'Changed Author', email: 'changed@example.test' }],
      ['/api/git/commit', { message: '処理中の保存', paths: ['main.tex'], snapshot: current.snapshot }],
      ['/api/git/branch', { name: 'codex/blocked', snapshot: current.snapshot }],
      ['/api/git/switch', { branch: current.branch, snapshot: current.snapshot }]
    ];
    setup.setMode('hold-build');
    assert.equal((await setup.request('/api/build', {})).status, 202);
    await setup.waitHeld('build');
    for (const [route, body] of operations) assert.equal((await setup.request(route, body)).status, 409, route);
    assert.equal((await setup.status()).branch, current.branch, '読取は処理中にも可能');
    setup.setMode('ok'); setup.release(); await setup.terminal();
    const added = await setup.request('/api/comments', { text: '説明を追加', anchor: { kind: 'document' } });
    assert.equal(added.status, 201);
    setup.setMode('hold-revise');
    assert.equal((await setup.request('/api/revise', { commentIds: [added.data.comments[0].id] })).status, 202);
    await setup.waitHeld('revise');
    for (const [route, body] of operations) assert.equal((await setup.request(route, body)).status, 409, route);
    assert.match(setup.prompt(), /Gitのコミット・ブランチ・ステージ操作はアプリが担当/);
    setup.setMode('ok'); setup.release();
    const state = await setup.terminal();
    assert.equal(state.job.status, 'completed');
    assert.equal(state.comments[0].status, 'review');
    assert.equal((await setup.status()).head, current.head, 'Codexジョブで自動コミットを作らない');
  } finally { await setup.cleanup(); }
});
