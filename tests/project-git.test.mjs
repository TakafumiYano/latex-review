import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { execFileSync } from 'node:child_process';
import { gitStatus, gitDiff, gitInit, gitCommit, gitCreateBranch, gitSwitchBranch } from '../lib/project-git.mjs';

const mainFile = '原稿 本文.tex';
const author = { name: '原稿 テスト', email: 'author@example.test' };
async function fixture(t, { init = true, commit = false } = {}) {
  const outer = await fs.realpath(await fs.mkdtemp(path.join(os.tmpdir(), 'latex-git-')));
  const root = path.join(outer, '日本語の文書');
  await fs.mkdir(root);
  t.after(() => fs.rm(outer, { recursive: true, force: true }));
  const git = (...args) => execFileSync('/usr/bin/git', ['-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgSign=false', ...args], { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] });
  const write = async (file, content) => { await fs.mkdir(path.dirname(path.join(root, file)), { recursive: true }); await fs.writeFile(path.join(root, file), content); };
  await write(mainFile, '初稿です。\n');
  if (init) await gitInit(root, author);
  const commitAll = async message => {
    const status = await gitStatus(root);
    await gitCommit(root, { message, paths: status.changes.filter(item => item.selectable).map(item => item.path), snapshot: status.snapshot });
    return gitStatus(root);
  };
  if (commit) await commitAll('初稿を保存');
  return { root, outer, git, write, commitAll };
}

test('Git: 日本語ファイル・画像 PDF を初期化・コミット・履歴表示できる', async t => {
  const f = await fixture(t, { init: false });
  assert.equal((await gitStatus(f.root)).initialized, false);
  await f.write('.gitignore', '# 元の設定\ncustom.tmp');
  await f.write('images/図 1.pdf', '%PDF-image\n');
  await f.write('.latex-review/comments.json', 'PRIVATE COMMENTS');
  await f.write('.env', 'PRIVATE SECRET');
  await f.write('main.aux', 'build output');
  await gitInit(f.root, author);
  const status = await gitStatus(f.root);
  assert.equal(status.branch, 'main'); assert.deepEqual(status.author, author);
  assert.deepEqual(status.changes.map(item => item.path).sort(), ['.gitignore', 'images/図 1.pdf', mainFile].sort());
  const ignore = await fs.readFile(path.join(f.root, '.gitignore'), 'utf8');
  assert.ok(ignore.startsWith('# 元の設定\ncustom.tmp\n'));
  assert.equal(ignore.includes('*.pdf'), false);
  const first = await f.commitAll('日本語の初稿と図を保存');
  assert.equal(first.clean, true); assert.equal(first.history.length, 1);
  assert.equal(first.history[0].message, '日本語の初稿と図を保存');
  assert.equal(first.history[0].author, author.name);
  assert.equal(f.git('show', `HEAD:images/図 1.pdf`), '%PDF-image\n');
  assert.match((await gitDiff(f.root, { commit: first.head, path: mainFile })).text, /\+初稿です。/);
  const ignoreBefore = await fs.readFile(path.join(f.root, '.gitignore'));
  await gitInit(f.root, { name: '次の作者', email: 'next@example.test' });
  assert.deepEqual(await fs.readFile(path.join(f.root, '.gitignore')), ignoreBefore);
  assert.equal(f.git('config', '--local', 'user.name').trim(), '次の作者');
});

test('Git: 選択したファイルだけを記録し、残りの編集は保持する', async t => {
  const f = await fixture(t, { commit: true });
  await f.write(mainFile, '更新後の本文です。\n');
  await f.write('あとで記録.tex', '残す変更\n');
  const status = await gitStatus(f.root);
  assert.match((await gitDiff(f.root, { path: mainFile })).text, /\+更新後の本文です。/);
  assert.match((await gitDiff(f.root, { path: 'あとで記録.tex' })).text, /\+残す変更/);
  await gitCommit(f.root, { message: '本文を修正', paths: [mainFile], snapshot: status.snapshot });
  const result = await gitStatus(f.root);
  assert.equal(result.indexDirty, false); assert.equal(result.history.length, 2);
  assert.deepEqual(result.changes.map(item => item.path), ['あとで記録.tex']);
  assert.equal(f.git('show', `HEAD:${mainFile}`), '更新後の本文です。\n');
  assert.equal(await fs.readFile(path.join(f.root, 'あとで記録.tex'), 'utf8'), '残す変更\n');
});

