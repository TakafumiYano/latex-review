import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { DiagnosticLog, recordDiagnostic, withDiagnosticContext } from '../lib/diagnostics.mjs';
import { runProcess } from '../lib/backend.mjs';
import { createReviewServer } from '../server.mjs';

async function fixture(t, options = {}) {
  const root = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-diagnostics-')));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const directory = path.join(root, 'diagnostics'); await fs.mkdir(directory);
  const sessionID = randomUUID();
  const logger = new DiagnosticLog({ directory, sessionID, ...options });
  const files = async () => (await fs.readdir(directory)).filter(name => name.endsWith('.jsonl')).sort();
  const raw = async () => (await Promise.all((await files()).map(name => fs.readFile(path.join(directory, name), 'utf8')))).join('');
  const records = async () => (await raw()).split('\n').filter(Boolean).flatMap(line => { try { return [JSON.parse(line)]; } catch { return []; } });
  return { root, directory, sessionID, logger, files, raw, records };
}

test('診断は許可したイベント・値だけを保存し、本文・パス・認証情報を捨てる', async t => {
  const f = await fixture(t);
  const secret = 'PRIVATE-TEXT-/Users/person/token-123';
  f.logger.record('request.started', { action_id: randomUUID(), operation: 'comment.create', body: secret, path: secret, token: secret, stderr: secret, quote: secret, constructor: secret });
  f.logger.record(secret, { operation: 'build' });
  f.logger.record('process.exited', { operation: secret, action_id: secret, code: 1, signal: 'SIGTERM', role: 'tex', result: 'error', reason: secret, duration_ms: Infinity });
  const records = await f.records();
  assert.equal(records.length, 2);
  assert.equal(records[0].fields.operation, 'comment.create');
  assert.deepEqual(records[1].fields, { code: 1, signal: 'SIGTERM', role: 'tex', result: 'error' });
  assert.ok(!(await f.raw()).includes(secret));
  assert.ok(records.every(event => event.session_id === f.sessionID && event.process === 'backend'));
  assert.equal((await fs.stat(path.join(f.directory, (await f.files())[0]))).mode & 0o777, 0o600);
});

test('ログは容量上限で循環し、不完全な末尾の後でも次のイベントを保持する', async t => {
  const f = await fixture(t, { maxFileBytes: 2048 });
  for (let index = 0; index < 80; index++) f.logger.record('process.exited', { role: 'tex', code: index, result: 'success' });
  assert.equal((await f.files()).length, 2);
  for (const name of await f.files()) assert.ok((await fs.stat(path.join(f.directory, name))).size <= 2048);
  assert.ok((await f.records()).some(event => event.fields.code === 79));
  const current = path.join(f.directory, `backend-${process.pid}.jsonl`);
  await fs.writeFile(current, '{"unfinished":');
  f.logger.record('backend.ready');
  assert.ok((await f.records()).some(event => event.event === 'backend.ready'));
});

test('保存先の消失・リンク・未設定でも処理を妨げず別ファイルへ書かない', async t => {
  const f = await fixture(t);
  const target = path.join(f.root, 'secret'); await fs.writeFile(target, 'untouched');
  await fs.symlink(target, path.join(f.directory, `backend-${process.pid}.jsonl`));
  assert.doesNotThrow(() => f.logger.record('backend.started'));
  assert.equal(await fs.readFile(target, 'utf8'), 'untouched');
  await fs.rm(f.directory, { recursive: true });
  assert.doesNotThrow(() => f.logger.record('backend.started'));
  assert.doesNotThrow(() => new DiagnosticLog({ directory: '', sessionID: '' }).record('backend.started'));
});

test('子プロセスの終了・起動失敗・時間切れを関連付け、生出力は記録しない', async t => {
  const f = await fixture(t);
  const action_id = randomUUID(), job_id = randomUUID();
  const secret = 'PRIVATE-COMPILER-CONTENT';
  await withDiagnosticContext({ logger: f.logger, action_id, job_id }, async () => {
    const result = await runProcess(process.execPath, ['-e', `console.error('${secret}'); process.exit(2)`], { diagnosticRole: 'tex' });
    assert.equal(result.code, 2);
    await assert.rejects(runProcess(path.join(f.root, secret), [], { diagnosticRole: 'codex' }));
    const timeout = await runProcess(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { diagnosticRole: 'codex', timeout: 30 });
    assert.equal(timeout.timedOut, true);
  });
  const records = await f.records();
  assert.ok(records.every(event => event.fields.action_id === action_id && event.fields.job_id === job_id));
  assert.equal(records.filter(event => event.event === 'process.started').length, 3);
  assert.ok(records.some(event => event.event === 'process.failed' && event.fields.reason === 'spawn_error'));
  assert.ok(records.some(event => event.event === 'process.exited' && event.fields.result === 'timeout'));
  assert.ok(!(await f.raw()).includes(secret));
});

