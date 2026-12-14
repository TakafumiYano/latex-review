import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import syncFS from 'node:fs';
import { syncBuiltinESMExports } from 'node:module';
import path from 'node:path';
import os from 'node:os';
import { once } from 'node:events';
import { createHash, randomUUID } from 'node:crypto';
import { createReviewServer } from '../server.mjs';

const ordinary = '直接修正する対象の文章です。';
async function fixture(files = { 'main.tex': ordinary }) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'text-edits-')));
  const project = path.join(root, 'document');
  await fs.mkdir(project);
  for (const [name, content] of Object.entries(files)) {
    await fs.mkdir(path.dirname(path.join(project, name)), { recursive: true });
    await fs.writeFile(path.join(project, name), content);
  }
  let app, base, fail = false, gate = null, started = null, compilations = 0;
  const runner = async (command, args) => {
    compilations++;
    assert.equal(command, 'fixture-compiler', '直接修正はCodexを起動しない');
    started?.();
    if (gate) await gate;
    if (fail) return { code: 1, stdout: 'SOURCE TEXT MUST NOT ENTER LOG', stderr: 'fixture error' };
    const outdir = args[args.indexOf('--outdir') + 1];
    await fs.writeFile(path.join(outdir, 'main.pdf'), '%PDF-1.4 fixture');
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
    for (let attempt = 0; attempt < 500; attempt++) {
      const state = await app.getState();
      if (!state.job || state.job.finishedAt) return state;
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error('build timed out');
  };
  const build = async () => { assert.equal((await request('/api/build', {})).status, 202); const state = await settled(); assert.equal(state.job.status, 'completed', state.job.error); return state; };
  const anchor = async (quote = ordinary) => ({ kind: 'text', quote, page: 1, buildId: (await app.getState()).project.pdfBuildId, rects: [{ x: 0.1, y: 0.1, width: 0.4, height: 0.04 }] });
  const prepare = async (quote = ordinary) => request('/api/text-edits/prepare', { anchor: await anchor(quote) });
  const mappedAnchor = async ({ file = 'main.tex', line = 1, quote = ordinary, before = '', after = '' }) => {
    const saved = JSON.parse(await fs.readFile(path.join(project, '.latex-review/project.json'), 'utf8'));
    const sp = value => Math.round(value * 65781.76);
    await fs.writeFile(path.join(project, saved.build.directory, 'main.synctex'), `SyncTeX Version:1\nInput:1:${path.join(project, file)}\nMagnification:1000\nUnit:1\nX Offset:0\nY Offset:0\nContent:\n{1\nx1,${line}:${sp(180)},${sp(96)}\n}1\nPostamble:\nCount:4\nPost scriptum:\n`);
    return { ...await anchor(quote), pageWidth: 600, pageHeight: 800, before, after };
  };
  const auxiliary = async content => {
    const saved = JSON.parse(await fs.readFile(path.join(project, '.latex-review/project.json'), 'utf8'));
    await fs.writeFile(path.join(project, saved.build.directory, 'main.aux'), content);
  };
  const sessionFile = async () => path.join(project, '.latex-review/text-edits', `${(await app.getState()).project.pdfBuildId}.json`);
  await build();
  return { root, project, request, settled, build, anchor, prepare, mappedAnchor, auxiliary, sessionFile, compilations: () => compilations, state: () => app.getState(),
    fail: value => { fail = value; },
    hold: () => { let release; const entered = new Promise(resolve => { started = resolve; }); gate = new Promise(resolve => { release = () => { gate = null; started = null; resolve(); }; }); return { entered, release }; },
    restart: async () => { await app.close(); await open(); },
    cleanup: async () => { await app.close(); await fs.rm(root, { recursive: true, force: true }); }
  };
}

test('分割原稿の正確なbyte範囲を更新し、restart後にも一度だけ取り消せる', async () => {
  const original = '\ufeff前😀の文章。\r\n直接修正する\r\n対象の文章です。\r\n後の文章。\r\n';
  const s = await fixture({ 'main.tex': '\\input{chapters/body}', 'chapters/body.tex': original });
  try {
    const prepared = await s.prepare();
    assert.equal(prepared.status, 200); assert.equal(prepared.data.supported, true, prepared.data.reason);
    assert.equal(prepared.data.file, 'chapters/body.tex'); assert.equal(prepared.data.line, 2);
    const id = prepared.data.id, replacement = '対象😀の文章を修正しました。';
    assert.equal((await s.request('/api/text-edits/apply', { id, replacement })).status, 200);
    const state = await s.settled(); assert.equal(state.job, null); assert.equal(state.project.pdfStale, true); assert.equal(state.project.textEditReady, true);
    assert.deepEqual(state.textEditUndo, { id, file: 'chapters/body.tex' });
    assert.equal(await fs.readFile(path.join(s.project, 'chapters/body.tex'), 'utf8'), original.replace('直接修正する\r\n対象の文章です。', replacement));
    await s.restart(); assert.equal((await s.state()).textEditUndo.id, id);
    assert.equal((await s.request('/api/text-edits/undo', { id })).status, 200);
    assert.equal((await s.settled()).textEditUndo, null);
    assert.deepEqual(await fs.readFile(path.join(s.project, 'chapters/body.tex')), Buffer.from(original));
    assert.equal((await s.request('/api/text-edits/undo', { id })).status, 409);
  } finally { await s.cleanup(); }
});

