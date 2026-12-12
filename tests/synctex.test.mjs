import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, writeFile, rm, symlink } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { gzipSync } from 'node:zlib';
import { locateInSyncTeX, resolveSyncTeX } from '../lib/synctex.mjs';

const sp = value => Math.round(value * 65781.76);
async function fixture(t, { unit = 1, magnification = 1000, offsetX = 0, offsetY = 0, body, suffix = '' } = {}) {
  const root = await mkdtemp(path.join(os.tmpdir(), 'latex-review-synctex-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  await mkdir(path.join(root, 'sections'));
  await mkdir(path.join(root, 'build'));
  await writeFile(path.join(root, 'main.tex'), 'Main source\n'.repeat(30));
  await writeFile(path.join(root, 'sections', 'model.tex'), 'Model source\n'.repeat(30));
  const text = `SyncTeX Version:1\nInput:1:${path.join(root, 'main.tex')}\nInput:2:sections/model.tex\nMagnification:${magnification}\nUnit:${unit}\nX Offset:${offsetX}\nY Offset:${offsetY}\nContent:\n${body ?? `{1\n(1,20:${sp(50)},${sp(100)}:${sp(200)},${sp(10)},0\nx1,7:${sp(100)},${sp(100)}\nx1,8:${sp(200)},=\n)\n}1\n{2\n(2,15:${sp(50)},${sp(100)}:${sp(200)},${sp(10)},0\nx2,5:${sp(100)},${sp(100)}\n)\n}2`}\nPostamble:\nCount:12\nPost scriptum:\n${suffix}`;
  const synctexPath = path.join(root, 'build', 'main.synctex.gz');
  await writeFile(synctexPath, gzipSync(text));
  return { root, synctexPath, text };
}

test('selects a leaf source line and keeps the page-specific input path', async t => {
  const f = await fixture(t);
  const query = { synctexPath: f.synctexPath, projectRoot: f.root, x: 101, y: 96, pageWidth: 595, pageHeight: 842 };
  assert.deepEqual(await locateInSyncTeX({ ...query, page: 1 }), { file: 'main.tex', line: 7, method: 'synctex', confidence: 'medium' });
  assert.deepEqual(await locateInSyncTeX({ ...query, page: 2 }), { file: 'sections/model.tex', line: 5, method: 'synctex', confidence: 'medium' });
  assert.equal(await locateInSyncTeX({ ...query, page: 3 }), null);
});

test('handles compressed y coordinates and normalized rectangle adapter', async t => {
  const f = await fixture(t);
  const result = await resolveSyncTeX({ projectRoot: f.root, buildDirectory: path.dirname(f.synctexPath), pdfPath: path.join(f.root, 'build', 'main.pdf'), anchor: { page: 1, pageWidth: 600, pageHeight: 800, rects: [{ x: 195 / 600, y: 90 / 800, width: 10 / 600, height: 10 / 800 }] } });
  assert.equal(result.file, 'main.tex');
  assert.equal(result.line, 8);
});

test('applies unit, magnification and preamble offsets in PDF points', async t => {
  // Unit 2 and magnification 2000 quadruple coordinates; offsets use Unit only.
  const f = await fixture(t, { unit: 2, magnification: 2000, offsetX: sp(5), offsetY: sp(10), body: `{1\nx1,9:${sp(20)},${sp(30)}\n}1` });
  const result = await locateInSyncTeX({ synctexPath: f.synctexPath, projectRoot: f.root, page: 1, x: 90, y: 140 });
  assert.equal(result?.line, 9);
  assert.equal(result?.confidence, 'medium');
});

test('accepts uncompressed output and rejects distant/unsupported locations', async t => {
  const f = await fixture(t);
  const plain = path.join(f.root, 'build', 'main.synctex');
  await writeFile(plain, f.text);
  const query = { synctexPath: plain, projectRoot: f.root, page: 1, x: 101, y: 96 };
  assert.equal((await locateInSyncTeX(query))?.line, 7);
  assert.equal(await locateInSyncTeX({ ...query, x: 500, y: 500 }), null);
  await writeFile(plain, f.text.replace('Version:1', 'Version:99'));
  assert.equal(await locateInSyncTeX(query), null);
  await writeFile(plain, f.text + 'Magnification:0.5\n');
  assert.equal(await locateInSyncTeX(query), null);
  await writeFile(plain, f.text.replace('{1\n', '<3\n>\n{1\n'));
  assert.equal(await locateInSyncTeX(query), null);
});

test('ignores source inputs whose symlink escapes the project', async t => {
  const f = await fixture(t);
  const outside = await mkdtemp(path.join(os.tmpdir(), 'latex-review-external-'));
  t.after(() => rm(outside, { recursive: true, force: true }));
  await writeFile(path.join(outside, 'other.tex'), 'private text');
  await rm(path.join(f.root, 'main.tex'));
  await symlink(path.join(outside, 'other.tex'), path.join(f.root, 'main.tex'));
  assert.equal(await locateInSyncTeX({ synctexPath: f.synctexPath, projectRoot: f.root, page: 1, x: 101, y: 96 }), null);
});

test('maps the center of a large external image leaf hbox with low confidence', async t => {
  const f = await fixture(t, { body: `{1\n[1,30:4661700,34829071:29834878,15615813,0\n(1,28:4661700,33222860:29834878,14009602,0\nk1,28:5258298,33222860:596598\nh1,27:5258298,33222860:0,0,0\n(1,27:5258298,33222860:28641683,14009602,0\n)\ng1,28:33899981,33222860\n)\n]\n}1` });
  // Coordinates are taken from the real Tectonic image sample. The inner
  // hbox covers [79.94, 292.08, 515.34, 505.05] PDF points.
  assert.deepEqual(await locateInSyncTeX({ synctexPath: f.synctexPath, projectRoot: f.root, page: 1, x: 297.5, y: 398.5, pageWidth: 595.28, pageHeight: 841.89 }), {
    file: 'main.tex', line: 27, method: 'synctex', confidence: 'low',
  });
});

test('does not map blank space inside a large non-leaf horizontal container', async t => {
  const f = await fixture(t, { body: `{1\n[1,30:${sp(50)},${sp(700)}:${sp(500)},${sp(650)},0\n(1,29:${sp(50)},${sp(650)}:${sp(450)},${sp(550)},0\n(1,7:${sp(50)},${sp(120)}:${sp(100)},${sp(10)},0\nx1,7:${sp(100)},${sp(120)}\n)\n)\n]\n}1` });
  assert.equal(await locateInSyncTeX({ synctexPath: f.synctexPath, projectRoot: f.root, page: 1, x: 300, y: 400 }), null);
});

test('unknown content does not qualify a large hbox as an empty leaf', async t => {
  const f = await fixture(t, { body: `{1\n(1,29:${sp(50)},${sp(650)}:${sp(450)},${sp(550)},0\nz:unsupported-record\n)\n}1` });
  assert.equal(await locateInSyncTeX({ synctexPath: f.synctexPath, projectRoot: f.root, page: 1, x: 300, y: 400 }), null);
});