test('HTTP操作と非同期ジョブを同じIDで追跡し、ポーリングと本文を記録しない', async t => {
  const f = await fixture(t);
  const project = path.join(f.root, 'project'); await fs.mkdir(project);
  const secret = 'PRIVATE-PROJECT-SOURCE-AND-COMMENT';
  await fs.writeFile(path.join(project, 'main.tex'), secret);
  const app = await createReviewServer({ appRoot: f.root, demoRoot: project, projectRoot: project, diagnostics: f.logger,
    executables: { tectonic: 'fixture', codex: 'fixture' }, runProcess: async () => {
      await new Promise(resolve => setTimeout(resolve, 25));
      return { code: 1, stdout: secret, stderr: secret };
    } });
  app.server.listen(0, '127.0.0.1'); await once(app.server, 'listening');
  t.after(() => app.close());
  const base = `http://127.0.0.1:${app.server.address().port}`;
  const action = randomUUID();
  const request = async (route, body, actionID = action) => fetch(base + route, { method: body ? 'POST' : 'GET', headers: {
    'Content-Type': 'application/json', 'X-LaTeX-Review-Action-ID': actionID }, ...(body ? { body: JSON.stringify(body) } : {}) });
  const build = await request('/api/build', {});
  assert.equal(build.status, 202);
  const requestID = build.headers.get('X-LaTeX-Review-Request-ID'); assert.ok(requestID);
  for (let index = 0; index < 100 && (await app.getState()).job?.status === 'running'; index++) await new Promise(resolve => setTimeout(resolve, 10));
  assert.equal((await app.getState()).job.status, 'failed');
  const before = (await f.records()).length;
  await Promise.all(Array.from({ length: 6 }, () => request('/api/state')));
  assert.equal((await f.records()).length, before);
  const records = await f.records();
  const starts = records.filter(event => event.event === 'job.started'), ends = records.filter(event => event.event === 'job.failed');
  assert.equal(starts.length, 1); assert.equal(ends.length, 1);
  assert.equal(starts[0].fields.job_id, ends[0].fields.job_id);
  assert.equal(ends[0].fields.action_id, action);
  assert.equal(ends[0].fields.request_id, requestID);
  await Promise.all([request('/api/anchor', { anchor: { kind: 'document', quote: secret } }, randomUUID()), request('/api/comments', { text: secret, anchor: { kind: 'document' } }, secret)]);
  const all = await f.records();
  const reqs = all.filter(event => event.event === 'request.started');
  assert.equal(new Set(reqs.map(event => event.fields.request_id)).size, reqs.length);
  for (const start of reqs) {
    const end = all.find(event => ['request.completed', 'request.failed'].includes(event.event) && event.fields.request_id === start.fields.request_id);
    assert.ok(end); assert.equal(end.fields.action_id, start.fields.action_id);
  }
  assert.ok(!(await f.raw()).includes(secret));
  assert.ok(!(await f.raw()).includes(project));
});

test('配布用ランチャーは親から渡されたセッションに起動・準備・終了を保存する', async t => {
  const f = await fixture(t);
  const demo = path.join(f.root, 'sample'); await fs.mkdir(demo);
  await fs.writeFile(path.join(demo, 'main.tex'), 'PRIVATE-LAUNCHER-SOURCE');
  const launcher = fileURLToPath(new URL('../native/backend-launcher.mjs', import.meta.url));
  const child = spawn(process.execPath, [launcher, '--support-dir', path.join(f.root, 'support'), '--demo-root', demo, '--parent-pid', String(process.pid)], {
    env: { ...process.env, LATEX_REVIEW_DIAGNOSTICS_DIR: f.directory, LATEX_REVIEW_SESSION_ID: f.sessionID }, stdio: ['ignore', 'pipe', 'pipe']
  });
  const exited = once(child, 'exit');
  t.after(async () => { if (child.exitCode === null && child.signalCode === null) child.kill('SIGKILL'); await exited; });
  let timer;
  await Promise.race([
    new Promise((resolve, reject) => {
      let output = '';
      child.stdout.on('data', chunk => { output += chunk; if (output.includes('\n')) resolve(); });
      child.once('error', reject);
      child.once('exit', () => reject(new Error('Launcher exited before ready')));
    }),
    new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('Launcher startup timeout')), 10000); })
  ]).finally(() => clearTimeout(timer));
  child.kill('SIGTERM'); await exited;
  const records = await f.records();
  assert.deepEqual(records.filter(event => event.event.startsWith('backend.')).map(event => event.event), ['backend.started', 'backend.ready', 'backend.exited']);
  assert.ok(records.every(event => event.session_id === f.sessionID && event.pid === child.pid));
  assert.equal(records.at(-1).fields.reason, 'signal');
  assert.ok(!(await f.raw()).includes('PRIVATE-LAUNCHER-SOURCE'));
});
