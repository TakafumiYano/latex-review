import { readFile, realpath, stat } from 'node:fs/promises';
import path from 'node:path';
import { gunzipSync } from 'node:zlib';

// A conservative fallback for installations without the official synctex CLI.
// It returns a nearby source LINE, never an exact character range.
// Format and coordinate conversion reference:
// https://github.com/jlaurens/synctex/blob/main/synctex_parser.c
// The official parser is preferred: forms and post-processing transformations
// deliberately return no result here rather than guessing their coordinates.
const SP_PER_PDF_POINT = 65781.76;
const MAX_FILE_SIZE = 32 * 1024 * 1024;
const MAX_EXPANDED_SIZE = 64 * 1024 * 1024;

function within(root, target) {
  const relative = path.relative(root, target);
  return relative !== '..' && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative);
}

function parse(text, requestedPage) {
  const lines = text.split(/\r?\n/);
  if (lines[0] !== 'SyncTeX Version:1') return null;
  const contentIndex = lines.indexOf('Content:');
  const postambleIndex = lines.indexOf('Postamble:');
  if (contentIndex < 0 || postambleIndex <= contentIndex) return null;
  // Form coordinates are local to the form. Do not mix them with page positions.
  if (lines.some(line => /^(?:<\d|f\d)/.test(line))) return null;
  const postscriptIndex = lines.findIndex(line => /^Post scriptum:$/i.test(line));
  if (postscriptIndex >= 0 && lines.slice(postscriptIndex + 1).some(line => /^(?:Magnification|[XY] Offset):/.test(line))) return null;

  const header = new Map();
  const inputs = new Map();
  for (const line of lines) {
    const input = /^Input:(\d+):(.*)$/.exec(line);
    if (input && input[2]) inputs.set(Number(input[1]), input[2]);
  }
  for (const line of lines.slice(0, contentIndex)) {
    const item = /^(Magnification|Unit|X Offset|Y Offset):(-?\d+)$/.exec(line);
    if (item) header.set(item[1], Number(item[2]));
  }
  const unit = header.get('Unit');
  const magnification = header.get('Magnification');
  const offsetX = header.get('X Offset');
  const offsetY = header.get('Y Offset');
  if (!(unit > 0 && magnification > 0) || !Number.isFinite(offsetX) || !Number.isFinite(offsetY)) return null;
  const scale = unit / SP_PER_PDF_POINT * magnification / 1000;
  // Preamble offsets use the base unit, without the magnification multiplier.
  const dx = offsetX * unit / SP_PER_PDF_POINT;
  const dy = offsetY * unit / SP_PER_PDF_POINT;
  const records = [];
  const stack = [];
  let currentPage = 0;
  let previousY = null;
  let completedPage = false;

  for (const line of lines.slice(contentIndex + 1, postambleIndex)) {
    const sheet = /^\{(\d+)$/.exec(line);
    if (sheet) {
      currentPage = Number(sheet[1]);
      stack.length = 0;
      continue;
    }
    if (/^\}\d*$/.test(line)) {
      if (currentPage === requestedPage) completedPage = true;
      currentPage = 0;
      stack.length = 0;
      continue;
    }
    if (line === ')' || line === ']') {
      const closed = stack.pop();
      // External graphics can be represented by a large, empty hbox whose
      // bounds exactly cover the image. Keep only these leaf boxes: a large
      // container with children can point to an unrelated paragraph end.
      if (line === ')' && closed?.type === '(' && !closed.hasChildren &&
          currentPage === requestedPage && closed.line > 0 && closed.width > 0 &&
          closed.height + closed.depth >= 100) {
        records.push(closed);
      }
      continue;
    }
    // Treat unknown substantive records as children as well. Unsupported
    // contents must not accidentally make a container look like a leaf.
    if (stack.length && line && !line.startsWith('!') && !line.startsWith('Input:')) {
      stack.at(-1).hasChildren = true;
    }
    const match = /^([\[(vhxgk$r])\s*(\d+),(\d+)(?:,(-?\d+))?:(-?\d+),(-?\d+|=)(?::(-?\d+)(?:,(-?\d+),(-?\d+))?)?$/.exec(line);
    if (!match) continue;
    const rawY = match[6] === '=' ? previousY : Number(match[6]);
    if (match[6] !== '=') previousY = rawY;
    if (rawY == null) continue;
    const type = match[1];
    const record = {
      type, tag: Number(match[2]), line: Number(match[3]),
      column: match[4] ? Number(match[4]) : undefined,
      x: Number(match[5]) * scale + dx, y: rawY * scale + dy,
      width: Number(match[7] || 0) * scale,
      height: Number(match[8] || 0) * scale,
      depth: Number(match[9] || 0) * scale,
      hasChildren: false,
    };
    const parent = stack.findLast(item => item.type === '(' && item.height + item.depth > 0);
    if (parent && !['(', '[', 'h', 'v', 'r'].includes(type)) {
      record.height = Math.max(0, parent.height);
      record.depth = Math.max(0, parent.depth);
    }
    if (currentPage === requestedPage && record.line > 0) {
      // Page-sized vboxes carry end-of-document source locations, not useful
      // user targets. Large hboxes are considered only after closing, when
      // they can be confirmed to contain no child nodes.
      if (!['[', 'v'].includes(type) && (type !== '(' || (record.height + record.depth > 0 && record.height + record.depth < 100))) {
        records.push(record);
      }
    }
    if (type === '(' || type === '[') stack.push(record);
  }
  return completedPage ? { records, inputs } : null;
}

function distanceTo(record, x, y) {
  const isBox = ['(', 'h', 'r'].includes(record.type);
  // The kern position is its right edge, whereas a box starts at its left.
  const otherX = record.x + (isBox ? record.width : record.type === 'k' ? -record.width : 0);
  const left = Math.min(record.x, otherX);
  const right = Math.max(record.x, otherX);
  const top = record.y - Math.max(0, record.height);
  const bottom = record.y + Math.max(0, record.depth);
  const dx = Math.max(left - x, 0, x - right);
  const dy = Math.max(top - y, 0, y - bottom);
  return Math.hypot(dx, dy * 1.5);
}

async function resolveInput(projectRoot, synctexPath, input) {
  const candidates = path.isAbsolute(input)
    ? [input]
    : [path.resolve(projectRoot, input), path.resolve(path.dirname(synctexPath), input)];
  for (const candidate of candidates) {
    if (!/\.(?:tex|ltx|sty|cls|bib)$/i.test(candidate)) continue;
    try {
      const resolved = await realpath(candidate);
      if (within(projectRoot, resolved) && (await stat(resolved)).isFile()) {
        return path.relative(projectRoot, resolved).split(path.sep).join('/');
      }
    } catch { /* Missing or nonlocal input: no candidate. */ }
  }
  return null;
}

/** PDF-point coordinates, measured from the top-left of the unrotated page. */
export async function locateInSyncTeX({ synctexPath, projectRoot, page, x, y, pageWidth, pageHeight }) {
  if (!Number.isInteger(page) || page < 1 || !Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0) return null;
  if ((Number.isFinite(pageWidth) && x > pageWidth) || (Number.isFinite(pageHeight) && y > pageHeight)) return null;
  try {
    if ((await stat(synctexPath)).size > MAX_FILE_SIZE) return null;
    const raw = await readFile(synctexPath);
    const inflated = raw[0] === 0x1f && raw[1] === 0x8b
      ? gunzipSync(raw, { maxOutputLength: MAX_EXPANDED_SIZE }) : raw;
    if (inflated.length > MAX_EXPANDED_SIZE) return null;
    const parsed = parse(inflated.toString('utf8'), page);
    if (!parsed) return null;
    const root = await realpath(projectRoot);
    const files = new Map();
    await Promise.all([...parsed.inputs].map(async ([tag, input]) => {
      const file = await resolveInput(root, synctexPath, input);
      if (file) files.set(tag, file);
    }));
    const candidates = parsed.records.filter(item => files.has(item.tag)).map(item => {
      const distance = distanceTo(item, x, y);
      const box = ['(', 'h', 'r'].includes(item.type);
      // Prefer leaf nodes: a line box often points to the end of a paragraph.
      return { ...item, distance, score: distance + (box ? 20 : 0), box };
    }).filter(item => item.distance <= 36).sort((a, b) => a.score - b.score);
    if (!candidates.length) return null;
    const best = candidates[0];
    const result = {
      file: files.get(best.tag), line: best.line,
      method: 'synctex', confidence: !best.box && best.distance <= 12 ? 'medium' : 'low',
    };
    if (best.column > 0) result.column = best.column;
    return result;
  } catch {
    return null;
  }
}

/** Adapter for normalized comment rectangles. */
export async function resolveSyncTeX({ projectRoot, buildDirectory, pdfPath, anchor }) {
  if (!anchor || (anchor.rotation && anchor.rotation % 360 !== 0)) return null;
  const { pageWidth, pageHeight } = anchor;
  const rect = anchor.rects?.[0];
  if (!(pageWidth > 0 && pageHeight > 0) || !rect) return null;
  if (!['x', 'y', 'width', 'height'].every(key => Number.isFinite(rect[key]) && rect[key] >= 0)) return null;
  if (rect.x + rect.width > 1.001 || rect.y + rect.height > 1.001) return null;
  const name = path.basename(pdfPath, path.extname(pdfPath));
  const point = { projectRoot, page: anchor.page, x: (rect.x + rect.width / 2) * pageWidth, y: (rect.y + rect.height / 2) * pageHeight, pageWidth, pageHeight };
  for (const extension of ['.synctex.gz', '.synctex']) {
    const result = await locateInSyncTeX({ ...point, synctexPath: path.join(buildDirectory, name + extension) });
    if (result) return result;
  }
  return null;
}
