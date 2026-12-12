import fs from 'node:fs/promises';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { spawn } from 'node:child_process';
import { recordDiagnostic } from './diagnostics.mjs';

export class HttpError extends Error {
  constructor(status, message) { super(message); this.status = status; }
}

export function isInside(root, file) {
  const relative = path.relative(root, file);
  return relative === '' || (!relative.startsWith(`..${path.sep}`) && relative !== '..' && !path.isAbsolute(relative));
}

export async function safePath(root, relative, { mustExist = true } = {}) {
  if (typeof relative !== 'string' || relative.includes('\0')) throw new HttpError(400, 'ファイルの指定が不正です。');
  const target = path.resolve(root, relative);
  if (!isInside(root, target)) throw new HttpError(403, 'プロジェクト外のファイルは開けません。');
  let cursor = target;
  for (;;) {
    try {
      const resolved = await fs.realpath(cursor);
      if (!isInside(root, resolved)) throw new HttpError(403, 'プロジェクト外へのリンクは利用できません。');
      break;
    } catch (error) {
      if (error.code !== 'ENOENT') throw error;
      if (mustExist || cursor === root) throw new HttpError(404, 'ファイルが見つかりません。');
      cursor = path.dirname(cursor);
    }
  }
  return target;
}

export async function readJSON(file, fallback) {
  try { return JSON.parse(await fs.readFile(file, 'utf8')); }
  catch (error) { if (error.code === 'ENOENT') return fallback; throw error; }
}

export async function writeJSON(file, value) {
  const temporary = `${file}.${randomUUID()}.tmp`;
  await fs.writeFile(temporary, `${JSON.stringify(value, null, 2)}\n`, { mode: 0o600 });
  await fs.rename(temporary, file);
}

export async function findExecutable(name, extra = []) {
  const candidates = [...extra, ...(process.env.PATH || '').split(path.delimiter).filter(Boolean).map(dir => path.join(dir, name))];
  for (const candidate of candidates) {
    try { await fs.access(candidate, 1); return candidate; } catch { /* next candidate */ }
  }
  return null;
}

const ignored = new Set(['.git', '.latex-review', '.latex-review-app', 'node_modules', '.venv', 'venv', 'dist', '.DS_Store']);
const inputExtensions = new Set(['.tex', '.bib', '.sty', '.cls', '.bst', '.bbx', '.cbx', '.lbx', '.png', '.jpg', '.jpeg', '.pdf', '.eps', '.svg', '.csv', '.dat', '.lua', '.ttf', '.otf']);

export async function listInputs(root) {
  const result = [];
  async function walk(directory, depth) {
    if (depth > 15) return;
    const entries = await fs.readdir(directory, { withFileTypes: true });
    for (const entry of entries) {
      if (ignored.has(entry.name) || entry.isSymbolicLink()) continue;
      const full = path.join(directory, entry.name);
      if (entry.isDirectory()) await walk(full, depth + 1);
      else if (entry.isFile() && (inputExtensions.has(path.extname(entry.name).toLowerCase()) || ['latexmkrc', '.latexmkrc'].includes(entry.name))) {
        result.push(path.relative(root, full));
        if (result.length > 5000) throw new HttpError(400, 'プロジェクト内のファイル数が多すぎます。文書のフォルダを指定してください。');
      }
    }
  }
  await walk(root, 0);
  return result.sort();
}

export async function sourceFingerprint(root, files) {
  const hash = createHash('sha256');
  for (const file of files) {
    const full = await safePath(root, file);
    const stat = await fs.stat(full);
    hash.update(`${file}\0${stat.size}\0${stat.mtimeMs}\n`);
  }
  return hash.digest('hex');
}

export function validateAnchor(input = {}) {
  if (!input || !['text', 'region', 'document'].includes(input.kind)) throw new HttpError(400, 'コメントの対象を選択してください。');
  const anchor = { kind: input.kind, quote: String(input.quote || '').slice(0, 20000), before: String(input.before || '').slice(0, 1000), after: String(input.after || '').slice(0, 1000), buildId: input.buildId ? String(input.buildId) : null };
  if (input.kind === 'document') return { ...anchor, page: null, rects: [] };
  if (!Number.isInteger(input.page) || input.page < 1 || input.page > 100000) throw new HttpError(400, 'PDFのページ番号が不正です。');
  if (!Array.isArray(input.rects) || input.rects.length === 0 || input.rects.length > 500) throw new HttpError(400, 'PDF上の選択範囲が不正です。');
  anchor.page = input.page;
  anchor.rects = input.rects.map(rect => {
    if (!['x', 'y', 'width', 'height'].every(key => Number.isFinite(rect[key])) || rect.x < 0 || rect.y < 0 || rect.width <= 0 || rect.height <= 0 || rect.x + rect.width > 1.002 || rect.y + rect.height > 1.002) throw new HttpError(400, 'PDF上の選択範囲が不正です。');
    return { x: rect.x, y: rect.y, width: rect.width, height: rect.height };
  });
  for (const key of ['pageWidth', 'pageHeight']) if (Number.isFinite(input[key]) && input[key] > 0 && input[key] < 20000) anchor[key] = input[key];
  return anchor;
}

