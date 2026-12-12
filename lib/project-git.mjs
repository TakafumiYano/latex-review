import fs from 'node:fs/promises';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { spawn } from 'node:child_process';
import { HttpError, findExecutable } from './backend.mjs';
import { recordDiagnostic } from './diagnostics.mjs';

const outputLimit = 2 * 1024 * 1024;
const diffLimit = 256 * 1024;
const fileLimit = 5000;
const gitMissing = 'Git が見つかりません。Xcode Command Line Tools または Git をインストールしてください。';
const ignoreMarker = '# LaTeX Review: local state, credentials and generated files';
const ignoreBlock = `${ignoreMarker}
.latex-review/
.latex-review-app/
.DS_Store
node_modules/
.venv/
__pycache__/
.env
.env.*
!.env.example
credentials*.json
secrets*.json
tokens*.json
*.pem
*.key
*.p12
*.pfx
*.keystore
*.aux
*.log
*.out
*.toc
*.lof
*.lot
*.fls
*.fdb_latexmk
*.synctex
*.synctex.gz
*.xdv
*.dvi
*.nav
*.snm
*.vrb
*.bcf
*.blg
*.run.xml
# End LaTeX Review
`;

function environment() {
  // Inherited GIT_DIR / GIT_INDEX_FILE must never redirect an app operation.
  const result = Object.fromEntries(Object.entries(process.env).filter(([key]) => !key.startsWith('GIT_')));
  return { ...result, GIT_TERMINAL_PROMPT: '0', GIT_OPTIONAL_LOCKS: '0', LC_ALL: 'C' };
}

async function run(context, args, { allowFailure = false, limit = outputLimit, truncate = false } = {}) {
  return new Promise((resolve, reject) => {
    const process_id = randomUUID(), started = performance.now();
    recordDiagnostic('process.started', { role: 'git', process_id });
    let stdout = Buffer.alloc(0), stderr = Buffer.alloc(0), exceeded = false, timedOut = false;
    const child = spawn(context.executable, [
      '--literal-pathspecs', '-c', 'core.quotePath=false', '-c', 'color.ui=false',
      '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgSign=false',
      '-c', 'status.renames=false', ...args
    ], { cwd: context.root, env: environment(), stdio: ['ignore', 'pipe', 'pipe'] });
    const timer = setTimeout(() => { timedOut = true; child.kill('SIGKILL'); }, 30000);
    const collect = (buffer, chunk) => {
      if (buffer.length + chunk.length > limit) { exceeded = true; child.kill('SIGKILL'); }
      return Buffer.concat([buffer, chunk.subarray(0, Math.max(0, limit - buffer.length))]);
    };
    child.stdout.on('data', chunk => { stdout = collect(stdout, chunk); });
    child.stderr.on('data', chunk => { stderr = collect(stderr, chunk); });
    let settled = false;
    child.on('error', error => {
      settled = true; clearTimeout(timer);
      recordDiagnostic('process.failed', { role: 'git', process_id, reason: 'spawn_error', result: 'error', duration_ms: performance.now() - started });
      reject(new HttpError(503, error.code === 'ENOENT' ? gitMissing : `Git を起動できません: ${error.message}`));
    });
    child.on('close', (code, signal) => {
      clearTimeout(timer);
      if (settled) return;
      settled = true;
      recordDiagnostic('process.exited', { role: 'git', process_id, code, signal, child_pid: child.pid,
        duration_ms: performance.now() - started, result: timedOut ? 'timeout' : code === 0 ? 'success' : 'error',
        ...(timedOut ? { reason: 'timeout' } : exceeded ? { reason: 'output_limit' } : {}) });
      const result = { code, stdout: stdout.toString('utf8'), stderr: stderr.toString('utf8'), truncated: exceeded };
      if (timedOut) return reject(new HttpError(503, 'Git の処理が時間内に完了しませんでした。外部で実行中の Git 操作を確認してください。'));
      if (exceeded && !truncate) return reject(new HttpError(400, 'Git の出力が多すぎます。原稿のフォルダを個別に管理してください。'));
      if (code !== 0 && !allowFailure && !(truncate && exceeded)) {
        return reject(new HttpError(409, `Git の操作を完了できませんでした。${result.stderr.trim().slice(0, 2000)}`));
      }
      resolve(result);
    });
  });
}