test('Git: 外部のステージ内容を含めず、変更せずに停止する', async t => {
  const f = await fixture(t, { commit: true });
  await f.write('外部.tex', '別の Git でステージ済み'); f.git('add', '--', '外部.tex');
  await f.write(mainFile, '新しい本文');
  const status = await gitStatus(f.root), index = await fs.readFile(path.join(f.root, '.git/index'));
  assert.equal(status.indexDirty, true);
  await assert.rejects(gitCommit(f.root, { message: '本文だけ', paths: [mainFile], snapshot: status.snapshot }), error => error.status === 409 && /ステージ済み/.test(error.message));
  assert.deepEqual(await fs.readFile(path.join(f.root, '.git/index')), index);
  assert.equal((await gitStatus(f.root)).head, status.head);
});

test('Git: 同じ長さ・mtime の編集でも古い確認画面からコミットできない', async t => {
  const f = await fixture(t, { commit: true });
  await f.write(mainFile, 'before\n');
  const status = await gitStatus(f.root), stat = await fs.stat(path.join(f.root, mainFile));
  await f.write(mainFile, 'after!\n'); await fs.utimes(path.join(f.root, mainFile), stat.atime, stat.mtime);
  assert.notEqual((await gitStatus(f.root)).snapshot, status.snapshot);
  await assert.rejects(gitCommit(f.root, { message: '古い確認', paths: [mainFile], snapshot: status.snapshot }), error => error.status === 409 && /表示後/.test(error.message));
  assert.equal((await gitStatus(f.root)).indexDirty, false);
});

test('Git: 親リポジトリ・linked worktree・Git ディレクトリのリンクを拒否する', async t => {
  const f = await fixture(t, { commit: true });
  const child = path.join(f.root, 'subfolder'); await fs.mkdir(child);
  assert.match((await gitStatus(child)).blockedReason, /親フォルダ/);
  await assert.rejects(gitInit(child, author), error => error.status === 409);
  await assert.rejects(fs.stat(path.join(child, '.git')), { code: 'ENOENT' });
  const linked = path.join(f.outer, 'linked'); f.git('worktree', 'add', '-b', 'linked', linked);
  assert.match((await gitStatus(linked)).blockedReason, /worktree/);
  await assert.rejects(gitInit(linked, author), error => error.status === 409);
  const symlink = path.join(f.outer, 'symbolic'); await fs.mkdir(symlink);
  await fs.symlink(path.join(f.root, '.git'), path.join(symlink, '.git'));
  assert.match((await gitStatus(symlink)).blockedReason, /外部/);
});

test('Git: 未コミット変更を保護し、履歴から新しいブランチで作業を再開する', async t => {
  const f = await fixture(t, { commit: true }); const original = await gitStatus(f.root);
  await f.write(mainFile, '変更した新稿\n'); let status = await gitStatus(f.root);
  await assert.rejects(gitCreateBranch(f.root, { name: 'edit/dirty', snapshot: status.snapshot, mainFile }), error => error.status === 409 && /未コミット/.test(error.message));
  await f.commitAll('本文更新'); status = await gitStatus(f.root);
  await gitCreateBranch(f.root, { name: 'edit/過去の検討', from: original.head, snapshot: status.snapshot, mainFile });
  status = await gitStatus(f.root);
  assert.equal(status.branch, 'edit/過去の検討'); assert.equal(status.head, original.head);
  assert.equal(await fs.readFile(path.join(f.root, mainFile), 'utf8'), '初稿です。\n');
  await gitSwitchBranch(f.root, { branch: 'main', snapshot: status.snapshot, mainFile });
  assert.equal(await fs.readFile(path.join(f.root, mainFile), 'utf8'), '変更した新稿\n');
  await f.write('untracked.tex', '未追跡の原稿'); status = await gitStatus(f.root);
  await assert.rejects(gitSwitchBranch(f.root, { branch: 'edit/過去の検討', snapshot: status.snapshot, mainFile }), /未コミット/);
});

