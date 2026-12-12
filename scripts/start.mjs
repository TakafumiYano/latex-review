import { access } from 'node:fs/promises';
import { constants } from 'node:fs';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import os from 'node:os';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const runtime = path.join(os.homedir(), '.cache/codex-runtimes/codex-primary-runtime/dependencies');
const resourceRoot = '/Applications/ChatGPT.app/Contents/Resources';
const env = { ...process.env, PATH: [
  path.join(runtime, 'bin/override'), path.join(runtime, 'bin/fallback'),
  path.join(runtime, 'node/bin'), path.join(resourceRoot, 'codex-cli/CodexCLI.app/Contents/MacOS'),
  '/Library/TeX/texbin', '/opt/homebrew/bin', '/usr/local/bin', process.env.PATH,
].filter(Boolean).join(path.delimiter) };
const port = Number(process.env.PORT || 4173);
const url = `http://127.0.0.1:${port}`;

try {
  await access(path.join(root, 'node_modules/pdfjs-dist/build/pdf.mjs'), constants.R_OK);
} catch {
  console.error('PDF表示用ライブラリがありません。このフォルダで npm install または pnpm install を実行してください。');
  process.exit(1);
}

function openBrowser() {
  if (process.env.NO_OPEN === '1') return;
  const command = process.platform === 'darwin' ? 'open' : process.platform === 'win32' ? 'cmd' : 'xdg-open';
  const args = process.platform === 'win32' ? ['/c', 'start', '', url] : [url];
  const opener = spawn(command, args, { stdio: 'ignore', detached: true });
  opener.on('error', () => console.log(`ブラウザで ${url} を開いてください。`));
  opener.unref();
}

try {
  const response = await fetch(`${url}/api/state`, { signal: AbortSignal.timeout(1000) });
  const state = await response.json();
  if (response.ok && state.project && Array.isArray(state.comments) && state.environment) {
    console.log(`すでに起動しています: ${url}`);
    openBrowser();
    process.exit(0);
  }
} catch {}

const child = spawn(process.execPath, [path.join(root, 'server.mjs')], { cwd: root, env, stdio: 'inherit' });
child.on('error', error => { console.error(error.message); process.exit(1); });
child.on('exit', code => process.exit(code ?? 1));
for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => child.kill(signal));
for (let attempt = 0; attempt < 60; attempt++) {
  await new Promise(resolve => setTimeout(resolve, 250));
  if (child.exitCode !== null) break;
  try {
    const response = await fetch(`${url}/api/state`, { signal: AbortSignal.timeout(1500) });
    if (response.ok) { openBrowser(); break; }
  } catch {}
}