async function lstatOptional(file) {
  try { return await fs.lstat(file); } catch (error) { if (error.code === 'ENOENT') return null; throw error; }
}

function emptyStatus(overrides = {}) {
  return { available: true, initialized: false, blockedReason: null, branch: null, head: null,
    detached: false, clean: true, indexDirty: false, conflicts: false, snapshot: '',
    author: { name: '', email: '' }, changes: [], branches: [], history: [], ...overrides };
}

async function inspect(root) {
  const canonical = await fs.realpath(root);
  const executable = await findExecutable('git', ['/usr/bin/git', '/opt/homebrew/bin/git', '/usr/local/bin/git']);
  const context = { root: canonical, executable };
  if (!executable) return { ...context, status: emptyStatus({ available: false, blockedReason: gitMissing }) };
  const metadata = await lstatOptional(path.join(canonical, '.git'));
  if (metadata && (!metadata.isDirectory() || metadata.isSymbolicLink())) {
    return { ...context, status: emptyStatus({ blockedReason: '.git が外部を参照しています。リンク・worktree・submodule ではなく、独立した原稿フォルダを開いてください。' }) };
  }
  const top = await run(context, ['rev-parse', '--show-toplevel'], { allowFailure: true });
  if (top.code !== 0) {
    if (metadata) return { ...context, status: emptyStatus({ blockedReason: 'Git 管理情報を読み込めません。Git リポジトリの状態を確認してください。' }) };
    // Git on macOS may be an installer stub rather than an available executable.
    if (/xcrun|developer tools|license/i.test(top.stderr)) return { ...context, status: emptyStatus({ available: false, blockedReason: gitMissing }) };
    return { ...context, status: emptyStatus() };
  }
  const topRoot = await fs.realpath(top.stdout.trim());
  if (!metadata || topRoot !== canonical) {
    return { ...context, status: emptyStatus({ blockedReason: 'このフォルダは親フォルダの Git 管理に含まれています。リポジトリ直下の原稿フォルダを開いてください。' }) };
  }
  const gitDirectory = await run(context, ['rev-parse', '--absolute-git-dir']);
  if (await fs.realpath(gitDirectory.stdout.trim()) !== path.join(canonical, '.git') || await lstatOptional(path.join(canonical, '.git', 'commondir'))) {
    return { ...context, status: emptyStatus({ blockedReason: '外部の Git 管理領域を利用するリポジトリは、このアプリでは変更できません。' }) };
  }
  return { ...context, status: null };
}

async function repository(root, { allowUninitialized = false } = {}) {
  const context = await inspect(root);
  if (context.status?.blockedReason) throw new HttpError(context.status.available ? 409 : 503, context.status.blockedReason);
  if (context.status && !allowUninitialized) throw new HttpError(409, '先に「Git 管理を開始」を実行してください。');
  return context;
}

async function assertMetadataSafe(context) {
  // Git writes references, objects, logs and its index. Refuse linked internals too.
  let count = 0;
  async function visit(directory) {
    for (const entry of await fs.readdir(directory, { withFileTypes: true })) {
      if (++count > 100000) throw new HttpError(409, 'Git 管理領域が大きすぎるため、このアプリでは操作できません。');
      if (entry.isSymbolicLink()) throw new HttpError(403, 'Git 管理領域内にリンクがあります。独立したリポジトリを利用してください。');
      if (entry.isDirectory()) await visit(path.join(directory, entry.name));
    }
  }
  await visit(path.join(context.root, '.git'));
}

async function ensureLocalExcludes(context) {
  // Unlike .gitignore, this survives switching to a branch predating app setup.
  const directory = path.join(context.root, '.git', 'info');
  await fs.mkdir(directory, { recursive: true });
  const file = path.join(directory, 'exclude'), info = await lstatOptional(file);
  if (info && (!info.isFile() || info.isSymbolicLink())) throw new HttpError(403, 'Git の除外設定が通常のファイルではありません。');
  if (info?.size > outputLimit) throw new HttpError(400, 'Git の除外設定が大きすぎるため、自動設定できません。');
  const previous = info ? await fs.readFile(file, 'utf8') : '';
  if (previous.includes(ignoreMarker)) return false;
  await fs.writeFile(file, `${previous}${previous && !previous.endsWith('\n') ? '\n' : ''}\n${ignoreBlock}`);
  return true;
}