export function normalizedTextWithOffsets(text) {
  let value = '';
  const offsets = [];
  for (let i = 0; i < text.length;) {
    if (text[i] === '%' && text[i - 1] !== '\\') { while (i < text.length && text[i] !== '\n') i++; continue; }
    if (text[i] === '\\') {
      const command = text.slice(i).match(/^\\[A-Za-z@]+\*?/);
      if (command) { i += command[0].length; continue; }
      i++;
      if (i < text.length && /[{}%&#_$]/.test(text[i])) { value += text[i]; offsets.push(i); }
      i++; continue;
    }
    if (!/[\s{}]/u.test(text[i])) { value += text[i]; offsets.push(i); }
    i++;
  }
  return { value, offsets };
}

export function findQuoteMatches(content, quote) {
  const plain = normalizedTextWithOffsets(content);
  // A PDF quote is rendered text: percent signs and backslashes are literal,
  // unlike the LaTeX source normalized above.
  const query = String(quote).replace(/\s/gu, '');
  if (query.length < 3) return [];
  const matches = [];
  let cursor = 0;
  while (matches.length < 20) {
    const index = plain.value.indexOf(query, cursor);
    if (index < 0) break;
    const offset = plain.offsets[index];
    matches.push({ offset, line: content.slice(0, offset).split('\n').length });
    cursor = index + query.length;
  }
  return matches;
}

export function excerptAt(content, line, radius = 5) {
  const lines = content.split('\n');
  const start = Math.max(0, line - 1 - radius);
  return lines.slice(start, Math.min(lines.length, line + radius)).map((text, index) => `${start + index + 1}: ${text}`).join('\n');
}

export function runProcess(command, args, { cwd, input, onLine, onProcess, timeout = 600000, diagnosticRole } = {}) {
  return new Promise((resolve, reject) => {
    const fields = { role: diagnosticRole, process_id: randomUUID() }, started = performance.now();
    const report = (event, extra = {}) => { if (['codex', 'tex'].includes(diagnosticRole)) recordDiagnostic(event, { ...fields, ...extra }); };
    report('process.started');
    let child;
    try { child = spawn(command, args, { cwd, shell: false, detached: process.platform !== 'win32', stdio: ['pipe', 'pipe', 'pipe'] }); }
    catch (error) { report('process.failed', { reason: 'spawn_error', result: 'error', duration_ms: performance.now() - started }); reject(error); return; }
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    onProcess?.(child);
    let stdout = '', stderr = '', buffer = '', settled = false, timedOut = false;
    const timer = setTimeout(() => { timedOut = true; terminateProcess(child); }, timeout);
    child.stdout.on('data', chunk => {
      const text = chunk.toString();
      stdout = (stdout + text).slice(-150000);
      buffer += text;
      const lines = buffer.split('\n'); buffer = lines.pop();
      for (const line of lines) onLine?.(line);
      if (buffer.length > 1000000) buffer = '';
    });
    child.stderr.on('data', chunk => { stderr = (stderr + chunk.toString()).slice(-20000); });
    child.on('error', error => { if (!settled) { settled = true; clearTimeout(timer); report('process.failed', { reason: 'spawn_error', result: 'error', child_pid: child.pid, duration_ms: performance.now() - started }); reject(error); } });
    child.on('close', (code, signal) => {
      if (settled) return;
      settled = true; clearTimeout(timer);
      report('process.exited', { code, signal, child_pid: child.pid, duration_ms: performance.now() - started,
        result: timedOut ? 'timeout' : code === 0 ? 'success' : 'error', ...(timedOut ? { reason: 'timeout' } : {}) });
      if (buffer) onLine?.(buffer);
      resolve({ code, signal, stdout, stderr, timedOut });
    });
    child.stdin.on('error', () => {});
    child.stdin.end(input || '');
  });
}

export function terminateProcess(child) {
  if (!child?.pid) return;
  const kill = signal => { try { if (process.platform === 'win32') child.kill(signal); else process.kill(-child.pid, signal); } catch { /* already exited */ } };
  kill('SIGTERM');
  const timer = setTimeout(() => kill('SIGKILL'), 2500); timer.unref();
}

export function codexPublicEvent(line) {
  let event;
  try { event = JSON.parse(line); } catch { return null; }
  if (event.type === 'thread.started') return { phase: 'Codexが原稿を確認しています', message: 'Codexに修正依頼を送信しました。' };
  if (event.type === 'item.completed' && event.item?.type === 'agent_message' && typeof event.item.text === 'string') return { summary: event.item.text.slice(0, 16000) };
  if (event.type === 'item.started' && event.item?.type === 'command_execution') return { phase: 'Codexが原稿とビルド設定を確認・修正しています' };
  if (event.type === 'item.completed' && event.item?.type === 'file_change') return { phase: 'Codexが原稿を修正しました', message: '原稿ファイルの変更を受け取りました。' };
  if (event.type === 'turn.failed') return { error: String(event.error?.message || 'Codexの処理が失敗しました。').slice(0, 3000) };
  return null;
}
