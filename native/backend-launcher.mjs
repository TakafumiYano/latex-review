import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { randomUUID } from 'node:crypto';

const ownDirectory = path.dirname(fileURLToPath(import.meta.url));
const sourceExtensions = new Set(['.tex', '.bib', '.sty', '.cls', '.bst', '.bbx', '.cbx', '.lbx', '.png', '.jpg', '.jpeg', '.pdf', '.eps', '.svg', '.csv', '.dat', '.lua', '.ttf', '.otf']);
const excludedDirectories = new Set(['.git', '.latex-review', '.latex-review-app', 'node_modules', 'build', 'dist', 'output']);

export function parseNativeArguments(args) {
  const values = {};
  const names = new Map([['--support-dir', 'supportDir'], ['--demo-root', 'demoSource'], ['--parent-pid', 'parentPid'], ['--project', 'projectRoot']]);
  for (let index = 0; index < args.length; index += 2) {
    const key = names.get(args[index]);
    if (!key || !args[index + 1] || values[key] !== undefined) throw new Error(`起動引数が不正です: ${args[index] || ''}`);
    values[key] = args[index + 1];
  }
  if (!values.supportDir || !values.demoSource || !values.parentPid) throw new Error('--support-dir、--demo-root、--parent-pidが必要です。');
  values.parentPid = Number(values.parentPid);
  if (!Number.isSafeInteger(values.parentPid) || values.parentPid <= 1) throw new Error('親プロセスの指定が不正です。');
  return values;
}

