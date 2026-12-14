import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import os from 'node:os';
import { once } from 'node:events';
import { createReviewServer } from '../server.mjs';

const first = '直接修正しておきたい最初の文章です。';
const target = '図の説明を補足したい二番目の文章です。';
const replacement = '人が先に保存した文章を必ず保持します。';
const revised = '図の説明をCodexが補足した二番目の文章です。';
const pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';

async function fixture({ codexFile = 'main.tex' } = {}) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-revise-evidence-')));
  const project = path.join(root, 'document'); await fs.mkdir(project);
  const source = path.join(project, 'main.tex');
  await fs.writeFile(source, `${first}\n\n${target}\n`);
  const codexSource = path.join(project, codexFile);
  if (codexSource !== source) await fs.writeFile(codexSource, `${target}\n`);
  let app, base, mode = 'ok', held = null, release = null;
  const calls = [];
  const runner = async (command, args, options) => {
    const phase = command === 'fixture-codex' ? 'codex' : 'build';
    calls.push({ phase, args, input: options.input, before: await fs.readFile(source, 'utf8') });
    if (phase === 'codex') {
      if (mode === 'fail-before') return { code: 1, stdout: '', stderr: 'fixture authentication failure' };
      await fs.writeFile(codexSource, (await fs.readFile(codexSource, 'utf8')).replace(target, revised));
      if (mode === 'hold') { held = true; await new Promise(resolve => { release = resolve; }); held = false; release = null; }
      if (mode === 'fail-after') return { code: 1, stdout: '', stderr: 'fixture partial failure' };
      options.onLine?.(JSON.stringify({ type: 'item.completed', item: { type: 'agent_message', text: 'main.texの図の説明を補足しました。' } }));
    } else {
      if (mode === 'fail-build') return { code: 1, stdout: '', stderr: 'fixture compile failure' };
      const outdir = args[args.indexOf('--outdir') + 1];
      await fs.writeFile(path.join(outdir, 'main.pdf'), `%PDF-1.4\n${await fs.readFile(source, 'utf8')}`);
    }
    return { code: 0, stdout: '', stderr: '' };
  };
  const open = async () => {
    app = await createReviewServer({ appRoot: root, projectRoot: project, executables: { tectonic: 'fixture-compiler', codex: 'fixture-codex' }, runProcess: runner });
    app.server.listen(0, '127.0.0.1'); await once(app.server, 'listening');
    base = `http://127.0.0.1:${app.server.address().port}`;
  };
  await open();
  const request = async (route, body, method = 'POST') => {
    const response = await fetch(base + route, { method, headers: { 'Content-Type': 'application/json', Origin: base }, body: JSON.stringify(body), signal: AbortSignal.timeout(5000) });
    return { status: response.status, data: await response.json() };
  };
  const settled = async () => {
    for (let i = 0; i < 500; i++) {
      const state = await app.getState();
      if (state.job?.finishedAt) return state;
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error('job timed out');
  };
  const build = async () => { assert.equal((await request('/api/build', {})).status, 202); const state = await settled(); assert.equal(state.job.status, 'completed', state.job.error); return state; };
  const anchor = async (quote = target) => ({ kind: 'text', page: 1, quote, buildId: (await app.getState()).project.pdfBuildId, rects: [{ x: 0.1, y: 0.2, width: 0.4, height: 0.05 }] });
  const comment = async (options = {}) => { const result = await request('/api/comments', { anchor: await anchor(), text: '図の説明を補足してください。', ...options }); assert.equal(result.status, 201, result.data.error); return result.data.comments.at(-1); };
  const edit = async () => { const prepared = await request('/api/text-edits/prepare', { anchor: await anchor(first) }); assert.equal(prepared.data.supported, true, prepared.data.reason); const saved = await request('/api/text-edits/apply', { id: prepared.data.id, replacement }); assert.equal(saved.status, 200); return saved.data; };
  const records = async () => JSON.parse(await fs.readFile(path.join(project, '.latex-review/comments.json'), 'utf8'));
  const payload = () => { const input = calls.findLast(call => call.phase === 'codex').input; return JSON.parse(input.slice(input.indexOf('\n{') + 1)); };
  await build();
  return { project, source, calls, request, settled, build, anchor, comment, edit, records, payload, state: () => app.getState(), mode: value => { mode = value; },
    waitHeld: async () => { for (let i = 0; i < 500 && !held; i++) await new Promise(resolve => setTimeout(resolve, 5)); assert.equal(held, true); },
    release: () => release?.(), restart: async () => { await app.close(); await open(); },
    cleanup: async () => { release?.(); await app.close(); await fs.rm(root, { recursive: true, force: true }); } };
}