test('特殊文字を文字として保存して再編集でき、空白のみや同一文を拒否する', async () => {
  const s = await fixture();
  try {
    const prepared = (await s.prepare()).data, id = prepared.id;
    for (const replacement of ['', ' \n\t', ordinary]) assert.equal((await s.request('/api/text-edits/apply', { id, replacement })).status, 400);
    const symbols = '特殊文字 % & _ $ # { } \\ ^ ~ と $& を表示します。';
    assert.equal((await s.request('/api/text-edits/apply', { id, replacement: symbols })).status, 200); await s.settled();
    const again = (await s.prepare()).data; assert.equal(again.supported, true, again.reason); assert.equal(again.original, symbols);
    assert.equal((await s.request('/api/text-edits/apply', { id: again.id, replacement: 'もう一度、普通の文章に修正しました。' })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), 'もう一度、普通の文章に修正しました。');
    assert.equal((await s.request('/api/text-edits/undo', { id })).status, 409, '古い取り消しは適用しない');
  } finally { await s.cleanup(); }
});

test('数式/定義内と同じ語句、複数ファイルの重複、短い選択は自動修正しない', async () => {
  for (const files of [
    { 'main.tex': `$${ordinary}$\n\n${ordinary}` },
    { 'main.tex': `\\newcommand{\\duplicate}{${ordinary}}\n\n${ordinary}` },
    { 'main.tex': ordinary, 'part.tex': ordinary },
    { 'main.tex': '\\ensuremath{対象の数式です}' },
  ]) {
    const s = await fixture(files);
    try { const result = await s.prepare(files['main.tex'].includes('ensuremath') ? '対象の数式です' : ordinary); assert.equal(result.status, 200); assert.equal(result.data.supported, false); }
    finally { await s.cleanup(); }
  }
  const s = await fixture();
  try { assert.equal((await s.prepare('対象')).data.supported, false); }
  finally { await s.cleanup(); }
});

test('再定義された文字装飾と、SyncTeXなしの数式展開を本文へ誤誘導しない', async () => {
  const redefined = await fixture({ 'main.tex': '\\renewcommand{\\textbf}[1]{$#1$}\n\\begin{document}\n\\textbf{対象です。}\n\\end{document}' });
  try { assert.equal((await redefined.prepare('対象です。')).data.supported, false); }
  finally { await redefined.cleanup(); }
  const math = await fixture({ 'main.tex': '$\\alpha\\beta\\gamma$\n\nαβγ' });
  try { const result = (await math.prepare('αβγ')).data; assert.equal(result.supported, false); assert.match(result.reason, /SyncTeX/); }
  finally { await math.cleanup(); }
  const style = await fixture({ 'main.tex': '\\textbf{対象です。}', 'custom.sty': '\\renewcommand{\\textbf}[1]{$#1$}' });
  try { assert.equal((await style.prepare('対象です。')).data.supported, false); }
  finally { await style.cleanup(); }
  for (const source of ['\\RenewDocumentCommand{\\textbf}{m}{$#1$}\n\\textbf{対象です。}', '\\renewenvironment{quote}{$}{$}\n\\begin{quote}\n対象です。\n\\end{quote}']) {
    const setup = await fixture({ 'main.tex': source });
    try { assert.equal((await setup.prepare('対象です。')).data.supported, false); }
    finally { await setup.cleanup(); }
  }
});

test('更新前のPDFとprepare後の同サイズ同mtime編集を拒否する', async () => {
  const s = await fixture();
  try {
    const prepared = (await s.prepare()).data;
    const full = path.join(s.project, 'main.tex'), stat = await fs.stat(full);
    const replacement = ordinary.replace('直接', '間接');
    await fs.writeFile(full, replacement); await fs.utimes(full, stat.atime, stat.mtime);
    assert.equal((await s.prepare()).status, 409);
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '変更してはいけない文章。' })).status, 409);
    assert.equal(await fs.readFile(full, 'utf8'), replacement);
    await s.build();
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '変更してはいけない文章。' })).status, 409);
  } finally { await s.cleanup(); }
});

test('PDF作成後に図表が同byte長で変わっても内容SHAで拒否する', async () => {
  const s = await fixture({ 'main.tex': ordinary, 'figure.png': Buffer.from([1, 2, 3]) });
  try {
    const full = path.join(s.project, 'figure.png'), stat = await fs.stat(full);
    await fs.writeFile(full, Buffer.from([3, 2, 1])); await fs.utimes(full, stat.atime, stat.mtime);
    assert.equal((await s.prepare()).status, 409);
  } finally { await s.cleanup(); }
});

test('保存後コンパイルが失敗しても原稿/undoを保持し、旧PDFをstale表示する', async () => {
  const s = await fixture();
  try {
    const old = await s.state(), prepared = (await s.prepare()).data;
    s.fail(true);
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '保存された修正後の文章です。' })).status, 200);
    assert.equal((await s.request('/api/build', {})).status, 202);
    const failed = await s.settled();
    assert.equal(failed.job.status, 'failed'); assert.match(failed.job.error, /原稿は保存/);
    assert.doesNotMatch(JSON.stringify(failed.job), /SOURCE TEXT/);
    assert.equal(failed.project.pdfBuildId, old.project.pdfBuildId); assert.equal(failed.project.pdfStale, true);
    assert.equal(failed.textEditUndo.id, prepared.id); assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), '保存された修正後の文章です。');
    s.fail(false);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 200); assert.equal((await s.settled()).project.pdfStale, false);
  } finally { await s.cleanup(); }
});

test('外部編集後のundoとsymlinkへの原稿置換を拒否する', async () => {
  const s = await fixture();
  try {
    const prepared = (await s.prepare()).data;
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '保存した新しい文章です。' })).status, 200); await s.settled();
    await fs.writeFile(path.join(s.project, 'main.tex'), '外部エディタで変更された文章です。');
    assert.equal((await s.state()).textEditUndo, null);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 409);
    await fs.writeFile(path.join(s.project, 'main.tex'), ordinary); await s.build();
    const next = (await s.prepare()).data;
    await fs.rename(path.join(s.project, 'main.tex'), path.join(s.project, 'real.tex'));
    await fs.symlink('real.tex', path.join(s.project, 'main.tex'));
    assert.equal((await s.request('/api/text-edits/apply', { id: next.id, replacement: '置換してはいけない文章です。' })).status, 409);
    assert.equal(await fs.readFile(path.join(s.project, 'real.tex'), 'utf8'), ordinary);
  } finally { await s.cleanup(); }
});