function inside(root, target) {
  const relative = path.relative(root, target);
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

export function parentIsAlive(pid) {
  try { process.kill(pid, 0); return true; }
  catch (error) { return error.code === 'EPERM'; }
}

async function serverFile() {
  for (const candidate of [path.join(ownDirectory, 'server.mjs'), path.resolve(ownDirectory, '../server.mjs')]) {
    try { await fs.access(candidate); return candidate; } catch { /* source tree or bundled layout */ }
  }
  throw new Error('アプリ内のバックエンドが見つかりません。');
}

export async function prepareDemo(demoSource, supportDir) {
  const source = await fs.realpath(path.resolve(demoSource));
  const destination = path.join(supportDir, 'Demo');
  try {
    const existing = await fs.lstat(destination);
    if (!existing.isDirectory() || existing.isSymbolicLink()) throw new Error('デモ原稿の保存先をフォルダとして開けません。');
    return destination;
  } catch (error) { if (error.code !== 'ENOENT') throw error; }
  const staging = path.join(supportDir, `.Demo-${randomUUID()}`);
  await fs.mkdir(staging, { mode: 0o700 });
  async function copySources(from, to) {
    const entries = await fs.readdir(from, { withFileTypes: true });
    const texStems = new Set(entries.filter(entry => entry.isFile() && entry.name.endsWith('.tex')).map(entry => entry.name.slice(0, -4)));
    for (const entry of entries) {
      if (entry.isSymbolicLink()) continue;
      if (entry.isDirectory()) {
        if (excludedDirectories.has(entry.name) || entry.name.startsWith('.')) continue;
        const next = path.join(to, entry.name);
        await fs.mkdir(next, { mode: 0o700 });
        await copySources(path.join(from, entry.name), next);
      } else if (entry.isFile()) {
        const extension = path.extname(entry.name).toLowerCase();
        if (!sourceExtensions.has(extension) && !['latexmkrc', '.latexmkrc'].includes(entry.name)) continue;
        if (extension === '.pdf' && texStems.has(entry.name.slice(0, -4))) continue;
        const target = path.join(to, entry.name);
        await fs.copyFile(path.join(from, entry.name), target);
        // The bundled originals may be read-only; the user's copy is editable.
        await fs.chmod(target, 0o600);
      }
    }
  }
  try {
    await copySources(source, staging);
    await fs.access(path.join(staging, 'main.tex'));
    try { await fs.rename(staging, destination); }
    catch (error) {
      if (!['EEXIST', 'ENOTEMPTY'].includes(error.code)) throw error;
      const existing = await fs.lstat(destination);
      if (!existing.isDirectory() || existing.isSymbolicLink()) throw error;
    }
    return destination;
  } finally { await fs.rm(staging, { recursive: true, force: true }); }
}

export async function startNativeBackend(input) {
  const entry = await serverFile();
  const appRoot = path.dirname(entry);
  const bundleRoot = await fs.realpath(entry.match(/^(.*\.app)\/Contents\//)?.[1] || appRoot);
  const source = await fs.realpath(path.resolve(input.demoSource));
  const requestedSupport = path.resolve(input.supportDir);
  if (inside(bundleRoot, requestedSupport) || inside(source, requestedSupport)) throw new Error('設定とデモ原稿の保存先はアプリの外に指定してください。');
  await fs.mkdir(requestedSupport, { recursive: true, mode: 0o700 });
  const supportDir = await fs.realpath(requestedSupport);
  if (inside(bundleRoot, supportDir) || inside(source, supportDir)) throw new Error('設定の保存先がアプリ内を指しています。');
  if (!parentIsAlive(input.parentPid)) throw new Error('親アプリが終了しています。');
  const demoRoot = await prepareDemo(source, supportDir);
  const { createReviewServer } = await import(pathToFileURL(entry).href);
  const application = await createReviewServer({ appRoot, settingsDir: path.join(supportDir, 'Settings'), demoRoot, projectRoot: input.projectRoot, readOnlyRoots: [bundleRoot, source] });
  try {
    await new Promise((resolve, reject) => {
      application.server.once('error', reject);
      application.server.listen(0, '127.0.0.1', () => { application.server.removeListener('error', reject); resolve(); });
    });
    return { ...application, port: application.server.address().port };
  } catch (error) { await application.close(); throw error; }
}

async function main() {
  // Resolve through serverFile because this launcher lives in native/ in the
  // source tree and alongside server.mjs in a distributed application bundle.
  const { recordDiagnostic } = await import(pathToFileURL(path.join(path.dirname(await serverFile()), 'lib/diagnostics.mjs')).href);
  recordDiagnostic('backend.started');
  let exitReason = 'normal';
  process.once('exit', code => recordDiagnostic('backend.exited', { code, reason: exitReason, result: code === 0 ? 'success' : 'error' }));
  // Monitor only: preserve Node's default fatal-error behavior and never write
  // the exception text, stack or command arguments into the shared diagnostic.
  process.on('uncaughtExceptionMonitor', () => { exitReason = 'exception'; recordDiagnostic('backend.start_failed', { reason: 'exception', result: 'error' }); });
  const input = parseNativeArguments(process.argv.slice(2));
  let application = null;
  let timer = null;
  let shuttingDown = false;
  const shutdown = async (exitCode = 0, reason = 'normal') => {
    if (shuttingDown) return;
    shuttingDown = true;
    exitReason = reason;
    if (timer) clearInterval(timer);
    try { if (application) await application.close(); }
    catch (error) { process.stderr.write(`終了処理: ${error.message}\n`); }
    finally { process.exit(exitCode); }
  };
  process.on('SIGINT', () => { void shutdown(0, 'signal'); });
  process.on('SIGTERM', () => { void shutdown(0, 'signal'); });
  process.stdout.on('error', error => {
    if (error.code !== 'EPIPE') process.stderr.write(`アプリへの接続: ${error.message}\n`);
    void shutdown(0, 'pipe_closed');
  });
  try { application = await startNativeBackend(input); }
  catch (error) { exitReason = 'exception'; recordDiagnostic('backend.start_failed', { reason: 'exception', result: 'error' }); throw error; }
  if (!parentIsAlive(input.parentPid)) return shutdown(0, 'parent_exit');
  application.server.on('error', error => { process.stderr.write(`バックエンド: ${error.message}\n`); void shutdown(1, 'server_error'); });
  timer = setInterval(() => { if (!parentIsAlive(input.parentPid)) void shutdown(0, 'parent_exit'); }, 2000);
  timer.unref();
  recordDiagnostic('backend.ready');
  process.stdout.write(`${JSON.stringify({ type: 'ready', port: application.port, pid: process.pid })}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href) {
  main().catch(error => { process.stderr.write(`LaTeX Reviewの起動に失敗しました: ${error.message}\n`); process.exit(1); });
}
