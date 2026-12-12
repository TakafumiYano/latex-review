import fs from 'node:fs/promises';
import { constants } from 'node:fs';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { deflateRawSync } from 'node:zlib';
import { HttpError, isInside } from './backend.mjs';

const MAX_FILES = 5000;
const MAX_BYTES = 256 * 1024 * 1024;
const ignoredDirectories = new Set(['node_modules', 'venv', '__pycache__']);
const generatedExtensions = new Set(['.aux', '.log', '.out', '.toc', '.lof', '.lot', '.fls', '.fdb_latexmk', '.synctex', '.gz', '.zip', '.tar', '.7z', '.rar', '.dvi', '.xdv', '.blg', '.bcf', '.nav', '.snm', '.vrb', '.bak', '.tmp', '.swp', '.pyc']);
const kinds = new Map([
  ...['.tex'].map(ext => [ext, '原稿']),
  ...['.bib', '.bbl'].map(ext => [ext, '参考文献']),
  ...['.sty', '.cls', '.bst', '.bbx', '.cbx', '.lbx', '.def', '.clo', '.fd'].map(ext => [ext, 'スタイル']),
  ...['.png', '.jpg', '.jpeg', '.pdf', '.eps', '.svg', '.tif', '.tiff', '.webp', '.gif', '.tikz', '.pgf'].map(ext => [ext, '画像']),
  ...['.ttf', '.otf', '.tfm', '.vf', '.pfb', '.map', '.enc'].map(ext => [ext, 'フォント']),
  ...['.csv', '.dat', '.tsv', '.table'].map(ext => [ext, 'データ']),
  ['.lua', '組版設定']
]);
const changed = () => new HttpError(409, '原稿またはPDFが変更されました。PDFを更新し、共有するファイルを確認し直してください。');
const limitError = () => new HttpError(413, '共有用ZIPは5,000ファイル・合計256MBまでです。対象の文書フォルダを小さくしてください。');
const digest = data => createHash('sha256').update(data).digest('hex');
const sameStat = (a, b) => a.dev === b.dev && a.ino === b.ino && a.size === b.size && a.mtimeMs === b.mtimeMs && a.ctimeMs === b.ctimeMs;

function validRelative(relative) {
  return typeof relative === 'string' && relative.length > 0 && !path.isAbsolute(relative) &&
    !/[\\\x00-\x1f\x7f]/.test(relative) && relative.split('/').every(part => part && part !== '.' && part !== '..');
}

// Check every component, including intermediate directories. A final O_NOFOLLOW
// alone would still follow a directory exchanged for a symbolic link.
async function checkedPath(root, relative) {
  if (!validRelative(relative)) throw new HttpError(400, '共有ファイルのパスが不正です。');
  let full = root;
  const parts = relative.split('/');
  for (let index = 0; index < parts.length; index++) {
    full = path.join(full, parts[index]);
    const stat = await fs.lstat(full);
    if (stat.isSymbolicLink() || (index < parts.length - 1 ? !stat.isDirectory() : !stat.isFile())) throw changed();
  }
  if (!isInside(root, await fs.realpath(full))) throw changed();
  return { full, stat: await fs.lstat(full) };
}

async function readChecked(root, relative, expected) {
  let handle;
  try {
    const initial = await checkedPath(root, relative);
    if (initial.stat.size > MAX_BYTES) throw limitError();
    handle = await fs.open(initial.full, constants.O_RDONLY | constants.O_NOFOLLOW);
    const before = await handle.stat();
    if (!before.isFile() || !sameStat(initial.stat, before)) throw changed();
    const data = await handle.readFile();
    const after = await handle.stat();
    const final = await checkedPath(root, relative);
    if (!sameStat(before, after) || !sameStat(after, final.stat) || data.length !== after.size) throw changed();
    const sha256 = digest(data);
    if (expected && (expected.sha256 !== sha256 || !sameStat(expected.stat, after))) throw changed();
    return { data, sha256, stat: after };
  } catch (error) {
    if (error instanceof HttpError) throw error;
    if (['ENOENT', 'ENOTDIR', 'ELOOP'].includes(error.code)) throw changed();
    throw error;
  } finally { await handle?.close(); }
}

function ignoredFile(name) {
  const lower = name.toLowerCase();
  if (name.startsWith('.') && name !== '.latexmkrc') return true;
  if (generatedExtensions.has(path.extname(lower)) || /\.run\.xml$|~$/.test(lower)) return true;
  return /^(?:credentials?|secrets?|tokens?|passwords?)(?:[._-]|$)/i.test(name) || /\.(?:pem|key|p12|pfx|keystore)$/i.test(name);
}