test('古いprepareを別プロジェクトへ適用できず、build中は編集もundoも排他する', async () => {
  const s = await fixture();
  const hold = s.hold();
  try {
    const old = (await s.prepare()).data;
    const building = s.request('/api/build', {}); await hold.entered; assert.equal((await building).status, 202);
    assert.equal((await s.prepare()).status, 409);
    assert.equal((await s.request('/api/text-edits/apply', { id: old.id, replacement: '別の文章に更新します。' })).status, 409);
    assert.equal((await s.request('/api/text-edits/undo', { id: old.id })).status, 409);
    hold.release(); await s.settled();
    const prepared = (await s.prepare()).data;
    const other = path.join(s.root, 'other'); await fs.mkdir(other); await fs.writeFile(path.join(other, 'main.tex'), ordinary);
    assert.equal((await s.request('/api/project', { root: other })).status, 200);
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '別の文章に更新します。' })).status, 409);
    assert.equal(await fs.readFile(path.join(other, 'main.tex'), 'utf8'), ordinary);
  } finally { hold.release(); await s.cleanup(); }
});

test('不正UTF-8原稿とundo情報保存の失敗では原稿を変更しない', async () => {
  const invalid = Buffer.concat([Buffer.from(ordinary), Buffer.from([0xc0, 0xaf])]);
  const invalidSetup = await fixture({ 'main.tex': invalid });
  try { const result = await invalidSetup.prepare(); assert.equal(result.data.supported, false); assert.deepEqual(await fs.readFile(path.join(invalidSetup.project, 'main.tex')), invalid); }
  finally { await invalidSetup.cleanup(); }
  const s = await fixture();
  try {
    const prepared = (await s.prepare()).data;
    const store = await s.sessionFile(); await fs.unlink(store); await fs.mkdir(store);
    assert.ok((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '変更しないでください。' })).status >= 400);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), ordinary);
  } finally { await s.cleanup(); }
});

test('保存の待機中は別mutationを拒否し、外部編集が入るとCASで拒否する', async t => {
  const s = await fixture();
  let release, entered, held = false;
  const started = new Promise(resolve => { entered = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  const originalOpen = fs.open;
  const mock = t.mock.method(fs, 'open', async function (file, ...args) {
    if (!held && String(file).includes('/text-edits/') && String(file).endsWith('.tmp')) { held = true; entered(); await gate; }
    return originalOpen.call(this, file, ...args);
  });
  let pending;
  try {
    const prepared = (await s.prepare()).data;
    pending = s.request('/api/text-edits/apply', { id: prepared.id, replacement: '保存を待機している文章です。' });
    await started;
    assert.equal((await s.request('/api/build', {})).status, 409);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 409);
    await fs.writeFile(path.join(s.project, 'main.tex'), '外部変更を残してください。');
    release(); assert.equal((await pending).status, 409);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), '外部変更を残してください。');
  } finally { release(); await pending?.catch(() => {}); mock.mock.restore(); await s.cleanup(); }
});

test('prepare cacheは16件に制限し、古いIDを拒否する', async () => {
  const s = await fixture();
  try {
    const first = (await s.prepare()).data;
    for (let i = 0; i < 16; i++) assert.equal((await s.prepare()).data.supported, true);
    assert.equal((await s.request('/api/text-edits/apply', { id: first.id, replacement: '古いIDの編集です。' })).status, 409);
  } finally { await s.cleanup(); }
});

test('次の編集の原稿保存前に停止した記録から、直前に成功したundoを復元する', async () => {
  const s = await fixture();
  try {
    const first = (await s.prepare()).data;
    const saved = '保存に成功した文章です。';
    assert.equal((await s.request('/api/text-edits/apply', { id: first.id, replacement: saved })).status, 200); await s.settled();
    const store = await s.sessionFile();
    const previous = JSON.parse(await fs.readFile(store, 'utf8'));
    const hash = value => createHash('sha256').update(value).digest('hex');
    // Simulate termination after durable recovery staging, before source rename.
    await fs.writeFile(store, JSON.stringify({ ...previous, transaction: { file: 'main.tex', beforeHash: hash(saved), afterHash: hash('まだ保存されていない文章です。'), nextState: { ...previous.state, revision: randomUUID(), undo: null } } }));
    await s.restart(); assert.equal((await s.state()).textEditUndo.id, first.id);
    assert.equal((await s.request('/api/text-edits/undo', { id: first.id })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), ordinary);
  } finally { await s.cleanup(); }
});

test('コンパイル中の同サイズ同mtime変更は新PDFを採用しない', async () => {
  const s = await fixture(), hold = s.hold();
  try {
    const before = await s.state();
    const pending = s.request('/api/build', {}); await hold.entered; await pending;
    const full = path.join(s.project, 'main.tex'), stat = await fs.stat(full);
    await fs.writeFile(full, ordinary.replace('直接', '間接')); await fs.utimes(full, stat.atime, stat.mtime);
    hold.release(); const after = await s.settled();
    assert.equal(after.job.status, 'failed'); assert.equal(after.project.pdfBuildId, before.project.pdfBuildId);
  } finally { hold.release(); await s.cleanup(); }
});