test('PDF更新後の2件の旧コメントを引用・画像として送り、Codex修正後だけcompileする', async () => {
  const s = await fixture();
  try {
    const text = await s.comment(), region = await s.comment({ anchor: { ...await s.anchor(''), kind: 'region' }, imageData: pixel, text: 'この画像の説明も確認してください。' });
    const before = await s.records(), rebuilt = await s.build(), count = s.calls.length;
    assert.equal(rebuilt.comments.every(comment => comment.stale && comment.canRevise), true);
    assert.equal((await s.request('/api/revise', { commentIds: [text.id, region.id] })).status, 202);
    const state = await s.settled(); assert.equal(state.job.status, 'completed', state.job.error);
    assert.deepEqual(s.calls.slice(count).map(call => call.phase), ['codex', 'build']);
    assert.equal(state.comments.every(comment => comment.status === 'review'), true);
    const payload = s.payload();
    assert.equal(payload.currentSource.displayedPDFBuildId, rebuilt.project.pdfBuildId);
    assert.deepEqual(payload.savedDirectEdits, []);
    for (let i = 0; i < 2; i++) {
      assert.equal(payload.comments[i].id, before[i].id); assert.equal(payload.comments[i].instruction, before[i].text);
      assert.equal(payload.comments[i].historical, true);
      assert.deepEqual(payload.comments[i].savedPDFSelection, before[i].anchor);
      assert.deepEqual(payload.comments[i].savedSourceCandidate, before[i].source);
      assert.equal(payload.comments[i].currentSourceCandidate, null);
    }
    assert.deepEqual(await fs.readFile(payload.comments[1].image), Buffer.from(pixel.split(',')[1], 'base64'));
    assert.ok(s.calls[count].args.includes(payload.comments[1].image));
    assert.match(s.calls[count].input, /旧PDFの記録/); assert.match(s.calls[count].input, /あなた自身はLaTeXのコンパイルやPDFの生成を実行しない/);
    assert.equal(await fs.readFile(s.source, 'utf8'), `${first}\n\n${revised}\n`);
    const after = await s.records();
    for (let i = 0; i < 2; i++) for (const field of ['id', 'text', 'anchor', 'source', 'imageFile']) assert.deepEqual(after[i][field], before[i][field]);
  } finally { await s.cleanup(); }
});

test('pending直接修正を維持して旧PDFコメントを送り、事前compileなしで最後の1回だけ更新する', async () => {
  const s = await fixture();
  try {
    const comment = await s.comment({ imageData: pixel });
    const pending = await s.edit(), count = s.calls.length;
    assert.equal(pending.comments[0].canRevise, true);
    assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202);
    const state = await s.settled(); assert.equal(state.job.status, 'completed', state.job.error);
    assert.deepEqual(s.calls.slice(count).map(call => call.phase), ['codex', 'build']);
    assert.equal(s.calls[count].before, `${replacement}\n\n${target}\n`);
    assert.equal(await fs.readFile(s.source, 'utf8'), `${replacement}\n\n${revised}\n`);
    assert.deepEqual(s.payload().savedDirectEdits, [{ file: 'main.tex', lineInDisplayedPDFSource: 1, original: first, replacement }]);
    assert.equal(s.payload().comments[0].historical, true); assert.equal(s.payload().comments[0].currentSourceCandidate, null);
    assert.equal(state.project.pdfStale, false); assert.equal(state.project.textEditReady, true); assert.equal(state.textEditPending.length, 0);
    assert.equal(state.comments[0].status, 'review'); assert.equal(state.comments[0].canRevise, true);
  } finally { await s.cleanup(); }
});

test('引用があれば欠落/壊れた画像を省略でき、画像のみで読めない場合は送信しない', async () => {
  for (const corrupt of [false, true]) {
    const s = await fixture();
    try {
      const comment = await s.comment({ imageData: pixel });
      const image = path.join(s.project, (await s.records())[0].imageFile);
      if (corrupt) await fs.writeFile(image, 'not an image'); else await fs.unlink(image);
      assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202);
      assert.equal((await s.settled()).job.status, 'completed');
      assert.equal(s.payload().comments[0].image, null); assert.equal(s.payload().comments[0].imageUnavailable, true);
      assert.equal(s.calls.find(call => call.phase === 'codex').args.includes('--image'), false);
    } finally { await s.cleanup(); }
  }
  const s = await fixture();
  try {
    const empty = await s.comment({ anchor: { ...await s.anchor(''), kind: 'region' } });
    assert.equal(empty.canRevise, false); assert.match(empty.reviseBlockedReason, /引用文と画像/);
    assert.equal((await s.request('/api/revise', { commentIds: [empty.id] })).status, 409);
    const imageOnly = await s.comment({ anchor: { ...await s.anchor(''), kind: 'region' }, imageData: pixel });
    const image = path.join(s.project, (await s.records()).find(comment => comment.id === imageOnly.id).imageFile);
    await fs.unlink(image);
    assert.equal((await s.request('/api/revise', { commentIds: [imageOnly.id] })).status, 409);
    assert.equal(s.calls.filter(call => call.phase === 'codex').length, 0);
  } finally { await s.cleanup(); }
});

