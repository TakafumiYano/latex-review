import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { createHash } from 'node:crypto';
import { createReviewServer } from '../server.mjs';

const sourceRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

async function deadline(promise, milliseconds = 6000) {
  let timer;
  try { return await Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('Native backend test timed out')), milliseconds); })]); }
  finally { clearTimeout(timer); }
}

async function setWritable(root, writable) {
  for (const item of await fs.readdir(root, { withFileTypes: true })) {
    const full = path.join(root, item.name);
    if (item.isDirectory()) { if (writable) await fs.chmod(full, 0o755); await setWritable(full, writable); }
    else await fs.chmod(full, writable ? 0o644 : 0o444);
  }
  await fs.chmod(root, writable ? 0o755 : 0o555);
}

async function treeDigest(root) {
  const hash = createHash('sha256');
  async function visit(directory) {
    for (const item of (await fs.readdir(directory, { withFileTypes: true })).sort((a, b) => a.name.localeCompare(b.name))) {
      const full = path.join(directory, item.name);
      hash.update(path.relative(root, full));
      if (item.isDirectory()) await visit(full);
      else hash.update(await fs.readFile(full));
    }
  }
  await visit(root);
  return hash.digest('hex');
}

async function bundleFixture() {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-native-test-')));
  const bundle = path.join(root, 'Review.app');
  const resources = path.join(bundle, 'Contents/Resources');
  const backend = path.join(resources, 'backend');
  const demo = path.join(resources, 'demo');
  const support = path.join(root, 'Application Support/LaTeX Review');
  await fs.mkdir(backend, { recursive: true });
  await fs.mkdir(path.join(demo, 'sections'), { recursive: true });
  await fs.copyFile(path.join(sourceRoot, 'server.mjs'), path.join(backend, 'server.mjs'));
  await fs.cp(path.join(sourceRoot, 'lib'), path.join(backend, 'lib'), { recursive: true });
  await fs.copyFile(path.join(sourceRoot, 'native/backend-launcher.mjs'), path.join(backend, 'native-launcher.mjs'));
  await fs.writeFile(path.join(demo, 'main.tex'), '\\input{sections/introduction}\n');
  await fs.writeFile(path.join(demo, 'sections/introduction.tex'), '同梱された日本語の原稿です。\n');
  await fs.writeFile(path.join(demo, 'main.pdf'), 'generated pdf should not be copied');
  await fs.writeFile(path.join(demo, 'main.aux'), 'generated aux should not be copied');
  await fs.mkdir(path.join(demo, '.latex-review'));
  await fs.writeFile(path.join(demo, '.latex-review/comments.json'), '[{"private":"old sample annotation"}]');
  await setWritable(bundle, false);
  return { root, bundle, backend, demo, support, cleanup: async () => { await setWritable(bundle, true); await fs.rm(root, { recursive: true, force: true }); } };
}

async function launch(fixture, parentPid = process.pid) {
  const child = spawn(process.execPath, [path.join(fixture.backend, 'native-launcher.mjs'), '--support-dir', fixture.support, '--demo-root', fixture.demo, '--parent-pid', String(parentPid)], { cwd: fixture.bundle, env: { ...process.env, PATH: '/usr/bin:/bin' }, stdio: ['ignore', 'pipe', 'pipe'] });
  const closed = once(child, 'exit');
  let stdout = '', stderr = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stderr.on('data', chunk => { stderr += chunk; });
  const ready = await deadline(new Promise((resolve, reject) => {
    child.on('error', reject);
    child.once('exit', code => reject(new Error(`Native backend exited before ready (${code}): ${stderr}`)));
    child.stdout.on('data', chunk => {
      stdout += chunk;
      if (stdout.includes('\n')) {
        try { resolve(JSON.parse(stdout.split('\n')[0])); } catch (error) { reject(error); }
      }
    });
  }));
  assert.equal(ready.type, 'ready');
  assert.equal(ready.pid, child.pid);
  assert.ok(Number.isInteger(ready.port) && ready.port > 0);
  return { child, closed, ready, base: `http://127.0.0.1:${ready.port}`, output: () => ({ stdout, stderr }), stop: async () => { if (child.exitCode === null && child.signalCode === null) child.kill('SIGTERM'); await deadline(closed); } };
}