function kindOf(relative) {
  if (['latexmkrc', '.latexmkrc', 'tectonic.toml'].includes(path.basename(relative).toLowerCase())) return '組版設定';
  return kinds.get(path.extname(relative).toLowerCase()) || '補助ファイル';
}

export async function prepareProjectExport({ project, engine, validate }) {
  await validate();
  const candidates = [], warnings = ['プロジェクト内の未使用ファイルも候補に含まれます。共有するファイルを確認してください。'];
  let symlinks = 0, bytes = 0;
  async function walk(directory, depth = 0) {
    if (depth > 15) throw new HttpError(400, 'フォルダの階層が深すぎます。対象の文書フォルダを小さくしてください。');
    for (const entry of await fs.readdir(directory, { withFileTypes: true })) {
      const full = path.join(directory, entry.name);
      if (entry.isSymbolicLink()) { symlinks++; continue; }
      if (entry.isDirectory()) {
        if (!entry.name.startsWith('.') && !ignoredDirectories.has(entry.name.toLowerCase())) await walk(full, depth + 1);
      } else if (entry.isFile() && !ignoredFile(entry.name)) {
        const relative = path.relative(project.root, full).split(path.sep).join('/');
        if (!validRelative(relative)) { warnings.push('共有できない名前のファイルを除外しました。'); continue; }
        const item = await readChecked(project.root, relative);
        bytes += item.data.length;
        if (bytes > MAX_BYTES || candidates.length >= MAX_FILES) throw limitError();
        const kind = kindOf(relative);
        candidates.push({ path: relative, size: item.data.length, kind, selected: kind !== '補助ファイル', required: relative === project.mainFile, sha256: item.sha256, stat: item.stat });
      }
    }
  }
  await walk(project.root);
  candidates.sort((a, b) => a.path.localeCompare(b.path, 'ja'));
  const main = candidates.find(file => file.required);
  if (!main) throw new HttpError(400, 'メイン原稿を共有対象にできません。隠しフォルダやリンクの外に文書を置いてください。');
  main.selected = true;
  const pdf = await readChecked(project.root, project.build.pdfFile);
  if (bytes + pdf.data.length > MAX_BYTES) throw limitError();
  if (symlinks) warnings.push(`リンクされたファイル・フォルダ${symlinks}件を除外しました。必要なファイルは文書フォルダにコピーしてから確認し直してください。`);
  await validate();
  const projectName = path.basename(project.root);
  const manifest = {
    id: randomUUID(), projectName, mainFile: project.mainFile, engine, buildId: project.build.id,
    suggestedFilename: `${projectName.replace(/[\\/:*?"<>|\x00-\x1f\x7f]/g, '_') || 'latex-project'}-share.zip`,
    files: candidates.map(({ sha256, stat, ...file }) => file),
    totalBytes: candidates.filter(file => file.selected).reduce((sum, file) => sum + file.size, pdf.data.length),
    pdf: { name: path.basename(project.build.pdfFile), size: pdf.data.length }, warnings: [...new Set(warnings)]
  };
  return { manifest, candidates, pdf: { relative: project.build.pdfFile, sha256: pdf.sha256, stat: pdf.stat }, project, build: project.build };
}

const crcTable = Uint32Array.from({ length: 256 }, (_, index) => {
  let value = index;
  for (let bit = 0; bit < 8; bit++) value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
  return value >>> 0;
});
function crc32(data) {
  let value = 0xffffffff;
  for (const byte of data) value = crcTable[(value ^ byte) & 255] ^ (value >>> 8);
  return (value ^ 0xffffffff) >>> 0;
}

// ZIP32, with UTF-8 filenames. The explicit size limits keep all offsets and
// counts below ZIP64 boundaries. Entries contain regular files only.
function makeZIP(entries) {
  const local = [], central = [];
  let offset = 0;
  for (const { name, data } of entries) {
    const filename = Buffer.from(name, 'utf8');
    if (filename.length > 65535) throw new HttpError(400, '共有ファイル名が長すぎます。');
    const compressed = deflateRawSync(data, { level: 6 }), crc = crc32(data);
    const header = Buffer.alloc(30);
    header.writeUInt32LE(0x04034b50, 0); header.writeUInt16LE(20, 4); header.writeUInt16LE(0x800, 6); header.writeUInt16LE(8, 8);
    header.writeUInt16LE(33, 12); header.writeUInt32LE(crc, 14); header.writeUInt32LE(compressed.length, 18); header.writeUInt32LE(data.length, 22); header.writeUInt16LE(filename.length, 26);
    local.push(header, filename, compressed);
    const record = Buffer.alloc(46);
    record.writeUInt32LE(0x02014b50, 0); record.writeUInt16LE(20, 4); record.writeUInt16LE(20, 6); record.writeUInt16LE(0x800, 8); record.writeUInt16LE(8, 10);
    record.writeUInt16LE(33, 14); record.writeUInt32LE(crc, 16); record.writeUInt32LE(compressed.length, 20); record.writeUInt32LE(data.length, 24); record.writeUInt16LE(filename.length, 28); record.writeUInt32LE(offset, 42);
    central.push(record, filename);
    offset += header.length + filename.length + compressed.length;
  }
  const centralSize = central.reduce((sum, block) => sum + block.length, 0), end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0); end.writeUInt16LE(entries.length, 8); end.writeUInt16LE(entries.length, 10); end.writeUInt32LE(centralSize, 12); end.writeUInt32LE(offset, 16);
  return Buffer.concat([...local, ...central, end]);
}