test('Git: メイン原稿のない履歴・不正なブランチ名に切り替えない', async t => {
  const f = await fixture(t, { commit: true });
  f.git('checkout', '--orphan', 'empty'); f.git('rm', '-rf', '.');
  f.git('commit', '--allow-empty', '-m', 'Empty'); const missing = f.git('rev-parse', 'HEAD').trim();
  f.git('checkout', 'main');
  const status = await gitStatus(f.root);
  for (const name of ['-b', '../escape', 'x..y', '@{-1}', 'new\nbranch']) {
    await assert.rejects(gitCreateBranch(f.root, { name, snapshot: status.snapshot, mainFile }), error => error.status === 400);
  }
  await assert.rejects(gitCreateBranch(f.root, { name: 'from-empty', from: missing, snapshot: status.snapshot, mainFile }), /メイン LaTeX/);
  await assert.rejects(gitSwitchBranch(f.root, { branch: 'empty', snapshot: status.snapshot, mainFile }), /メイン LaTeX/);
  assert.equal((await gitStatus(f.root)).branch, 'main');
});

test('Git: pathspec を文字どおり扱い、秘密情報・外部リンク・パス逸脱を拒否する', async t => {
  const f = await fixture(t, { commit: true });
  const literal = ':(glob)*.tex'; await f.write(literal, 'literal'); await f.write('other.tex', 'other');
  let status = await gitStatus(f.root);
  await gitCommit(f.root, { message: 'Literal filename', paths: [literal], snapshot: status.snapshot });
  assert.equal(f.git('show', `HEAD:${literal}`), 'literal');
  assert.equal((await gitStatus(f.root)).changes.some(item => item.path === 'other.tex'), true);
  await f.write('.env', 'secret'); await fs.writeFile(path.join(f.outer, 'outside.tex'), 'outside');
  await fs.symlink(path.join(f.outer, 'outside.tex'), path.join(f.root, 'linked.tex'));
  await fs.symlink(f.outer, path.join(f.root, 'linked-directory'));
  status = await gitStatus(f.root);
  assert.equal(status.changes.find(item => item.path === 'linked.tex').selectable, false);
  for (const file of ['../outside.tex', '/tmp/outside.tex', '.env', '.git/config', '.latex-review/comments.json', 'linked.tex', 'linked-directory/outside.tex', 'images/../other.tex']) {
    await assert.rejects(gitCommit(f.root, { message: 'unsafe', paths: [file], snapshot: status.snapshot }), error => error.status === 403);
    await assert.rejects(gitDiff(f.root, { path: file }), error => error.status === 403);
  }
  assert.equal(await fs.readFile(path.join(f.outer, 'outside.tex'), 'utf8'), 'outside');
});

test('Git: 削除コミットとバイナリ・大きい差分を表示する', async t => {
  const f = await fixture(t, { commit: true });
  await f.write('figure.png', Buffer.from([137, 0, 1, 0, 2, 0, 3]));
  assert.equal((await gitDiff(f.root, { path: 'figure.png' })).binary, true);
  await f.write('large.tex', 'a'.repeat(300000));
  const huge = await gitDiff(f.root, { path: 'large.tex' });
  assert.equal(huge.truncated, true); assert.ok(Buffer.byteLength(huge.text) <= 256 * 1024);
  await f.commitAll('図と長い本文');
  await fs.unlink(path.join(f.root, 'large.tex')); const status = await gitStatus(f.root);
  await gitCommit(f.root, { message: '補助原稿を削除', paths: ['large.tex'], snapshot: status.snapshot });
  assert.equal((await gitStatus(f.root)).clean, true);
  assert.equal(f.git('ls-tree', '--name-only', 'HEAD', '--', 'large.tex'), '');
});

test('Git: 作者未設定と内部 index リンクを明示し、Git 操作は行わない', async t => {
  const f = await fixture(t, { commit: true });
  f.git('config', '--local', 'user.name', ''); f.git('config', '--local', 'user.email', '');
  await f.write(mainFile, '更新'); let status = await gitStatus(f.root);
  await assert.rejects(gitCommit(f.root, { message: 'author missing', paths: [mainFile], snapshot: status.snapshot }), /作者が未設定/);
  await gitInit(f.root, author); status = await gitStatus(f.root);
  const index = path.join(f.root, '.git/index'), outside = path.join(f.outer, 'saved-index');
  await fs.rename(index, outside); await fs.symlink(outside, index);
  const before = await fs.readFile(outside);
  await assert.rejects(gitCommit(f.root, { message: 'index link', paths: [mainFile], snapshot: status.snapshot }), /管理領域内にリンク/);
  assert.deepEqual(await fs.readFile(outside), before);
});