function pathPolicy(relative) {
  if (typeof relative !== 'string' || !relative || relative.length > 4096 || /[\x00-\x1f\x7f\\]/.test(relative) || path.isAbsolute(relative)) return 'ファイルの指定が不正です。';
  const pieces = relative.split('/');
  if (pieces.some(part => !part || part === '.' || part === '..')) return 'プロジェクト外のパスやディレクトリは指定できません。';
  if (pieces.some(part => ['.git', '.latex-review', '.latex-review-app', 'node_modules', '.venv', '__pycache__'].includes(part))) return 'Git 管理情報・レビュー情報・依存ファイルは記録できません。';
  const basename = pieces.at(-1);
  if (pieces.some(part => part.startsWith('.') && !['.gitignore', '.gitattributes', '.latexmkrc', '.env.example'].includes(part))) return '非公開設定を含む可能性のある隠しファイルは記録できません。';
  if (/^(?:credentials?|secrets?|tokens?|passwords?)(?:[._-]|$)/i.test(basename) || /\.(?:pem|key|p12|pfx|keystore)$/i.test(basename)) return '認証情報を含む可能性のあるファイルは記録できません。';
  if (/\.(?:aux|log|out|toc|lof|lot|fls|fdb_latexmk|synctex(?:\.gz)?|xdv|dvi|nav|snm|vrb|bcf|blg|run\.xml)$/i.test(basename)) return 'LaTeX の一時生成ファイルは記録できません。';
  return null;
}

async function safeFile(root, relative) {
  const reason = pathPolicy(relative);
  if (reason) throw new HttpError(403, `${relative || '(未指定)'}: ${reason}`);
  let cursor = root;
  for (const [index, part] of relative.split('/').entries()) {
    cursor = path.join(cursor, part);
    const info = await lstatOptional(cursor);
    if (!info) return;
    if (info.isSymbolicLink()) throw new HttpError(403, `${relative}: リンク先のファイルは記録・表示できません。`);
    if (index < relative.split('/').length - 1 && !info.isDirectory()) throw new HttpError(400, 'ファイルの指定が不正です。');
    if (index === relative.split('/').length - 1 && !info.isFile()) throw new HttpError(403, `${relative}: 通常のファイルのみ指定できます。`);
  }
}

function parseChanges(raw) {
  const fields = raw.split('\0'), changes = [];
  for (let i = 0; i < fields.length; i++) {
    if (!fields[i]) continue;
    const code = fields[i].slice(0, 2), file = fields[i].slice(3);
    changes.push({ path: file, code, staged: code[0] !== ' ' && code[0] !== '?' });
    if (code.includes('R') || code.includes('C')) i++;
  }
  if (changes.length > fileLimit) throw new HttpError(400, '変更ファイルが多すぎます。原稿のフォルダを個別に管理してください。');
  return changes;
}

async function fingerprintFile(root, relative, digest) {
  // Hash dirty file bytes, not just mtime/size: same-size edits must invalidate a preview.
  const file = path.join(root, relative);
  const info = await lstatOptional(file);
  digest.update(relative).update('\0');
  if (!info) { digest.update('deleted\0'); return; }
  if (info.isSymbolicLink()) { digest.update('symlink\0').update(await fs.readlink(file)); return; }
  if (!info.isFile()) { digest.update('special\0'); return; }
  const stream = (await import('node:fs')).createReadStream(file);
  for await (const chunk of stream) digest.update(chunk);
  digest.update('\0');
}