function readme(snapshot, selected) {
  const { manifest } = snapshot;
  const shellName = `'${manifest.mainFile.replaceAll("'", "'\\''")}'`;
  const hasConfig = selected.some(file => ['latexmkrc', '.latexmkrc'].includes(file.path));
  const command = manifest.engine === 'tectonic'
    ? `tectonic --synctex ${shellName}`
    : `latexmk ${hasConfig ? '' : '-pdf '}-synctex=1 -interaction=nonstopmode -halt-on-error ${shellName}`;
  const editing = manifest.mainFile.includes('/')
    ? `2. sourceフォルダを作業場所にし、${manifest.mainFile} をLaTeXエディタで編集します。下のコマンドもsourceフォルダで実行します。`
    : `2. LaTeX Reviewで source/${manifest.mainFile} を開くか、お使いのLaTeXエディタで編集します。`;
  return Buffer.from([
    'LaTeX原稿の共有パッケージ', '',
    `文書: ${manifest.projectName}`, `メイン原稿: source/${manifest.mainFile}`, `コンパイラ: ${manifest.engine}`, '',
    '内容', '- source/: 選択された原稿・図・文献・スタイル等。相対的なフォルダ構成を保持しています。',
    `- preview/${manifest.pdf.name}: 書き出し時点の組版済みPDF。アプリ内のレビューコメントは含みません。`, '',
    '編集・PDF生成', '1. ZIP全体を展開してください。', editing,
    '3. ターミナルではsourceフォルダに移動して、次のコマンドを実行します。', '', `   ${command}`, '',
    'このパッケージにはTeX環境やシステムフォント、Codexの認証情報を含めていません。',
    '使用するTeXパッケージ・フォントを受け取り側でも用意してください。Tectonicは初回にパッケージを取得する場合があります。',
    '本アプリからCodexで改稿する場合は、受け取り側のCodex利用環境とログインが必要です。', '',
    `原稿フォルダの候補${manifest.files.length}件中、${selected.length}件を同梱しました。`,
    'フォルダ外のファイル、リンク先、アプリ内コメント、一時ビルドは同梱していません。',
    '独自マクロや外部依存によっては追加のファイル・設定が必要です。', '',
    '同梱ファイル', ...selected.map(file => `- source/${file.path}`), ''
  ].join('\n'), 'utf8');
}

export async function createProjectArchive(snapshot, paths, { validate }) {
  if (!Array.isArray(paths) || !paths.length || paths.length > MAX_FILES || paths.some(file => !validRelative(file))) throw new HttpError(400, '共有するファイルを選んでください。');
  const byPath = new Map(snapshot.candidates.map(file => [file.path, file]));
  if (new Set(paths).size !== paths.length || paths.some(file => !byPath.has(file))) throw new HttpError(400, '確認した一覧にないファイルは共有できません。');
  if (!paths.includes(snapshot.manifest.mainFile)) throw new HttpError(400, 'メイン原稿は共有対象から外せません。');
  await validate();
  const selected = snapshot.candidates.filter(file => paths.includes(file.path)), entries = [];
  let bytes = 0;
  // Check even unselected candidates, so the confirmation always describes the
  // same source snapshot. Only selected bytes enter the archive.
  const selectedPaths = new Set(paths);
  for (const file of snapshot.candidates) {
    const current = await readChecked(snapshot.project.root, file.path, file);
    if (selectedPaths.has(file.path)) {
      bytes += current.data.length;
      if (bytes > MAX_BYTES) throw limitError();
      entries.push({ name: `source/${file.path}`, data: current.data });
    }
  }
  const pdf = await readChecked(snapshot.project.root, snapshot.pdf.relative, snapshot.pdf);
  if (bytes + pdf.data.length > MAX_BYTES) throw limitError();
  entries.push({ name: `preview/${snapshot.manifest.pdf.name}`, data: pdf.data });
  entries.push({ name: 'README.txt', data: readme(snapshot, selected) });
  await validate();
  const data = makeZIP(entries);
  await validate();
  return data;
}
