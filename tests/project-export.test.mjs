import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { execFileSync } from 'node:child_process';
import { createReviewServer } from '../server.mjs';

const mainFile = '原稿 本文.tex';
const pdfData = Buffer.from('%PDF-1.4\nexport fixture\n');

async function fixture({ built = true } = {}) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-export-')));
  const project = path.join(root, '日本語の文書'), other = path.join(root, 'other');
  await fs.mkdir(project); await fs.mkdir(other);
  const files = {
    [mainFile]: '\\documentclass{local}\n\\input{sections/説明 文}\n',
    'sections/説明 文.tex': '日本語の本文です。',
    'images/図 1.png': Buffer.from([137, 80, 78, 71, 13, 10, 26, 10, 10, 20, 30]),
    'local.cls': '\\LoadClass{article}', 'references.bib': '@book{test, title={A book}}',
    'build/plot.pdf': '%PDF-figure', 'output/table.dat': '1 2 3', 'dist/figure.svg': '<svg/>',
    'references.bbl': '\\begin{thebibliography}{1}\\bibitem{x}X\\end{thebibliography}',
    '.latexmkrc': "$pdf_mode = 1;\n", 'README.txt': '元の説明書', 'make_figures.py': 'print("figure")',
    'notes.json': '{"description":"Figure notes"}', 'main.aux': 'BUILD AUX', 'main.log': 'PRIVATE LOG',
    '.env': 'PRIVATE SECRET', 'credentials.json': 'PRIVATE CREDENTIALS', '.hidden/secret.tex': 'HIDDEN',
    'node_modules/module/source.tex': 'DEPENDENCY', '.latex-review/comments.json': '[]'
  };
  for (const [name, value] of Object.entries(files)) {
    await fs.mkdir(path.dirname(path.join(project, name)), { recursive: true });
    await fs.writeFile(path.join(project, name), value);
  }
  await fs.writeFile(path.join(other, 'main.tex'), 'Other document');
  let releaseBuild = null, holdBuild = false;
  const app = await createReviewServer({ appRoot: root, projectRoot: project, settingsDir: path.join(root, 'settings'), executables: { tectonic: 'fixture-compiler' },
    runProcess: async (_command, args) => {
      if (holdBuild) await new Promise(resolve => { releaseBuild = resolve; });
      const outdir = args[args.indexOf('--outdir') + 1];
      await fs.writeFile(path.join(outdir, path.basename(mainFile, '.tex') + '.pdf'), pdfData);
      return { code: 0, stdout: '', stderr: '' };
    }
  });
  app.server.listen(0, '127.0.0.1'); await once(app.server, 'listening');
  const base = `http://127.0.0.1:${app.server.address().port}`;
  async function request(route, body = {}) {
    const response = await fetch(base + route, { method: 'POST', headers: { 'Content-Type': 'application/json', Origin: base }, body: JSON.stringify(body), signal: AbortSignal.timeout(10000) });
    return { status: response.status, headers: response.headers, data: response.headers.get('content-type')?.startsWith('application/zip') ? Buffer.from(await response.arrayBuffer()) : await response.json() };
  }
  async function finishBuild() {
    for (let i = 0; i < 200; i++) {
      const state = await app.getState();
      if (state.job?.finishedAt) { assert.equal(state.job.status, 'completed'); return state; }
      await new Promise(resolve => setTimeout(resolve, 5));
    }
    throw new Error('Fixture build timed out');
  }
  async function build() { assert.equal((await request('/api/build')).status, 202); return finishBuild(); }
  // Select the Unicode main explicitly; default project discovery may find a subfile first.
  assert.equal((await request('/api/project', { root: project, mainFile })).status, 200);
  if (built) await build();
  return { root, project, other, app, request, build, files, finishBuild,
    holdBuild: () => { holdBuild = true; },
    releaseBuild: () => { holdBuild = false; releaseBuild?.(); },
    cleanup: async () => { holdBuild = false; releaseBuild?.(); await app.close(); await fs.rm(root, { recursive: true, force: true }); }
  };
}

async function prepare(setup) {
  const result = await setup.request('/api/export/prepare');
  assert.equal(result.status, 200, JSON.stringify(result.data));
  return result.data;
}
function selected(manifest) { return manifest.files.filter(file => file.selected).map(file => file.path); }