test('prepareの最後の内容SHA読み取り中にprojectが変わっても古い候補を返さない', async t => {
  const s = await fixture();
  let count = 0, entered, release, pending;
  const started = new Promise(resolve => { entered = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  const original = syncFS.createReadStream;
  const mock = t.mock.method(syncFS, 'createReadStream', function (file, options) {
    const stream = original.call(this, file, options);
    if (file === path.join(s.project, 'main.tex') && ++count === 2) return (async function* () { entered(); await gate; yield* stream; })();
    return stream;
  });
  syncBuiltinESMExports();
  try {
    pending = s.prepare(); await started;
    const other = path.join(s.root, 'other'); await fs.mkdir(other); await fs.writeFile(path.join(other, 'main.tex'), '別のプロジェクトです。');
    assert.equal((await s.request('/api/project', { root: other })).status, 200);
    release(); const result = await pending;
    assert.equal(result.status, 409); assert.equal(result.data.supported, undefined);
  } finally { release(); await pending?.catch(() => {}); mock.mock.restore(); syncBuiltinESMExports(); await s.cleanup(); }
});

test('直接修正の準備状態は旧PDF更新後にtrue、原稿変更・更新失敗・未生成でfalseになる', async () => {
  const s = await fixture();
  try {
    assert.equal((await s.state()).project.textEditReady, true);
    const metadata = path.join(s.project, '.latex-review/project.json');
    const legacy = JSON.parse(await fs.readFile(metadata, 'utf8'));
    delete legacy.build.contentFingerprint;
    await fs.writeFile(metadata, JSON.stringify(legacy));
    await s.restart();
    const old = await s.state();
    assert.equal(old.project.pdfStale, false, '既存PDFは表示を維持する');
    assert.equal(old.project.pdfReviewReady, true, '旧metadataのPDFもコメントには利用できる');
    assert.equal(old.project.pdfBuildId, legacy.build.id);
    assert.equal(old.project.textEditReady, false, '旧metadataには直接修正用の証跡がない');
    assert.equal((await s.prepare()).data.supported, false, 'prepareの既存ガードも維持する');
    assert.equal((await s.build()).project.textEditReady, true);
    await fs.appendFile(path.join(s.project, 'main.tex'), '\n外部エディタで追加した文章です。');
    assert.equal((await s.state()).project.textEditReady, false);
    assert.equal((await s.state()).project.pdfReviewReady, false);
    s.fail(true);
    assert.equal((await s.request('/api/build', {})).status, 202);
    const failed = await s.settled();
    assert.equal(failed.job.status, 'failed'); assert.equal(failed.project.textEditReady, false);
    assert.equal(failed.project.pdfReviewReady, false);
    s.fail(false);
    assert.equal((await s.build()).project.textEditReady, true);
    const unbuilt = JSON.parse(await fs.readFile(metadata, 'utf8'));
    unbuilt.build = null;
    await fs.writeFile(metadata, JSON.stringify(unbuilt));
    await s.restart();
    const state = await s.state();
    assert.equal(state.project.pdfUrl, null); assert.equal(state.project.textEditReady, false);
    assert.equal(state.project.pdfReviewReady, false);
  } finally { await s.cleanup(); }
});

test('準備状態のポーリングは全入力の内容SHAを再計算しない', async t => {
  const s = await fixture({ 'main.tex': ordinary, 'figure.png': Buffer.from([1, 2, 3]) });
  const mock = t.mock.method(syncFS, 'createReadStream', () => { throw new Error('state polling must not hash project inputs'); });
  syncBuiltinESMExports();
  try {
    for (let i = 0; i < 3; i++) assert.equal((await s.state()).project.textEditReady, true);
    assert.equal(mock.mock.callCount(), 0);
  } finally { mock.mock.restore(); syncBuiltinESMExports(); await s.cleanup(); }
});

test('見出しと本文の重複語をSyncTeXで区別し、選んだ本文の出現だけを変更する', async () => {
  const original = '\\section{逆問題とは}\n逆問題とは、観測データから原因を推定する問題です。';
  const s = await fixture({ 'main.tex': original });
  try {
    let anchor = await s.mappedAnchor({ line: 1, quote: '逆問題とは', after: '逆問題とは、観測データから原因を推定する問題です。' });
    const heading = (await s.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(heading.supported, true, heading.reason); assert.equal(heading.line, 1);
    anchor = await s.mappedAnchor({ line: 2, quote: '逆問題とは', before: '1 逆問題とは\n', after: '、観測データから原因を推定する問題です。' });
    const body = (await s.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(body.supported, true, body.reason); assert.equal(body.line, 2);
    assert.equal((await s.request('/api/text-edits/apply', { id: body.id, replacement: 'この逆問題は' })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), original.replace('\n逆問題とは', '\nこの逆問題は'));
  } finally { await s.cleanup(); }
});

test('1字と2字を正確な前後文脈で編集し、同じ段落の2回目だけを区別する', async () => {
  const original = '最初の観測では、磁場から脳を調べます。次の観測では、雨量を測定します。';
  const s = await fixture({ 'main.tex': original });
  try {
    for (const quote of ['脳', '磁場']) {
      const index = original.indexOf(quote);
      const anchor = await s.mappedAnchor({ quote, before: original.slice(0, index), after: original.slice(index + quote.length) });
      const prepared = (await s.request('/api/text-edits/prepare', { anchor })).data;
      assert.equal(prepared.supported, true, `${quote}: ${prepared.reason}`);
    }
    const quote = '観測', index = original.lastIndexOf(quote);
    const anchor = await s.mappedAnchor({ quote, before: original.slice(0, index), after: original.slice(index + quote.length) });
    const prepared = (await s.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(prepared.supported, true, prepared.reason);
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '測定' })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), original.slice(0, index) + '測定' + original.slice(index + quote.length));
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), original);
  } finally { await s.cleanup(); }
});