test('Git: ブランチ切替で既存のレビュー情報・無視されたファイルを上書きしない', async t => {
  const f = await fixture(t, { commit: true });
  f.git('checkout', '-b', 'unsafe'); await f.write('.latex-review/comments.json', 'old comments');
  f.git('add', '-f', '--', '.latex-review/comments.json'); f.git('commit', '-m', 'Previously tracked comments');
  f.git('checkout', 'main'); await f.write('.latex-review/comments.json', 'current comments');
  let status = await gitStatus(f.root);
  await assert.rejects(gitSwitchBranch(f.root, { branch: 'unsafe', snapshot: status.snapshot, mainFile }), /レビュー情報/);
  assert.equal(await fs.readFile(path.join(f.root, '.latex-review/comments.json'), 'utf8'), 'current comments');
  f.git('checkout', '-b', 'ignored-asset'); await f.write('scratch.aux', 'old asset');
  f.git('add', '-f', '--', 'scratch.aux'); f.git('commit', '-m', 'Historical generated file');
  f.git('checkout', 'main'); await f.write('scratch.aux', 'current generated output');
  status = await gitStatus(f.root);
  await assert.rejects(gitSwitchBranch(f.root, { branch: 'ignored-asset', snapshot: status.snapshot, mainFile }), error => error.status === 409);
  assert.equal(await fs.readFile(path.join(f.root, 'scratch.aux'), 'utf8'), 'current generated output');
});

test('Git: アプリ設定前のブランチでもローカル除外を維持し元のブランチへ戻れる', async t => {
  const f = await fixture(t, { init: false });
  f.git('init', '-b', 'legacy'); f.git('config', 'user.name', author.name); f.git('config', 'user.email', author.email);
  f.git('add', '--', mainFile); f.git('commit', '-m', 'Before app setup');
  await fs.writeFile(path.join(f.root, '.git/info/exclude'), '# Local exclusions\nprivate-notes.txt\n');
  f.git('checkout', '-b', 'main'); await gitInit(f.root, author); await f.commitAll('App setup');
  await f.write('.latex-review/comments.json', 'current comments');
  await f.write('private-notes.txt', 'Local information');
  let status = await gitStatus(f.root);
  await gitSwitchBranch(f.root, { branch: 'legacy', snapshot: status.snapshot, mainFile });
  status = await gitStatus(f.root); assert.equal(status.clean, true);
  assert.match(await fs.readFile(path.join(f.root, '.git/info/exclude'), 'utf8'), /^# Local exclusions\nprivate-notes.txt\n/);
  await gitSwitchBranch(f.root, { branch: 'main', snapshot: status.snapshot, mainFile });
  assert.equal(await fs.readFile(path.join(f.root, '.latex-review/comments.json'), 'utf8'), 'current comments');
});

test('Git: detached HEAD の編集履歴を作業ブランチ作成で保護する', async t => {
  const f = await fixture(t, { commit: true });
  f.git('checkout', '--detach', 'HEAD'); await f.write(mainFile, '新たな検討\n');
  let status = await gitStatus(f.root);
  await assert.rejects(gitCommit(f.root, { message: 'Detached edit', paths: [mainFile], snapshot: status.snapshot }), /新しい作業ブランチ/);
  assert.equal((await gitStatus(f.root)).indexDirty, false);
  f.git('add', '--', mainFile); f.git('commit', '-m', 'External detached edit');
  status = await gitStatus(f.root); const detachedHead = status.head;
  await assert.rejects(gitSwitchBranch(f.root, { branch: 'main', snapshot: status.snapshot, mainFile }), /保持するブランチがありません/);
  await assert.rejects(gitCreateBranch(f.root, { name: 'edit/other-history', from: f.git('rev-parse', 'main').trim(), snapshot: status.snapshot, mainFile }), /保持するブランチがありません/);
  await gitCreateBranch(f.root, { name: 'edit/preserved', snapshot: status.snapshot, mainFile });
  status = await gitStatus(f.root); assert.equal(status.branch, 'edit/preserved'); assert.equal(status.head, detachedHead);
  await gitSwitchBranch(f.root, { branch: 'main', snapshot: status.snapshot, mainFile });
  assert.match((await gitDiff(f.root, { commit: detachedHead })).text, /External detached edit/);
});