async function readStatus(context) {
  const values = await Promise.all([
    run(context, ['status', '--porcelain=v1', '-z', '--untracked-files=all']),
    run(context, ['rev-parse', '--verify', 'HEAD'], { allowFailure: true }),
    run(context, ['symbolic-ref', '--quiet', '--short', 'HEAD'], { allowFailure: true }),
    run(context, ['config', '--get', 'user.name'], { allowFailure: true }),
    run(context, ['config', '--get', 'user.email'], { allowFailure: true }),
    run(context, ['for-each-ref', '--format=%(refname:short)', 'refs/heads/'])
  ]);
  const [raw, headValue, branchValue, nameValue, emailValue, branchList] = values;
  const changes = parseChanges(raw.stdout), head = headValue.code === 0 ? headValue.stdout.trim() : null;
  const branch = branchValue.code === 0 ? branchValue.stdout.trim() : null;
  const digest = createHash('sha256').update(context.root).update('\0').update(head || '').update('\0').update(branch || '').update('\0').update(raw.stdout);
  try { digest.update(await fs.readFile(path.join(context.root, '.git', 'index'))); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  for (const change of changes) {
    try { await safeFile(context.root, change.path); change.selectable = true; change.blockedReason = null; }
    catch (error) { change.selectable = false; change.blockedReason = error.message; }
    // Never follow a symlink in a directory component while hashing.
    if (change.selectable) await fingerprintFile(context.root, change.path, digest);
    else digest.update(change.path).update(change.code).update('blocked\0');
  }
  const history = [];
  if (head) {
    const log = await run(context, ['log', '-50', '--format=%H%x00%h%x00%s%x00%an%x00%aI%x00', 'HEAD', '--']);
    const fields = log.stdout.split('\0');
    for (let i = 0; i + 4 < fields.length; i += 5) {
      history.push({ id: fields[i].trim(), shortId: fields[i + 1], message: fields[i + 2], author: fields[i + 3], date: fields[i + 4] });
    }
  }
  return emptyStatus({ initialized: true, branch, head, detached: !branch && !!head,
    clean: changes.length === 0, indexDirty: changes.some(change => change.staged),
    conflicts: changes.some(change => ['DD', 'AU', 'UD', 'UA', 'DU', 'AA', 'UU'].includes(change.code)),
    snapshot: digest.digest('hex'), author: { name: nameValue.stdout.trim(), email: emailValue.stdout.trim() },
    changes, branches: branchList.stdout.trim().split('\n').filter(Boolean), history });
}

export async function gitStatus(root) {
  const context = await inspect(root);
  return context.status || readStatus(context);
}

function validateIdentity(name, email) {
  if (typeof name !== 'string' || !name.trim() || name.length > 120 || /[\x00-\x1f\x7f<>]/.test(name)) throw new HttpError(400, 'コミット作者の名前を入力してください。改行・山括弧は使用できません。');
  if (typeof email !== 'string' || email.length > 254 || !/^[^\s<>@\x00-\x1f]+@[^\s<>@\x00-\x1f]+$/.test(email.trim())) throw new HttpError(400, 'コミット作者のメールアドレスを入力してください。');
  return { name: name.trim(), email: email.trim() };
}

export async function gitInit(root, { name, email } = {}) {
  const context = await repository(root, { allowUninitialized: true });
  const identity = name !== undefined || email !== undefined ? validateIdentity(name, email) : null;
  await safeFile(context.root, '.gitignore');
  const ignoreFile = path.join(context.root, '.gitignore');
  const info = await lstatOptional(ignoreFile);
  if (info?.size > outputLimit) throw new HttpError(400, '.gitignore が大きすぎるため、自動設定できません。');
  const previous = info ? await fs.readFile(ignoreFile, 'utf8') : '';
  if (context.status) await run(context, ['init', '--initial-branch=main']);
  await assertMetadataSafe(context);
  await ensureLocalExcludes(context);
  if (identity) {
    await run(context, ['config', '--local', 'user.name', identity.name]);
    await run(context, ['config', '--local', 'user.email', identity.email]);
  }
  if (!previous.includes(ignoreMarker)) await fs.writeFile(ignoreFile, `${previous}${previous && !previous.endsWith('\n') ? '\n' : ''}\n${ignoreBlock}`);
}

async function checkedSnapshot(context, snapshot, { clean = false } = {}) {
  await assertMetadataSafe(context);
  let status = await readStatus(context);
  if (typeof snapshot !== 'string' || snapshot !== status.snapshot) throw new HttpError(409, '表示後に原稿または Git の状態が変わりました。「更新」を押して差分を確認し直してください。');
  if (await ensureLocalExcludes(context)) {
    const refreshed = await readStatus(context);
    if (refreshed.snapshot !== snapshot) throw new HttpError(409, 'レビュー情報を除外する Git 設定を準備しました。「更新」を押して変更一覧を確認し直してください。');
    status = refreshed;
  }
  if (status.conflicts) throw new HttpError(409, 'Git の競合が残っています。競合を解消してから操作してください。');
  for (const stateFile of ['MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'BISECT_LOG']) {
    if (await lstatOptional(path.join(context.root, '.git', stateFile))) throw new HttpError(409, '別の Git 操作が進行中です。その操作を完了してから利用してください。');
  }
  if (clean && !status.clean) throw new HttpError(409, '未コミットの変更があります。変更をコミットしてからブランチを切り替えてください。');
  return status;
}

export async function gitCommit(root, { message, paths, snapshot } = {}) {
  const context = await repository(root);
  if (typeof message !== 'string' || !message.trim() || message.length > 4000 || message.includes('\0')) throw new HttpError(400, 'コミットの説明を 1〜4000 文字で入力してください。');
  if (!Array.isArray(paths) || paths.length === 0 || paths.length > fileLimit || paths.some(item => typeof item !== 'string')) throw new HttpError(400, '記録する変更ファイルを選択してください。');
  const selected = [...new Set(paths)];
  for (const file of selected) await safeFile(context.root, file);
  const status = await checkedSnapshot(context, snapshot);
  if (status.detached) throw new HttpError(409, '現在はブランチから離れた状態です。先に新しい作業ブランチを作成してからコミットしてください。');
  if (status.indexDirty) throw new HttpError(409, '外部でステージ済みの変更があります。そのコミットまたはステージ解除を外部の Git で完了してから利用してください。ステージ内容は変更していません。');
  if (!status.author.name || !status.author.email) throw new HttpError(409, 'コミット作者が未設定です。Git 設定で名前とメールアドレスを保存してください。');
  validateIdentity(status.author.name, status.author.email);
  if (selected.some(file => !status.changes.some(change => change.path === file && change.selectable))) throw new HttpError(400, '選択したファイルに記録可能な変更がありません。変更一覧を更新してください。');
  await run(context, ['add', '--', ...selected]);
  // --only is essential: another Git client must never have its staged files included.
  try { await run(context, ['commit', '--only', '-m', message.trim(), '--', ...selected]); }
  catch (error) { throw new HttpError(error.status || 409, `${error.message}\n選択した変更がステージに残っている場合があります。原稿の内容は保持されています。`); }
}

async function resolveCommit(context, commit) {
  if (typeof commit !== 'string' || !/^[0-9a-f]{7,64}$/i.test(commit)) throw new HttpError(400, '履歴に表示されたコミットを指定してください。');
  const resolved = await run(context, ['rev-parse', '--verify', `${commit}^{commit}`], { allowFailure: true });
  if (resolved.code !== 0) throw new HttpError(404, '指定したコミットが見つかりません。');
  const reachable = await run(context, ['for-each-ref', `--contains=${resolved.stdout.trim()}`, '--format=%(refname)', 'refs/heads/']);
  const head = await run(context, ['merge-base', '--is-ancestor', resolved.stdout.trim(), 'HEAD'], { allowFailure: true });
  if (!reachable.stdout.trim() && head.code !== 0) throw new HttpError(404, '現在のリポジトリの履歴に含まれるコミットを指定してください。');
  return resolved.stdout.trim();
}

export async function gitDiff(root, { path: file, commit } = {}) {
  const context = await repository(root);
  if (file !== undefined) await safeFile(context.root, file);
  let text = '', truncated = false;
  const append = result => {
    const remaining = diffLimit - Buffer.byteLength(text);
    if (remaining <= 0) { truncated = true; return; }
    const bytes = Buffer.from(result.stdout);
    text += bytes.subarray(0, remaining).toString('utf8');
    truncated ||= result.truncated || bytes.length > remaining;
  };
  const options = { limit: diffLimit, truncate: true };
  if (commit) {
    const id = await resolveCommit(context, commit);
    append(await run(context, ['show', '--format=fuller', '--no-ext-diff', '--no-textconv', '--no-renames', id, '--', ...(file === undefined ? [] : [file])], options));
  } else {
    const status = await readStatus(context);
    const selected = file === undefined ? status.changes.filter(item => item.selectable) : status.changes.filter(item => item.path === file);
    const tracked = selected.filter(item => item.code !== '??').map(item => item.path);
    if (tracked.length) append(await run(context, ['diff', '--no-ext-diff', '--no-textconv', '--no-renames', ...(status.head ? ['HEAD'] : ['--cached']), '--', ...tracked], options));
    for (const change of selected.filter(item => item.code === '??')) {
      if (truncated) break;
      append(await run(context, ['diff', '--no-index', '--no-ext-diff', '--no-textconv', '--', '/dev/null', change.path], { ...options, allowFailure: true }));
    }
  }
  return { text, binary: /Binary files |GIT binary patch/.test(text), truncated };
}

async function validBranch(context, name) {
  if (typeof name !== 'string' || name !== name.trim() || !name || name.length > 200 || name.startsWith('-') || /[\x00-\x20\x7f]|@\{/.test(name)) throw new HttpError(400, 'ブランチ名を正しく入力してください（例: edit/figures）。');
  const result = await run(context, ['check-ref-format', '--branch', name], { allowFailure: true });
  if (result.code !== 0) throw new HttpError(400, 'ブランチ名を正しく入力してください（例: edit/figures）。');
  return name;
}

async function assertMainExists(context, target, mainFile) {
  await safeFile(context.root, mainFile);
  const listing = await run(context, ['ls-tree', '-z', target, '--', mainFile]);
  const entry = listing.stdout.split('\0').find(item => item.slice(item.indexOf('\t') + 1) === mainFile);
  if (!entry || !/^100(?:644|755) blob /.test(entry)) throw new HttpError(409, '切り替え先に現在のメイン LaTeX ファイルがありません。対象の原稿を含む履歴・ブランチを選んでください。');
}

async function assertCheckoutSafe(context, target, currentHead) {
  for (const revision of [...new Set([target, currentHead].filter(Boolean))]) {
    const listing = await run(context, ['ls-tree', '-r', '-z', '--name-only', revision, '--']);
    for (const file of listing.stdout.split('\0').filter(Boolean)) {
      const pieces = file.split('/'), basename = pieces.at(-1);
      const privatePath = pieces.some(part => ['.git', '.latex-review', '.latex-review-app', '.ssh', '.aws'].includes(part) || (part === '.env' || (part.startsWith('.env.') && part !== '.env.example')));
      const secretName = /^(?:credentials?|secrets?|tokens?|passwords?)(?:[._-]|$)/i.test(basename) || /\.(?:pem|key|p12|pfx|keystore)$/i.test(basename);
      if (privatePath || secretName) throw new HttpError(409, `${file}: 現在または切り替え先の履歴にレビュー情報・認証情報が含まれています。これらを追跡対象から外してからブランチを切り替えてください。`);
    }
  }
}

async function assertDetachedHistoryRetained(context, status) {
  if (!status.detached || !status.head) return;
  const branches = await run(context, ['for-each-ref', `--contains=${status.head}`, '--format=%(refname)', 'refs/heads/']);
  if (!branches.stdout.trim()) throw new HttpError(409, '現在のコミットを保持するブランチがありません。先に新しい作業ブランチを作成して、この履歴を残してください。');
}

export async function gitCreateBranch(root, { name, from, snapshot, mainFile } = {}) {
  const context = await repository(root);
  await validBranch(context, name);
  const status = await checkedSnapshot(context, snapshot, { clean: true });
  if (!status.head) throw new HttpError(409, '最初のコミットを作成してからブランチを作成してください。');
  if (status.branches.includes(name)) throw new HttpError(409, '同じ名前のブランチが既に存在します。別の名前を指定してください。');
  const target = from ? await resolveCommit(context, from) : status.head;
  if (target !== status.head) await assertDetachedHistoryRetained(context, status);
  await assertMainExists(context, target, mainFile);
  await assertCheckoutSafe(context, target, status.head);
  await run(context, ['switch', '--no-overwrite-ignore', '-c', name, target]);
}

export async function gitSwitchBranch(root, { branch, snapshot, mainFile } = {}) {
  const context = await repository(root);
  await validBranch(context, branch);
  const status = await checkedSnapshot(context, snapshot, { clean: true });
  await assertDetachedHistoryRetained(context, status);
  if (!status.branches.includes(branch)) throw new HttpError(404, '切り替え先のブランチが見つかりません。');
  await assertMainExists(context, `refs/heads/${branch}`, mainFile);
  await assertCheckoutSafe(context, `refs/heads/${branch}`, status.head);
  await run(context, ['switch', '--no-overwrite-ignore', '--', branch]);
}