test('inline数式の後ろの普通の文章は変更でき、数式本体や混合選択は拒否する', async () => {
  const original = 'ここで $\\lambda$ は正則化の強さを調整する係数です。\n次の文章です。';
  const s = await fixture({ 'main.tex': original });
  try {
    const quote = 'は正則化の強さを調整する係数です。';
    const anchor = await s.mappedAnchor({ quote, before: 'ここで λ ', after: '次の文章です。' });
    const prepared = (await s.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(prepared.supported, true, prepared.reason);
    for (const quote of ['λ', 'λ は正則化', 'ここで λ は正則化']) {
      const math = await s.mappedAnchor({ quote });
      assert.equal((await s.request('/api/text-edits/prepare', { anchor: math })).data.supported, false);
    }
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: 'は調整用の係数です。' })).status, 200); await s.settled();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), original.replace(quote, 'は調整用の係数です。'));
  } finally { await s.cleanup(); }
});

test('選択位置が数式・マクロ・コマンド跨ぎなら同じ表示語の本文へ逃がさない', async () => {
  const cases = [
    ['$abcxyz$\n\nabcxyz', 'abcxyz'],
    ['$\\alpha\\beta\\gamma$\n\nαβγ', 'αβγ'],
    ['$\\alpha\\beta\\gamma$ αβγ', 'αβγ'],
    ['\\custom{abcxyz}\n\nabcxyz', 'abcxyz'],
    ['aaa \\textbf{bbb} ccc\n\naaa bbb ccc', 'aaa bbb ccc'],
    ['たとえば計算 $x^2$ を示します。たとえば計算 x2 を示します。', 'x2'],
    ['たとえば計算 $x_2$ を示します。たとえば計算 x2 を示します。', 'x2'],
  ];
  for (const [source, quote] of cases) {
    const s = await fixture({ 'main.tex': source });
    try {
      const anchor = await s.mappedAnchor({ line: 1, quote, before: 'たとえば計算 ', after: ' を示します。たとえば計算 x2 を示します。' });
      const result = (await s.request('/api/text-edits/prepare', { anchor })).data;
      assert.equal(result.supported, false, source);
    } finally { await s.cleanup(); }
  }
});