test('Codexの途中失敗とcompile失敗は原稿・コメント画像を保持し旧位置対応を無効化する', async () => {
  for (const mode of ['fail-after', 'fail-build']) {
    const s = await fixture();
    try {
      const comment = await s.comment({ imageData: pixel }), before = await s.records(), pending = await s.edit();
      s.mode(mode); const count = s.calls.length;
      assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202);
      const state = await s.settled(); assert.equal(state.job.status, 'failed');
      assert.match(state.job.error, /原稿への変更は保存/);
      assert.equal(state.project.pdfBuildId, pending.project.pdfBuildId); assert.equal(state.project.pdfReviewReady, false);
      assert.equal(state.project.textEditReady, false); assert.notEqual(state.project.textEditRevision, pending.project.textEditRevision);
      assert.equal(state.comments[0].status, 'failed'); assert.equal(state.comments[0].canRevise, false);
      assert.match(state.comments[0].reviseBlockedReason, /PDFを更新/);
      assert.equal(await fs.readFile(s.source, 'utf8'), `${replacement}\n\n${revised}\n`);
      assert.equal((await s.request('/api/text-edits/undo', { id: pending.textEditUndo.id })).status, 409);
      const after = (await s.records())[0];
      for (const field of ['text', 'anchor', 'source', 'imageFile']) assert.deepEqual(after[field], before[0][field]);
      assert.deepEqual(s.calls.slice(count).map(call => call.phase), mode === 'fail-after' ? ['codex'] : ['codex', 'build']);
      await s.restart(); assert.equal((await s.state()).project.pdfReviewReady, false); assert.equal((await s.state()).comments[0].status, 'failed');
      s.mode('ok'); assert.equal((await s.build()).comments[0].canRevise, true);
    } finally { await s.cleanup(); }
  }
});

test('Codex未変更の失敗はpending/undoを維持し、中止後の変更は巻き戻さず排他を守る', async () => {
  const s = await fixture();
  try {
    const comment = await s.comment(), pending = await s.edit();
    s.mode('fail-before');
    assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202);
    let state = await s.settled();
    assert.equal(state.job.status, 'failed'); assert.equal(state.project.textEditRevision, pending.project.textEditRevision);
    assert.equal(state.project.pdfReviewReady, true); assert.equal(state.comments[0].canRevise, true);
    assert.deepEqual(state.textEditUndo, pending.textEditUndo);
    s.mode('hold'); const count = s.calls.length;
    assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202); await s.waitHeld();
    for (const [route, body] of [['/api/build', {}], ['/api/revise', { commentIds: [comment.id] }], ['/api/text-edits/undo', { id: pending.textEditUndo.id }], ['/api/project', { root: s.project }]]) assert.equal((await s.request(route, body)).status, 409);
    assert.equal((await s.request('/api/jobs/cancel', {})).status, 200);
    assert.equal((await s.request('/api/build', {})).status, 409);
    s.release(); state = await s.settled();
    assert.equal(state.job.status, 'cancelled'); assert.equal(state.comments[0].status, 'open');
    assert.equal(state.project.pdfReviewReady, false); assert.equal(state.comments[0].canRevise, false);
    assert.deepEqual(s.calls.slice(count).map(call => call.phase), ['codex']);
    assert.equal(await fs.readFile(s.source, 'utf8'), `${replacement}\n\n${revised}\n`);
  } finally { await s.cleanup(); }
});

test('別fileだけのCodex途中変更でも全体対応を無効化し、実行できないundoを表示しない', async () => {
  const s = await fixture({ codexFile: 'other.tex' });
  try {
    const comment = await s.comment(), pending = await s.edit();
    s.mode('fail-after');
    assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 202);
    let state = await s.settled();
    assert.equal(state.job.status, 'failed'); assert.equal(state.project.pdfReviewReady, false);
    assert.equal(state.textEditUndo, null);
    assert.equal(await fs.readFile(s.source, 'utf8'), `${replacement}\n\n${target}\n`, '直接修正したファイル自身は変わっていない');
    assert.equal(await fs.readFile(path.join(s.project, 'other.tex'), 'utf8'), `${revised}\n`);
    assert.deepEqual(state.textEditPending, pending.textEditPending, '過去の直接修正記録は保持');
    await s.restart(); state = await s.state();
    assert.equal(state.textEditUndo, null); assert.equal(state.project.textEditReady, false);
    assert.equal((await s.request('/api/text-edits/undo', { id: pending.textEditUndo.id })).status, 409);
  } finally { await s.cleanup(); }
});

test('送信直前の同size同mtime外部変更はSHAで拒否しCLIを起動しない', async () => {
  const s = await fixture();
  try {
    const comment = await s.comment();
    const stat = await fs.stat(s.source), original = await fs.readFile(s.source, 'utf8');
    await fs.writeFile(s.source, original.replace('最初', '外部')); await fs.utimes(s.source, stat.atime, stat.mtime);
    assert.equal((await s.request('/api/revise', { commentIds: [comment.id] })).status, 409);
    assert.equal(s.calls.filter(call => call.phase === 'codex').length, 0);
    assert.equal((await s.state()).comments[0].status, 'open');
  } finally { await s.cleanup(); }
});