test('ZIP共有: 日本語・空白パスを保持し、元原稿・図・PDFをバイト一致で復元できる', async () => {
  const setup = await fixture();
  try {
    const beforeComments = await fs.readFile(path.join(setup.project, '.latex-review/comments.json'));
    const manifest = await prepare(setup);
    assert.equal(manifest.mainFile, mainFile); assert.equal(manifest.engine, 'tectonic');
    assert.equal(manifest.files.find(file => file.path === mainFile).required, true);
    assert.equal(manifest.files.find(file => file.path === 'README.txt').selected, false);
    const paths = [...selected(manifest), 'README.txt', 'make_figures.py'];
    const response = await setup.request('/api/export', { id: manifest.id, files: paths });
    assert.equal(response.status, 200); assert.match(response.headers.get('content-disposition'), /filename\*=UTF-8''/);
    const output = path.join(setup.root, 'shared.zip'); await fs.writeFile(output, response.data);
    const report = JSON.parse(execFileSync('/usr/bin/python3', ['-c', [
      'import sys,zipfile,json,base64', 'z=zipfile.ZipFile(sys.argv[1])', 'assert z.testzip() is None',
      'print(json.dumps({i.filename:{"flags":i.flag_bits,"data":base64.b64encode(z.read(i)).decode()} for i in z.infolist()},ensure_ascii=False))'
    ].join('\n'), output], { encoding: 'utf8' }));
    assert.deepEqual(Object.keys(report).sort(), [...paths.map(file => `source/${file}`), `preview/${manifest.pdf.name}`, 'README.txt'].sort());
    for (const file of paths) {
      assert.equal(report[`source/${file}`].flags & 0x800, 0x800);
      assert.deepEqual(Buffer.from(report[`source/${file}`].data, 'base64'), await fs.readFile(path.join(setup.project, file)));
    }
    assert.deepEqual(Buffer.from(report[`preview/${manifest.pdf.name}`].data, 'base64'), pdfData);
    const readme = Buffer.from(report['README.txt'].data, 'base64').toString();
    assert.match(readme, /tectonic --synctex '原稿 本文.tex'/); assert.ok(!readme.includes(setup.root));
    assert.match(readme, /source\//); assert.match(readme, /フォント/);
    assert.deepEqual(await fs.readFile(path.join(setup.project, '.latex-review/comments.json')), beforeComments);
    for (const file of paths) assert.deepEqual(await fs.readFile(path.join(setup.project, file)), Buffer.from(setup.files[file]));
  } finally { await setup.cleanup(); }
});

test('ZIP共有: 管理状態・隠し情報・生成物を除外し、通常の補助ファイルは任意選択にする', async () => {
  const setup = await fixture();
  try {
    const manifest = await prepare(setup), paths = manifest.files.map(file => file.path);
    assert.ok(paths.includes('.latexmkrc'));
    for (const name of ['build/plot.pdf', 'output/table.dat', 'dist/figure.svg', 'references.bbl']) assert.equal(manifest.files.find(file => file.path === name)?.selected, true, name);
    for (const name of ['main.aux', 'main.log', '.env', 'credentials.json', '.hidden/secret.tex', 'node_modules/module/source.tex', '.latex-review/comments.json']) assert.ok(!paths.includes(name), name);
    assert.equal(manifest.files.find(file => file.path === 'notes.json').selected, false);
    assert.ok(manifest.warnings.some(text => text.includes('未使用')));
  } finally { await setup.cleanup(); }
});

test('ZIP共有: 確認していないパス・パストラバーサル・重複・メイン原稿除外を拒否する', async () => {
  const setup = await fixture();
  try {
    const manifest = await prepare(setup), base = selected(manifest);
    for (const files of [[...base, '../outside.tex'], [...base, '/etc/passwd'], [...base, '.latex-review/comments.json'], [...base, mainFile], base.filter(file => file !== mainFile)]) {
      const result = await setup.request('/api/export', { id: manifest.id, files }); assert.equal(result.status, 400);
    }
    assert.equal((await setup.request('/api/export', { id: 'unknown', files: base })).status, 409);
  } finally { await setup.cleanup(); }
});

test('ZIP共有: PDF未生成・原稿変更後の古いPDFは書き出せない', async () => {
  const setup = await fixture({ built: false });
  try {
    assert.equal((await setup.request('/api/export/prepare')).status, 409);
    await setup.build(); const manifest = await prepare(setup);
    await fs.appendFile(path.join(setup.project, mainFile), '\nChanged');
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
    assert.equal((await setup.request('/api/export/prepare')).status, 409);
  } finally { await setup.cleanup(); }
});

test('ZIP共有: 確認後の補助ファイル・PDFの変更も拒否する', async () => {
  const setup = await fixture();
  try {
    let manifest = await prepare(setup);
    await fs.writeFile(path.join(setup.project, 'notes.json'), '{"changed":true}');
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
    manifest = await prepare(setup);
    const metadata = JSON.parse(await fs.readFile(path.join(setup.project, '.latex-review/project.json')));
    await fs.writeFile(path.join(setup.project, metadata.build.pdfFile), '%PDF-modified');
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
  } finally { await setup.cleanup(); }
});

test('ZIP共有: プロジェクト切替とPDF再生成で以前の確認を無効にする', async () => {
  const setup = await fixture();
  try {
    let manifest = await prepare(setup);
    assert.equal((await setup.request('/api/project', { root: setup.other })).status, 200);
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
    assert.equal((await setup.request('/api/project', { root: setup.project, mainFile })).status, 200);
    manifest = await prepare(setup); await setup.build();
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
  } finally { await setup.cleanup(); }
});

test('ZIP共有: 内外のシンボリックリンクを候補から除外し、確認後のリンク差替えを拒否する', async () => {
  const setup = await fixture();
  try {
    await fs.symlink(path.join(setup.project, mainFile), path.join(setup.project, 'alias.tex'));
    await fs.symlink(setup.other, path.join(setup.project, 'outside'));
    let manifest = await prepare(setup);
    assert.ok(!manifest.files.some(file => file.path === 'alias.tex' || file.path.startsWith('outside/')));
    assert.ok(manifest.warnings.some(text => text.includes('リンク') && text.includes('2件')));
    await fs.unlink(path.join(setup.project, 'README.txt'));
    await fs.symlink(path.join(setup.other, 'main.tex'), path.join(setup.project, 'README.txt'));
    const result = await setup.request('/api/export', { id: manifest.id, files: [...selected(manifest), 'README.txt'] });
    assert.equal(result.status, 409);
  } finally { await setup.cleanup(); }
});

test('ZIP共有: コンパイル実行中は準備と書き出しを拒否する', async () => {
  const setup = await fixture();
  try {
    const manifest = await prepare(setup);
    setup.holdBuild(); assert.equal((await setup.request('/api/build')).status, 202);
    assert.equal((await setup.request('/api/export/prepare')).status, 409);
    assert.equal((await setup.request('/api/export', { id: manifest.id, files: selected(manifest) })).status, 409);
    setup.releaseBuild(); await setup.finishBuild();
  } finally { await setup.cleanup(); }
});