test('同じ段落の前後文脈まで同一なら位置を推測せず、Latin語間の空白も保持する', async () => {
  const repeated = `${'前'.repeat(130)}観測${'後'.repeat(130)}`;
  const s = await fixture({ 'main.tex': repeated + repeated });
  try {
    const anchor = await s.mappedAnchor({ quote: '観測', before: '前'.repeat(100), after: '後'.repeat(100) });
    assert.equal((await s.request('/api/text-edits/prepare', { anchor })).data.supported, false);
  } finally { await s.cleanup(); }
  const source = 'the a b観測の結果です。the ab観測の結果です。';
  const latin = await fixture({ 'main.tex': source });
  try {
    const index = source.lastIndexOf('観測');
    const anchor = await latin.mappedAnchor({ quote: '観測', before: source.slice(0, index), after: source.slice(index + 2) });
    const prepared = (await latin.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(prepared.supported, true, prepared.reason);
  } finally { await latin.cleanup(); }
});

test('標準装飾付きtitleをstandalone maketitleへ対応させ、再定義や同居出力は拒否する', async () => {
  const original = '\\title{\\color{ink}観測から原因を考える\\\\[6pt]\\large 説明文書}\n\\author{}\n\\date{}\n\\begin{document}\n\\maketitle\n\\thispagestyle{plain}\n\\end{document}';
  const s = await fixture({ 'main.tex': original });
  try {
    const anchor = await s.mappedAnchor({ line: 6, quote: '観測から原因を考える', after: '\n説明文書\n本文' });
    const result = (await s.request('/api/text-edits/prepare', { anchor })).data;
    assert.equal(result.supported, true, result.reason); assert.equal(result.line, 1);
  } finally { await s.cleanup(); }
  for (const [source, line] of [
    ['\\title{abcxyz}\n\\date{}\n\\maketitle $abcxyz$', 3],
    ['\\title{abcxyz}\n\\date{}\n\\maketitle\\custom{abcxyz}', 3],
    ['\\title{abcxyz}\n\\date{}\n\\maketitle\n\\thispagestyle{plain} $abcxyz$', 4],
    ['\\title{abcxyz}\n\\author{abcxyz}\n\\date{}\n\\maketitle', 4],
    ['\\title{abcxyz}\n\\date{abcxyz}\n\\maketitle', 3],
    ['\\title{abcxyz}\n\\author{\\custom}\n\\date{}\n\\maketitle', 4],
    ['\\title{2026}\n\\maketitle', 2],
    ['\\renewcommand{\\@maketitle}{abcxyz}\n\\title{abcxyz}\n\\date{}\n\\maketitle', 4],
    ['\\renewcommand{\\color}[1]{$}\n\\title{\\color{ink}abcxyz}\n\\date{}\n\\maketitle', 4],
  ]) {
    const setup = await fixture({ 'main.tex': source });
    try {
      const anchor = await setup.mappedAnchor({ line, quote: source.includes('2026') ? '2026' : 'abcxyz', before: '著者欄', after: '本文' });
      assert.equal((await setup.request('/api/text-edits/prepare', { anchor })).data.supported, false, source);
    } finally { await setup.cleanup(); }
  }
});

test('数値auxを確認した標準引用のある行で本文を修正でき、引用番号は本文へ逃がさない', async () => {
  const prose = '測定できる角度を狭めると、画像の境界は向きによって観測されやすさが変わります。';
  const source = `${prose}次の説明が続きます。\\cite{ref}`;
  const s = await fixture({ 'main.tex': source });
  try {
    await s.auxiliary('\\bibcite{ref}{11}\n');
    const anchor = await s.mappedAnchor({ quote: prose, after: '次の説明が続きます。[11]' });
    assert.equal((await s.request('/api/text-edits/prepare', { anchor })).data.supported, true);
  } finally { await s.cleanup(); }
  for (const [source, aux, quote, line] of [
    ['前の説明です。\\cite{ref}を示します。前の説明です。11を示します。', '\\bibcite{ref}{11}\n', '11', 1],
    ['\\renewcommand{\\@cite}[2]{abcxyz}\n前の説明です。\\cite{ref}を示します。前の説明です。abcxyzを示します。', '\\bibcite{ref}{11}\n', 'abcxyz', 2],
    ['前の説明です。\\cite{ref}を示します。前の説明です。abcxyzを示します。', '\\bibcite{ref}{11}\n\\bibcite{ref}{abcxyz}\n', 'abcxyz', 1],
    [`${prose}\\cite{ref}`, '\\bibcite{ref}{{11}{2020}{Author}}\n', prose, 1],
    [`${prose}\\cite[補足]{ref}`, '\\bibcite{ref}{11}\n', prose, 1],
  ]) {
    const setup = await fixture({ 'main.tex': source });
    try {
      await setup.auxiliary(aux);
      const anchor = await setup.mappedAnchor({ line, quote, before: '前の説明です。', after: `を示します。前の説明です。${quote}を示します。` });
      assert.equal((await setup.request('/api/text-edits/prepare', { anchor })).data.supported, false, source);
    } finally { await setup.cleanup(); }
  }
});

test('同じPDFから複数ファイルを連続即保存し、元範囲の再編集・undo・restart後も対応を維持する', async () => {
  const first = '最初の文章です。', second = '二番目の説明です。', third = '別のファイルの文章です。';
  const main = `${first}\n${second}\n\\input{part}`;
  const s = await fixture({ 'main.tex': main, 'part.tex': third });
  try {
    const initial = await s.state(), originalPDF = initial.project.pdfBuildId;
    const p1 = (await s.prepare(first)).data, oldP2 = (await s.prepare(second)).data;
    const replacement = '長く修正した😀文章に50%の説明を加えます。';
    let response = await s.request('/api/text-edits/apply', { id: p1.id, replacement });
    assert.equal(response.status, 200); assert.equal(response.data.project.pdfBuildId, originalPDF);
    assert.equal(response.data.project.pdfStale, true); assert.equal(response.data.project.textEditReady, true);
    assert.notEqual(response.data.project.textEditRevision, initial.project.textEditRevision);
    assert.equal(response.data.job, null); assert.equal(s.compilations(), 1);
    assert.equal((await s.request('/api/text-edits/apply', { id: oldP2.id, replacement: '古い入力です。' })).status, 409);
    const p2 = (await s.prepare(second)).data;
    assert.equal((await s.request('/api/text-edits/apply', { id: p2.id, replacement: '二番目も編集しました。' })).status, 200);
    const p3 = (await s.prepare(third)).data;
    assert.equal((await s.request('/api/text-edits/apply', { id: p3.id, replacement: '分割原稿も編集しました。' })).status, 200);
    assert.equal((await s.prepare('最初の文章')).data.supported, false, '元範囲との部分重複は拒否する');
    const again = (await s.prepare(first)).data;
    assert.equal(again.original, replacement, '旧PDFの同じ箇所で現在の本文を返す');
    assert.equal((await s.request('/api/text-edits/apply', { id: again.id, replacement: 'さらに書き直した文章です。' })).status, 200);
    assert.equal((await s.state()).textEditPending.find(item => item.original === first).id, p1.id, '一覧IDは再編集後も安定');
    assert.equal((await s.request('/api/text-edits/undo', { id: again.id })).status, 200);
    const saved = await s.state();
    assert.equal(saved.textEditPending.length, 3); assert.equal(saved.project.pdfBuildId, originalPDF); assert.equal(s.compilations(), 1);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), main.replace(first, replacement.replace('%', '\\%')).replace(second, '二番目も編集しました。'));
    assert.equal(await fs.readFile(path.join(s.project, 'part.tex'), 'utf8'), '分割原稿も編集しました。');
    await s.restart();
    const reopened = await s.state(); assert.equal(reopened.textEditPending.length, 3); assert.equal(reopened.project.textEditReady, true);
    assert.equal((await s.request('/api/text-edits/prepare', { pendingId: p1.id })).data.original, replacement);
    assert.equal(s.compilations(), 1);
    const built = await s.build(); assert.equal(s.compilations(), 2); assert.equal(built.textEditPending.length, 0); assert.equal(built.project.pdfStale, false); assert.notEqual(built.project.pdfBuildId, originalPDF);
  } finally { await s.cleanup(); }
});

test('手動build後のundoも即保存し、新baselineの逆patchをpending一覧から再編集できる', async () => {
  const s = await fixture();
  try {
    const originalBuild = (await s.state()).project.pdfBuildId, prepared = (await s.prepare()).data;
    const published = 'PDFに反映する新しい文章です。';
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: published })).status, 200);
    const built = await s.build(); assert.equal(built.textEditPending.length, 0); assert.equal(built.textEditUndo.id, prepared.id);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 200);
    const undone = await s.state();
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), ordinary);
    assert.equal(undone.project.pdfBuildId, built.project.pdfBuildId); assert.equal(undone.project.pdfStale, true); assert.equal(undone.project.textEditReady, true);
    assert.equal(undone.textEditPending.length, 1); assert.equal(undone.textEditPending[0].original, published); assert.equal(undone.textEditPending[0].replacement, ordinary);
    assert.equal(undone.textEditPending[0].anchor.buildId, originalBuild, '旧座標は新PDF上のマークに使わない');
    await s.restart();
    const item = (await s.state()).textEditPending[0];
    const current = (await s.request('/api/text-edits/prepare', { pendingId: item.id })).data;
    assert.equal(current.original, ordinary);
    assert.equal((await s.request('/api/text-edits/apply', { id: current.id, replacement: '取り消した後に再編集しました。' })).status, 200);
    assert.equal(s.compilations(), 2); assert.equal((await s.state()).project.textEditReady, true);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), '取り消した後に再編集しました。');
  } finally { await s.cleanup(); }
});