test('設定・デモ・初期プロジェクトの保存先を読取専用アプリの外へ指定できる', async () => {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-settings-test-')));
  const appRoot = path.join(root, 'Bundle');
  const demo = path.join(root, 'Demo');
  const project = path.join(root, 'User Document');
  const settings = path.join(root, 'Settings');
  for (const folder of [appRoot, demo, project]) await fs.mkdir(folder);
  await fs.writeFile(path.join(demo, 'main.tex'), 'デモ');
  await fs.writeFile(path.join(project, 'main.tex'), 'ユーザー文書');
  await fs.chmod(appRoot, 0o555);
  let application;
  try {
    application = await createReviewServer({ appRoot, settingsDir: settings, demoRoot: demo, projectRoot: project, executables: {} });
    let state = await application.getState();
    assert.equal(state.environment.demoRoot, demo);
    assert.equal(state.project.root, project);
    assert.deepEqual(JSON.parse(await fs.readFile(path.join(settings, 'settings.json'), 'utf8')), { root: project });
    assert.deepEqual(await fs.readdir(appRoot), [], 'アプリ内に設定を作成しない');
    await application.close();
    application = await createReviewServer({ appRoot, settingsDir: settings, demoRoot: demo, executables: {} });
    state = await application.getState();
    assert.equal(state.project.root, project, '保存先を指定した設定から前回のプロジェクトを復元する');
  } finally { if (application) await application.close(); await fs.chmod(appRoot, 0o755); await fs.rm(root, { recursive: true, force: true }); }
});

test('端末なしの同梱配置で起動し、同梱原稿を変更せず編集可能コピーと単一ready通知を提供する', async () => {
  const fixture = await bundleFixture();
  let session;
  try {
    const before = await treeDigest(fixture.bundle);
    session = await launch(fixture);
    const response = await fetch(session.base + '/api/state');
    assert.equal(response.status, 200, 'URLSession相当のOrigin無し要求を受け付ける');
    const state = await response.json();
    const copiedDemo = path.join(fixture.support, 'Demo');
    assert.equal(state.project.root, copiedDemo);
    assert.equal(state.environment.demoRoot, copiedDemo);
    assert.equal(await fs.readFile(path.join(copiedDemo, 'sections/introduction.tex'), 'utf8'), '同梱された日本語の原稿です。\n');
    await assert.rejects(fs.access(path.join(copiedDemo, 'main.pdf')), { code: 'ENOENT' });
    await assert.rejects(fs.access(path.join(copiedDemo, 'main.aux')), { code: 'ENOENT' });
    assert.deepEqual(state.comments, [], '同梱元の古いコメントをコピーしない');
    const denied = await fetch(session.base + '/api/project', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ root: fixture.demo }) });
    assert.equal(denied.status, 403, '同梱原稿そのものの編集を拒否する');
    const hostileOrigin = await fetch(session.base + '/api/state', { headers: { Origin: 'https://unrelated.example' } });
    assert.equal(hostileOrigin.status, 403, '既存のOrigin保護を維持する');
    await fs.appendFile(path.join(copiedDemo, 'main.tex'), '% user edited\n');
    await session.stop();
    assert.equal(session.output().stdout.trim().split('\n').length, 1);
    assert.equal(session.output().stderr, '');
    session = await launch(fixture);
    assert.match(await fs.readFile(path.join(copiedDemo, 'main.tex'), 'utf8'), /user edited/);
    assert.equal(await treeDigest(fixture.bundle), before, '初回・再起動後ともに.appの内容を変更しない');
    await session.stop();
  } finally { if (session) await session.stop(); await fixture.cleanup(); }
});

test('親アプリが終了するとバックエンドも終了する', async () => {
  const fixture = await bundleFixture();
  const parent = spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });
  const parentExit = once(parent, 'exit');
  let session;
  try {
    session = await launch(fixture, parent.pid);
    parent.kill('SIGTERM');
    await deadline(parentExit);
    const [code] = await deadline(session.closed, 6000);
    assert.equal(code, 0);
    assert.equal(session.output().stdout.trim().split('\n').length, 1);
  } finally {
    if (parent.exitCode === null && parent.signalCode === null) parent.kill('SIGTERM');
    if (session) await session.stop();
    await fixture.cleanup();
  }
});