test('pending中は文書・範囲コメントとCodex依頼を許し、PDF共有・branch変更を止める', async () => {
  const s = await fixture();
  try {
    const prepared = (await s.prepare()).data, anchor = await s.anchor();
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '保存済みですがPDFは古い文章です。' })).status, 200);
    const region = await s.request('/api/comments', { anchor, text: '表示中のPDFへの範囲コメント' });
    assert.equal(region.status, 201);
    assert.equal(region.data.comments[0].source, null);
    assert.equal(region.data.comments[0].stale, false);
    assert.equal(region.data.project.pdfReviewReady, true);
    const note = await s.request('/api/comments', { anchor: { kind: 'document' }, text: '文書全体の注意事項' });
    assert.equal(note.status, 201);
    assert.equal(note.data.comments.every(comment => comment.canRevise), true);
    assert.equal((await s.request('/api/export/prepare', {})).status, 409);
    assert.equal((await s.request('/api/git/branch', { name: 'other' })).status, 409);
    assert.equal((await s.request('/api/git/switch', { branch: 'other' })).status, 409);
    assert.equal(s.compilations(), 1);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 200);
    assert.equal((await s.state()).project.pdfStale, false);
    assert.equal((await s.request('/api/comments', { anchor, text: '元のPDFと一致した範囲コメント' })).status, 201);
  } finally { await s.cleanup(); }
});

test('直接修正・画像範囲コメント・再選択・comment編集・undo・再起動を交互に行い手動buildまで保持する', async () => {
  const second = '二番目の段落には画像の説明があります。', third = '別ファイルには最後の説明があります。';
  const s = await fixture({ 'main.tex': `${ordinary}\n\n${second}`, 'sections/end.tex': third });
  const pixel = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jRZkAAAAASUVORK5CYII=';
  const imageBytes = Buffer.from(pixel.split(',')[1], 'base64');
  const stored = async () => JSON.parse(await fs.readFile(path.join(s.project, '.latex-review/comments.json'), 'utf8'));
  try {
    const originalBuild = (await s.state()).project.pdfBuildId, firstAnchor = await s.anchor();
    const old = await s.request('/api/comments', { anchor: firstAnchor, text: '修正前からある注意です。', imageData: pixel });
    assert.equal(old.status, 201);
    const oldRecord = (await stored())[0];
    assert.equal(oldRecord.source.file, 'main.tex');
    const apply = async (quote, replacement) => {
      const prepared = await s.prepare(quote);
      assert.equal(prepared.data.supported, true, prepared.data.reason);
      const response = await s.request('/api/text-edits/apply', { id: prepared.data.id, replacement });
      assert.equal(response.status, 200);
      assert.equal(response.data.project.pdfBuildId, originalBuild);
      assert.equal(response.data.project.pdfReviewReady, true);
      assert.equal(response.data.job, null);
      return prepared.data.id;
    };
    await apply(ordinary, '先頭を長く修正しても後の位置を維持します。');
    for (const anchor of [firstAnchor, { ...firstAnchor, kind: 'region', quote: '' }, { kind: 'document' }]) {
      const preview = await s.request('/api/anchor', { anchor });
      assert.equal(preview.status, 200); assert.equal(preview.data, null);
    }
    const regionAnchor = { ...await s.anchor(second), kind: 'region', rects: [{ x: 0.2, y: 0.4, width: 0.5, height: 0.2 }] };
    const create = await s.request('/api/comments', { anchor: regionAnchor, text: '図の色と説明を\n次回見直してください。', imageData: pixel });
    assert.equal(create.status, 201);
    const regionId = create.data.comments.at(-1).id;
    assert.equal(create.data.comments.every(comment => !comment.stale && comment.source === null), true);
    assert.deepEqual((await stored())[0], oldRecord, 'publicで隠しても保存済み原稿候補・画像・本文は変えない');
    await apply(second, '画像の説明を新しい文章にしました。');
    const thirdAnchor = await s.anchor(third);
    const lastComment = await s.request('/api/comments', { anchor: thirdAnchor, text: '別ファイルに付けたコメントです。', imageData: pixel });
    assert.equal(lastComment.status, 201);
    const relocatedAnchor = { ...regionAnchor, rects: [{ x: 0.22, y: 0.42, width: 0.48, height: 0.21 }] };
    const reanchor = await s.request(`/api/comments/${regionId}`, { anchor: relocatedAnchor, imageData: pixel }, 'PATCH');
    assert.equal(reanchor.status, 200);
    const comment = reanchor.data.comments.find(item => item.id === regionId);
    assert.deepEqual(comment.anchor, { before: '', after: '', ...relocatedAnchor }); assert.equal(comment.source, null); assert.equal(comment.stale, false);
    const beforeTextEdit = (await stored()).find(item => item.id === regionId);
    const editedText = '図の色と説明を確認しました。\n未反映の文章も確認してください。';
    assert.equal((await s.request(`/api/comments/${regionId}`, { text: editedText }, 'PATCH')).status, 200);
    assert.deepEqual((await stored()).find(item => item.id === regionId), { ...beforeTextEdit, text: editedText });
    const undo = await apply(third, '別ファイルも一時的に変更しました。');
    assert.equal((await s.request('/api/text-edits/undo', { id: undo })).status, 200);
    assert.equal(await fs.readFile(path.join(s.project, 'sections/end.tex'), 'utf8'), third);
    const beforeRestart = await stored(), stateBefore = await s.state();
    await s.restart();
    assert.deepEqual(await stored(), beforeRestart);
    const resumed = await s.state();
    assert.equal(resumed.project.pdfReviewReady, true); assert.equal(resumed.project.textEditRevision, stateBefore.project.textEditRevision);
    assert.equal(resumed.comments.every(comment => !comment.stale && comment.source === null), true);
    assert.equal(resumed.textEditPending.length, 2); assert.equal(s.compilations(), 1);
    for (const item of await stored()) assert.deepEqual(await fs.readFile(path.join(s.project, item.imageFile)), imageBytes);
    const rebuilt = await s.build();
    assert.equal(s.compilations(), 2); assert.equal(rebuilt.textEditPending.length, 0);
    assert.equal(rebuilt.comments.every(comment => comment.stale), true, '手動更新後は旧PDFの位置を自動で新PDFへ流用しない');
    assert.deepEqual(await stored(), beforeRestart, '手動PDF更新でもコメント本文・位置・画像は保持');
    assert.equal(rebuilt.comments.every(comment => comment.canRevise), true, '過去の引用・画像はCodexへ依頼する資料として使える');
    assert.equal((await s.request('/api/anchor', { anchor: regionAnchor })).status, 409);
    const currentAnchor = { ...regionAnchor, buildId: rebuilt.project.pdfBuildId, quote: '画像の説明を新しい文章にしました。' };
    const current = await s.request(`/api/comments/${regionId}`, { anchor: currentAnchor, imageData: pixel }, 'PATCH');
    assert.equal(current.status, 200);
    const updated = current.data.comments.find(item => item.id === regionId);
    assert.equal(updated.stale, false); assert.equal(updated.source.file, 'main.tex'); assert.equal(updated.text, editedText);
    assert.equal(s.compilations(), 2);
  } finally { await s.cleanup(); }
});

test('pending中のコメント・再選択・previewは同size同mtimeの外部変更を実内容SHAで拒否する', async () => {
  const s = await fixture();
  try {
    const anchor = await s.anchor(), prepared = (await s.prepare()).data;
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement: '保存済みの本文を確認します。' })).status, 200);
    const added = await s.request('/api/comments', { anchor, text: '外部変更前に付けたコメント' });
    assert.equal(added.status, 201);
    const store = path.join(s.project, '.latex-review/comments.json'), before = await fs.readFile(store);
    const file = path.join(s.project, 'main.tex'), stat = await fs.stat(file);
    await fs.writeFile(file, '外部からの本文を確認します。');
    assert.equal((await fs.stat(file)).size, stat.size);
    await fs.utimes(file, stat.atime, stat.mtime);
    assert.equal((await s.request('/api/anchor', { anchor })).status, 409);
    assert.equal((await s.request('/api/comments', { anchor, text: '保存しないコメント' })).status, 409);
    assert.equal((await s.request(`/api/comments/${added.data.comments[0].id}`, { anchor }, 'PATCH')).status, 409);
    assert.deepEqual(await fs.readFile(store), before);
    assert.equal(s.compilations(), 1);
  } finally { await s.cleanup(); }
});

test('原稿保存後のsession確定が失敗してもrestartでpendingとundoを回復する', async t => {
  const s = await fixture();
  const originalOpen = fs.open;
  let writes = 0;
  const mock = t.mock.method(fs, 'open', async function (file, ...args) {
    if (String(file).includes('/text-edits/') && String(file).endsWith('.tmp') && ++writes === 2) throw Object.assign(new Error('fixture final metadata failure'), { code: 'EIO' });
    return originalOpen.call(this, file, ...args);
  });
  try {
    const prepared = (await s.prepare()).data;
    const replacement = '停止しても保存した修正を回復します。';
    assert.equal((await s.request('/api/text-edits/apply', { id: prepared.id, replacement })).status, 200);
    mock.mock.restore();
    assert.ok(JSON.parse(await fs.readFile(await s.sessionFile(), 'utf8')).transaction);
    await s.restart(); const state = await s.state();
    assert.equal(state.project.textEditReady, true); assert.equal(state.textEditPending[0].replacement, replacement); assert.equal(state.textEditUndo.id, prepared.id);
    assert.equal((await s.request('/api/text-edits/undo', { id: prepared.id })).status, 200);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), ordinary); assert.equal(s.compilations(), 1);
  } finally { mock.mock.restore(); await s.cleanup(); }
});

test('明示的に無効化したbuildは同byteのsessionがあってもreadyに戻らない', async () => {
  const s = await fixture();
  try {
    const metadata = path.join(s.project, '.latex-review/project.json');
    const saved = JSON.parse(await fs.readFile(metadata, 'utf8')); saved.build.fingerprint = null;
    await fs.writeFile(metadata, JSON.stringify(saved)); await s.restart();
    assert.equal((await s.state()).project.textEditReady, false); assert.equal((await s.state()).project.pdfStale, true);
    assert.equal((await s.prepare()).status, 409);
    s.fail(true); assert.equal((await s.request('/api/build', {})).status, 202); await s.settled();
    assert.equal((await s.state()).project.textEditReady, false);
    s.fail(false); assert.equal((await s.build()).project.textEditReady, true);
  } finally { await s.cleanup(); }
});

test('v0.5形式のundoは即復元し、旧形式に位置情報がないためPDF更新を要求する', async () => {
  const current = '旧アプリで保存した文章です。', s = await fixture({ 'main.tex': current });
  try {
    const hash = value => createHash('sha256').update(value).digest('hex'), id = randomUUID();
    await fs.writeFile(path.join(s.project, '.latex-review/text-edit-undo.json'), JSON.stringify({ version: 1, id, root: s.project, mainFile: 'main.tex', file: 'main.tex', before: Buffer.from(ordinary).toString('base64'), beforeHash: hash(ordinary), afterHash: hash(current) }));
    assert.equal((await s.state()).textEditUndo.id, id);
    assert.equal((await s.request('/api/text-edits/undo', { id })).status, 200);
    assert.equal(await fs.readFile(path.join(s.project, 'main.tex'), 'utf8'), ordinary);
    assert.equal((await s.state()).project.textEditReady, false); assert.equal(s.compilations(), 1);
  } finally { await s.cleanup(); }
});
