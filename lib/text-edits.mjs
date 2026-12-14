import fs from 'node:fs/promises';
import syncFS, { createReadStream, constants } from 'node:fs';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { HttpError, isInside, listInputs, sourceFingerprint } from './backend.mjs';
import { resolveSyncTeX } from './synctex.mjs';

const MAX_SOURCE = 2 * 1024 * 1024;
const STORE = '.latex-review/text-edit-undo.json';
const SESSION_DIRECTORY = '.latex-review/text-edits';
const MAX_BASELINE = 24 * 1024 * 1024;
const MAX_SESSION = 64 * 1024 * 1024;
const changed = () => new HttpError(409, '原稿またはPDFが更新されました。PDFを更新して対象を選び直してください。');
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const unsupported = reason => ({ supported: false, reason });
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });

// Unlike the general read-only path helper, writes must not follow even an
// in-project symlink. Repeat this check immediately before an atomic rename.
function strictPath(root, relative, missingLeaf = false) {
  if (typeof relative !== 'string' || !relative || path.isAbsolute(relative) || relative.includes('\0')) throw changed();
  const target = path.resolve(root, relative);
  if (!isInside(root, target) || target === root) throw changed();
  let cursor = root;
  for (const [index, part] of path.relative(root, target).split(path.sep).entries()) {
    cursor = path.join(cursor, part);
    let stat;
    try { stat = syncFS.lstatSync(cursor); }
    catch (error) { if (missingLeaf && cursor === target && error.code === 'ENOENT') return target; throw changed(); }
    if (stat.isSymbolicLink() || (cursor !== target && !stat.isDirectory())) throw changed();
    if (index === 0 && syncFS.realpathSync(root) !== root) throw changed();
  }
  return target;
}

async function readSource(root, file, supportFile = false) {
  if (!(supportFile ? /\.(tex|sty|cls)$/i : /\.tex$/i).test(file)) throw changed();
  const full = strictPath(root, file);
  const handle = await fs.open(full, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const stat = await handle.stat();
    if (!stat.isFile() || stat.size > MAX_SOURCE || stat.nlink !== 1) throw new HttpError(400, 'この原稿は直接修正に対応していません。');
    const bytes = await handle.readFile();
    let content;
    try { content = decoder.decode(bytes); } catch { throw new HttpError(400, 'UTF-8形式の原稿のみ直接修正できます。'); }
    return { bytes, content, hash: digest(bytes), mode: stat.mode & 0o777 };
  } finally { await handle.close(); }
}

// A content digest is recorded at successful compilation. Stat-only fingerprints
// cannot establish PDF/source correspondence when an editor preserves mtime.
export async function contentFingerprint(root, files, overrides = new Map()) {
  const hash = createHash('sha256');
  for (const file of files) {
    const full = strictPath(root, file);
    const fileHash = createHash('sha256');
    if (overrides.has(file)) fileHash.update(overrides.get(file));
    else {
      const stream = createReadStream(full, { flags: constants.O_RDONLY | constants.O_NOFOLLOW });
      for await (const chunk of stream) fileHash.update(chunk);
    }
    hash.update(`${file}\0${fileHash.digest('hex')}\n`);
  }
  return hash.digest('hex');
}

const proseCommands = new Set(['section', 'subsection', 'subsubsection', 'chapter', 'part', 'paragraph', 'subparagraph', 'title', 'author', 'date', 'caption', 'textbf', 'textit', 'emph', 'textrm', 'textsf', 'texttt', 'textnormal', 'textup', 'textsl', 'textsc', 'underline', 'footnote']);
const proseEnvironments = new Set(['document', 'abstract', 'center', 'flushleft', 'flushright', 'itemize', 'enumerate', 'description', 'quote', 'quotation', 'verse', 'minipage', 'figure', 'figure*', 'table', 'table*', 'frame']);
const definitions = new Set(['def', 'gdef', 'edef', 'xdef', 'newcommand', 'renewcommand', 'providecommand', 'DeclareRobustCommand', 'newenvironment', 'renewenvironment', 'NewDocumentCommand', 'RenewDocumentCommand', 'ProvideDocumentCommand', 'DeclareDocumentCommand', 'NewExpandableDocumentCommand', 'RenewExpandableDocumentCommand', 'ProvideExpandableDocumentCommand', 'DeclareExpandableDocumentCommand', 'NewDocumentEnvironment', 'RenewDocumentEnvironment', 'ProvideDocumentEnvironment', 'DeclareDocumentEnvironment']);
const literalCommands = new Map([['textbackslash', '\\'], ['textasciicircum', '^'], ['textasciitilde', '~']]);
const styleDeclarations = new Set(['normalfont', 'rmfamily', 'sffamily', 'ttfamily', 'bfseries', 'mdseries', 'upshape', 'itshape', 'slshape', 'scshape', 'tiny', 'scriptsize', 'footnotesize', 'small', 'normalsize', 'large', 'Large', 'LARGE', 'huge', 'Huge', 'selectfont']);
const titleFields = new Set(['title', 'author', 'date']);
const mathGlyphs = new Map(Object.entries({ alpha: 'α', beta: 'β', gamma: 'γ', delta: 'δ', epsilon: 'ε', varepsilon: 'ε', zeta: 'ζ', eta: 'η', theta: 'θ', vartheta: 'θ', iota: 'ι', kappa: 'κ', lambda: 'λ', mu: 'μ', nu: 'ν', xi: 'ξ', pi: 'π', varpi: 'π', rho: 'ρ', varrho: 'ρ', sigma: 'σ', varsigma: 'ς', tau: 'τ', upsilon: 'υ', phi: 'φ', varphi: 'φ', chi: 'χ', psi: 'ψ', omega: 'ω', Gamma: 'Γ', Delta: 'Δ', Theta: 'Θ', Lambda: 'Λ', Xi: 'Ξ', Pi: 'Π', Sigma: 'Σ', Upsilon: 'Υ', Phi: 'Φ', Psi: 'Ψ', Omega: 'Ω', sin: 'sin', cos: 'cos', tan: 'tan', log: 'log', ln: 'ln', exp: 'exp', lim: 'lim', min: 'min', max: 'max' }));
const mathVariant = text => text.replace(/[ϵϑϕϖϱ]/gu, char => ({ 'ϵ': 'ε', 'ϑ': 'θ', 'ϕ': 'φ', 'ϖ': 'π', 'ϱ': 'ρ' })[char]);

function citationAt(source, offset, numericCitations) {
  const match = /^\\cite\s*\{([^{}\s,]+)\}/.exec(source.slice(offset));
  const number = match && numericCitations.get(match[1]);
  return number ? { length: match[0].length, text: `[${number}]` } : null;
}

async function numericCitations(project) {
  const result = new Map(), conflicting = new Set();
  try {
    const filename = path.basename(project.mainFile, path.extname(project.mainFile)) + '.aux';
    const full = strictPath(project.root, `${project.build.directory}/${filename}`);
    if ((await fs.stat(full)).size > MAX_SOURCE) return result;
    const content = decoder.decode(await fs.readFile(full));
    for (const match of content.matchAll(/^\\bibcite\{([^{}\r\n]+)\}([^\r\n]*)$/gm)) {
      const label = /^\{(\d{1,6})\}[\t ]*$/.exec(match[2])?.[1];
      if (!label || (result.has(match[1]) && result.get(match[1]) !== label)) conflicting.add(match[1]);
      if (label) result.set(match[1], label);
    }
    for (const key of conflicting) result.delete(key);
  } catch { /* Missing/complex labels keep citations opaque. */ }
  return result;
}

function titleRenderingLines(source, blockedCommands) {
  if (['maketitle', '@maketitle', '@title', '@author', '@date', 'thanks', '@thanks', 'and', 'thispagestyle'].some(command => blockedCommands.has(command))) return [];
  const ranges = [], lines = source.split(/\r?\n/);
  for (let index = 0; index < lines.length; index++) {
    if (!/^[\t ]*\\maketitle[\t ]*(?:%.*)?$/.test(lines[index])) continue;
    let end = index;
    for (let next = index + 1; next < lines.length; next++) {
      if (/^[\t ]*(?:%.*)?$/.test(lines[next])) continue;
      if (/^[\t ]*\\thispagestyle\s*\{[A-Za-z]+\}[\t ]*(?:%.*)?$/.test(lines[next])) { end = next; continue; }
      break;
    }
    ranges.push({ start: index + 1, end: end + 1 });
  }
  return ranges;
}

function literalAt(source, offset) {
  const escaped = /^\\([%&#_${}])/u.exec(source.slice(offset));
  if (escaped) return { text: escaped[1], length: escaped[0].length };
  const named = /^\\(textbackslash|textasciicircum|textasciitilde)\{\}/.exec(source.slice(offset));
  if (named) return { text: literalCommands.get(named[1]), length: named[0].length };
  return null;
}

function groupEnd(source, start, end, open = '{', close = '}') {
  let depth = 0;
  for (let i = start; i < end; i++) {
    if (source[i] === '\\') { i++; continue; }
    if (source[i] === '%') { while (i < end && source[i] !== '\n') i++; continue; }
    if (source[i] === open) depth++;
    if (source[i] === close && --depth === 0) return i + 1;
  }
  return end;
}

function appendToken(tokens, text, start, end) {
  // Offsets remain UTF-16 offsets into the original JS string, including emoji.
  tokens.push({ text, start, end });
}

function canonical(tokens) {
  const result = [];
  for (let i = 0; i < tokens.length; i++) {
    const token = tokens[i];
    if (!/\s/u.test(token.text)) { result.push(token); continue; }
    let end = i;
    while (end + 1 < tokens.length && /\s/u.test(tokens[end + 1].text)) end++;
    const whitespace = tokens.slice(i, end + 1).map(item => item.text).join('');
    const previous = result.at(-1)?.text || '', next = tokens[end + 1]?.text || '';
    // PDF extractors insert spacing around Japanese glyphs and digits even
    // without source whitespace (e.g. "60 点"). Preserve Latin word boundaries.
    const cjk = text => /[\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}、。！？「」『』（）]/u.test(text);
    if (!(cjk(previous) || cjk(next))) result.push({ text: ' ', start: token.start, end: tokens[end].end });
    i = end;
  }
  let value = '', offsets = [];
  for (const token of result) {
    value += token.text;
    for (let i = 0; i < token.text.length; i++) offsets.push(token);
  }
  return { value, offsets };
}

function quoteCanonical(quote) {
  let offset = 0;
  return canonical(Array.from(quote.trim(), text => { const start = offset; offset += text.length; return { text, start, end: offset }; })).value;
}

// This is deliberately a small literal scanner, not a TeX renderer. It never
// derives a write span from a fuzzy quote search or a nearby SyncTeX line.
export function literalRanges(source, quote, blockedCommands = new Set(), citations = new Map()) {
  const query = quoteCanonical(quote);
  if (!query.replace(/\s/gu, '')) return [];
  const runs = [], hazardLines = new Set(), opaqueLines = new Set(), metadataFields = new Set();
  let opaqueMetadata = false;
  const hazard = (start, end, opaque = true) => {
    const first = source.slice(0, start).split('\n').length;
    const last = first + source.slice(start, end).split('\n').length - 1;
    for (let line = first; line <= last; line++) { hazardLines.add(line); if (opaque) opaqueLines.add(line); }
  };
  const mathHazard = (start, end) => {
    // Ordinary prose beside simple inline variables/known glyphs is still a
    // literal span. Unknown math macros keep the whole line opaque because they
    // may expand into the selected text. Never include the formula in a span.
    const raw = source.slice(start, end);
    const expression = (raw.startsWith('$$') || raw.startsWith('\\') ? raw.slice(2, -2) : raw.slice(1, -1)).trim();
    const command = /^\\([A-Za-z]+)$/.exec(expression)?.[1];
    const opaque = !(/^[\p{L}\p{N}](?:\s*,\s*[\p{L}\p{N}])*$/u.test(expression) || (command && !blockedCommands.has(command) && mathGlyphs.get(command)?.length === 1));
    hazard(start, end, opaque);
  };
  function scan(start, end, origin = null) {
    let tokens = [];
    const flush = () => { if (tokens.length) { tokens.origin = origin; runs.push(tokens); } tokens = []; };
    for (let i = start; i < end;) {
      const begin = i;
      const char = source[i];
      if (char === '%') { flush(); while (i < end && source[i] !== '\n') i++; continue; }
      if (char === '$') {
        if (titleFields.has(origin)) opaqueMetadata = true;
        flush(); const delimiter = source[i + 1] === '$' ? '$$' : '$'; i += delimiter.length;
        while (i < end && !source.startsWith(delimiter, i)) i += source[i] === '\\' ? 2 : 1;
        i = Math.min(end, i + delimiter.length); mathHazard(begin, i); continue;
      }
      if (char === '\\') {
        const literal = literalAt(source, i);
        if (literal) { appendToken(tokens, literal.text, i, i + literal.length); i += literal.length; continue; }
        flush();
        if (source[i + 1] === '\\' && !blockedCommands.has('\\')) {
          i += 2; if (source[i] === '*') i++;
          if (source[i] === '[') i = groupEnd(source, i, end, '[', ']');
          continue;
        }
        if (['(', '['].includes(source[i + 1])) {
          if (titleFields.has(origin)) opaqueMetadata = true;
          const close = source[i + 1] === '(' ? '\\)' : '\\]'; const closing = source.indexOf(close, i + 2);
          i = closing < 0 ? end : closing + 2; mathHazard(begin, i); continue;
        }
        const match = /^\\([A-Za-z@]+)\*?/.exec(source.slice(i));
        if (!match) { i += 2; hazard(begin, i); if (titleFields.has(origin)) opaqueMetadata = true; continue; }
        const command = match[1]; i += match[0].length;
        if (titleFields.has(command) && blockedCommands.has(command)) opaqueMetadata = true;
        if (command === 'verb') {
          const delimiter = source[i++]; const closing = source.indexOf(delimiter, i);
          i = closing < 0 ? end : closing + 1; hazard(begin, i); continue;
        }
        const skipSpace = () => { while (i < end && /\s/u.test(source[i])) i++; };
        skipSpace();
        if (!blockedCommands.has(command)) {
          if (styleDeclarations.has(command)) continue;
          if (command === 'color') {
            if (source[i] === '[') { i = groupEnd(source, i, end, '[', ']'); skipSpace(); }
            if (source[i] === '{') { i = groupEnd(source, i, end); continue; }
          }
          const citation = command === 'cite' ? citationAt(source, begin, citations) : null;
          if (citation) { i = begin + citation.length; continue; }
        }
        if (command === 'begin' && source[i] === '{') {
          const nameEnd = groupEnd(source, i, end), name = source.slice(i + 1, nameEnd - 1); i = nameEnd;
          if (!proseEnvironments.has(name)) {
            const closing = source.indexOf(`\\end{${name}}`, i);
            i = closing < 0 ? end : closing + name.length + 6; hazard(begin, i); continue;
          }
          skipSpace();
          while (source[i] === '[' || (name === 'minipage' && source[i] === '{')) { i = groupEnd(source, i, end, source[i], source[i] === '[' ? ']' : '}'); skipSpace(); }
          continue;
        }
        if (command === 'end' && source[i] === '{') { i = groupEnd(source, i, end); continue; }
        if (definitions.has(command)) {
          if (['def', 'gdef', 'edef', 'xdef'].includes(command)) { while (i < end && source[i] !== '{') i++; }
          else if (source[i] === '{') { i = groupEnd(source, i, end); skipSpace(); }
          while (source[i] === '[') { i = groupEnd(source, i, end, '[', ']'); skipSpace(); }
          if (source[i] === '{') i = groupEnd(source, i, end);
          if (command.includes('Document')) { skipSpace(); if (source[i] === '{') i = groupEnd(source, i, end); }
          if (command.endsWith('environment')) { skipSpace(); if (source[i] === '{') i = groupEnd(source, i, end); }
          if (command.endsWith('Environment')) { skipSpace(); if (source[i] === '{') i = groupEnd(source, i, end); }
          hazard(begin, i); continue;
        }
        while (source[i] === '[') { i = groupEnd(source, i, end, '[', ']'); skipSpace(); }
        if (proseCommands.has(command) && !blockedCommands.has(command) && source[i] === '{') {
          if (titleFields.has(command)) metadataFields.add(command);
          const closing = groupEnd(source, i, end); scan(i + 1, closing - 1, titleFields.has(command) ? command : origin); i = closing; continue;
        }
        // Commands such as \cite, \input, math and custom macros are opaque.
        // A candidate on the same line is also refused: selected PDF text may
        // have come from their expansion rather than that literal occurrence.
        while (source[i] === '{') { i = groupEnd(source, i, end); skipSpace(); }
        if (titleFields.has(origin)) opaqueMetadata = true;
        if (!['item', 'par', 'noindent'].includes(command)) hazard(begin, Math.max(begin + 1, i - 1));
        continue;
      }
      if (char === '{') { flush(); const closing = groupEnd(source, i, end); scan(i + 1, closing - 1, origin); i = closing; continue; }
      if (char === '}' || /[&#_^~]/u.test(char)) { flush(); hazard(i, i + 1); i++; continue; }
      if (/^\r?\n[\t ]*\r?\n/.test(source.slice(i))) { flush(); const match = /^(?:\r?\n[\t ]*)+/.exec(source.slice(i)); i += match[0].length; continue; }
      const text = String.fromCodePoint(source.codePointAt(i)); appendToken(tokens, text, i, i + text.length); i += text.length;
    }
    flush();
  }
  scan(0, source.length);
  const matches = [];
  for (const tokens of runs) {
    const normalized = canonical(tokens);
    for (let cursor = 0;;) {
      const index = normalized.value.indexOf(query, cursor);
      if (index < 0) break;
      const start = normalized.offsets[index].start, end = normalized.offsets[index + query.length - 1].end;
      const line = source.slice(0, start).split('\n').length, endLine = source.slice(0, end).split('\n').length;
      if (!Array.from({ length: endLine - line + 1 }, (_, i) => line + i).some(item => opaqueLines.has(item))) {
        const visibleTokens = tokens.filter(token => !/\s/u.test(token.text));
        const runStartLine = source.slice(0, visibleTokens[0].start).split('\n').length;
        const runEndLine = source.slice(0, visibleTokens.at(-1).end).split('\n').length;
        let contextStartLine = line, contextEndLine = endLine;
        while (contextStartLine > runStartLine && !hazardLines.has(contextStartLine) && !hazardLines.has(contextStartLine - 1)) contextStartLine--;
        while (contextEndLine < runEndLine && !hazardLines.has(contextEndLine) && !hazardLines.has(contextEndLine + 1)) contextEndLine++;
        matches.push({ start, end, line, endLine, contextStartLine, contextEndLine,
          origin: tokens.origin,
          before: normalized.value.slice(0, index), after: normalized.value.slice(index + query.length),
          besideMath: Array.from({ length: endLine - line + 1 }, (_, i) => line + i).some(item => hazardLines.has(item)),
          original: tokens.filter(token => token.start >= start && token.end <= end).map(token => token.text).join('') });
        if (matches.length >= 1000) { matches.truncated = true; return matches; }
      }
      cursor = index + 1;
    }
  }
  // A default \date is dynamic (\today). An unknown field might render the
  // same text as another field, so it cannot be bridged by the maketitle line.
  matches.titleBridgeSafe = metadataFields.has('date') && !opaqueMetadata;
  return matches;
}

function syntaxSafety(source) {
  // Local redefinitions can turn a normally textual command into mathematics.
  // Inspect support files too; a spelling in our whitelist is not proof that
  // its usual LaTeX meaning still applies in this project.
  const content = source.replace(/(?<!\\)%[^\r\n]*/g, '');
  const blocked = new Set();
  const definition = /\\(?:newcommand|renewcommand|providecommand|DeclareRobustCommand|(?:New|Renew|Provide|Declare)(?:Expandable)?DocumentCommand|def|gdef|edef|xdef|let)\*?\s*\{?\s*\\([A-Za-z@]+|[^\s])/g;
  for (const match of content.matchAll(definition)) blocked.add(match[1]);
  const environments = [...content.matchAll(/\\(?:newenvironment|renewenvironment|(?:New|Renew|Provide|Declare)DocumentEnvironment)\*?\s*\{([^}]+)\}/g)].map(match => match[1]);
  const structural = new Set(['documentclass', 'usepackage', 'RequirePackage', 'input', 'include', 'includeonly', 'begin', 'end', 'item', 'par', 'noindent', 'label']);
  const commands = [...content.matchAll(/\\([A-Za-z@]+|[^\s])/gu)].map(match => match[1]);
  const requiresMapping = /(?<!\\)\$|\\[([]/.test(content) || commands.some(command => !proseCommands.has(command) && !literalCommands.has(command) && !structural.has(command) && !'%&#_${}'.includes(command));
  const unsupportedSyntax = commands.some(command => ['catcode', 'csname', 'endcsname'].includes(command)) || [...blocked].some(command => ['begin', 'end'].includes(command) || literalCommands.has(command) || '%&#_${}'.includes(command)) || environments.some(name => proseEnvironments.has(name));
  return { blocked, requiresMapping, unsupportedSyntax };
}

// Search ALL regions as an ambiguity veto, including formulas and macro bodies.
// This broad normalization is never used to compute the replacement span.
function broadMatches(source, quote, citations) {
  let value = '', offsets = [];
  for (let i = 0; i < source.length;) {
    if (source[i] === '%') { while (i < source.length && source[i] !== '\n') i++; continue; }
    const literal = source[i] === '\\' ? literalAt(source, i) : null;
    if (literal) { value += literal.text; offsets.push(i); i += literal.length; continue; }
    if (source[i] === '\\') {
      const citation = citationAt(source, i, citations);
      if (citation) { value += citation.text; for (let j = 0; j < citation.text.length; j++) offsets.push(i); i += citation.length; continue; }
      const command = /^\\([A-Za-z@]+)\*?|^\\(.)/u.exec(source.slice(i));
      const glyph = mathGlyphs.get(command?.[1]);
      if (glyph) { value += glyph; for (let j = 0; j < glyph.length; j++) offsets.push(i); }
      i += command ? command[0].length : 1; continue;
    }
    const text = String.fromCodePoint(source.codePointAt(i));
    if (!/[\s{}]/u.test(text)) { value += text; for (let j = 0; j < text.length; j++) offsets.push(i); }
    i += text.length;
  }
  const query = mathVariant(quote.replace(/\s/gu, '')), result = [];
  value = mathVariant(value);
  for (let cursor = 0;;) {
    const index = value.indexOf(query, cursor); if (index < 0) break;
    result.push(offsets[index]); cursor = index + 1;
    if (result.length >= 1000) { result.truncated = true; break; }
  }
  return result;
}

function matchingContext(match, anchor) {
  let evidence = 0;
  for (const side of ['before', 'after']) {
    const source = Array.from(quoteCanonical(match[side] || ''));
    const pdf = Array.from(quoteCanonical(anchor[side] || ''));
    const count = Math.min(24, source.length, pdf.length);
    if (!count) continue;
    const sourcePart = (side === 'before' ? source.slice(-count) : source.slice(0, count)).join('');
    const pdfPart = (side === 'before' ? pdf.slice(-count) : pdf.slice(0, count)).join('');
    if (sourcePart !== pdfPart) return -1;
    evidence += count;
  }
  return evidence;
}

export function escapeLiteral(text) {
  const escapes = { '%': '\\%', '&': '\\&', '_': '\\_', '$': '\\$', '#': '\\#', '{': '\\{', '}': '\\}', '\\': '\\textbackslash{}', '^': '\\textasciicircum{}', '~': '\\textasciitilde{}' };
  return text.replace(/[%&_$#{}\\^~]/gu, char => escapes[char]);
}

async function readUndo(project) {
  let full;
  try {
    full = strictPath(project.root, STORE, true);
    if ((await fs.stat(full)).size > MAX_SOURCE * 4) return null;
    const record = JSON.parse(await fs.readFile(full, 'utf8'));
    const decode = value => {
      if (value?.version !== 1 || value.root !== project.root || value.mainFile !== project.mainFile || typeof value.id !== 'string' || !/^[a-f\d-]{36}$/i.test(value.id) || typeof value.file !== 'string' || !/^[a-f\d]{64}$/.test(value.afterHash) || typeof value.before !== 'string') return null;
      const before = Buffer.from(value.before, 'base64');
      if (before.length > MAX_SOURCE || digest(before) !== value.beforeHash) return null;
      const { previous: _previous, ...flat } = value;
      return { ...flat, before };
    };
    const current = decode(record);
    if (!current) return null;
    // If the process stopped after staging recovery but before saving source,
    // preserve the undo of the last successful edit (bounded to one previous).
    if (record.previous && (await readSource(project.root, current.file)).hash === current.beforeHash) return decode(record.previous);
    return current;
  } catch { return null; }
}

async function atomicMetadata(project, value, store = STORE) {
  const data = `${JSON.stringify(value)}\n`;
  if (Buffer.byteLength(data) > MAX_SESSION) throw new HttpError(413, '保存する修正情報が大きすぎます。PDFを更新してください。');
  const full = strictPath(project.root, store, true), relative = `${store}.${randomUUID()}.tmp`;
  const temp = strictPath(project.root, relative, true);
  try {
    const handle = await fs.open(temp, 'wx', 0o600);
    try { await handle.writeFile(data); await handle.sync(); } finally { await handle.close(); }
    strictPath(project.root, store, true); strictPath(project.root, relative);
    syncFS.renameSync(temp, full);
  } finally { await fs.unlink(temp).catch(() => {}); }
}

function sessionPath(project) {
  if (!/^[a-f\d-]{36}$/i.test(project.build?.id || '')) throw changed();
  return `${SESSION_DIRECTORY}/${project.build.id}.json`;
}

function clone(value) { return structuredClone(value); }

function patchedContent(session, file, patches = session.state.patches) {
  const source = session.sources[file];
  if (!source) throw changed();
  let content = source.content, nextStart = content.length + 1;
  for (const patch of patches.filter(item => item.file === file).sort((a, b) => b.start - a.start)) {
    if (!Number.isInteger(patch.start) || !Number.isInteger(patch.end) || patch.start < 0 || patch.end <= patch.start || patch.end > source.content.length || patch.end > nextStart || typeof patch.literal !== 'string') throw changed();
    content = content.slice(0, patch.start) + patch.literal + content.slice(patch.end);
    nextStart = patch.start;
  }
  return content;
}

function currentRange(patches, file, start, end) {
  let shift = 0, existing = null;
  for (const patch of patches.filter(item => item.file === file)) {
    if (patch.start === start && patch.end === end) { existing = patch; continue; }
    if (patch.start < end && patch.end > start) return null;
    if (patch.end <= start) shift += patch.literal.length - (patch.end - patch.start);
  }
  return { start: start + shift, end: start + shift + (existing ? existing.literal.length : end - start), existing };
}

function publicPending(session) {
  return session?.state?.patches.map(({ id, file, line, original, replacement, anchor }) => ({ id, file, line, original, replacement, anchor })) || [];
}

async function writeSession(project, session) {
  const directory = strictPath(project.root, SESSION_DIRECTORY, true);
  await fs.mkdir(directory, { recursive: true, mode: 0o700 });
  strictPath(project.root, SESSION_DIRECTORY);
  await atomicMetadata(project, session, sessionPath(project));
}

async function baselineSession(project) {
  if (!project.build?.contentFingerprint) throw changed();
  const files = await listInputs(project.root), sources = {};
  if (files.filter(file => /\.tex$/i.test(file)).length > 300) throw new HttpError(400, '原稿ファイルが多いため、直接修正できません。');
  let size = 0;
  for (const file of files.filter(file => /\.(tex|sty|cls)$/i.test(file))) {
    const source = await readSource(project.root, file, true);
    size += source.bytes.length;
    if (size > MAX_BASELINE) throw new HttpError(400, '原稿が大きいため、直接修正用の対応情報を保存できません。');
    sources[file] = { content: source.content, hash: source.hash, mode: source.mode };
  }
  const snapshots = new Map(Object.entries(sources).map(([file, source]) => [file, Buffer.from(source.content)]));
  if (await contentFingerprint(project.root, files, snapshots) !== project.build.contentFingerprint || await contentFingerprint(project.root, await listInputs(project.root)) !== project.build.contentFingerprint) throw changed();
  return { version: 2, root: project.root, mainFile: project.mainFile, engine: project.engine,
    buildId: project.build.id, baseFingerprint: project.build.contentFingerprint, sources,
    state: { revision: project.build.id, patches: [], currentFingerprint: project.build.contentFingerprint,
      statFingerprint: await sourceFingerprint(project.root, files), undo: null, hasActivity: false }, transaction: null };
}

async function atomicSource(project, file, expectedHash, bytes, mode, validate) {
  const relative = `${file}.${randomUUID()}.tmp`, temp = strictPath(project.root, relative, true);
  try {
    const handle = await fs.open(temp, 'wx', mode);
    try { await handle.writeFile(bytes); await handle.sync(); } finally { await handle.close(); }
    await validate();
    // No await between the last byte comparison and rename: other requests in
    // this process cannot interleave a write. An external editor causes a CAS
    // conflict if it changed the file before this final critical section.
    const full = strictPath(project.root, file);
    const stat = syncFS.lstatSync(full);
    if (!stat.isFile() || stat.nlink !== 1 || stat.size > MAX_SOURCE || digest(syncFS.readFileSync(full)) !== expectedHash) throw changed();
    strictPath(project.root, relative);
    syncFS.renameSync(temp, full);
  } finally { await fs.unlink(temp).catch(() => {}); }
}

export class TextEdits {
  #prepared = new Map();
  #sessions = new Map();
  invalidate(reset = false) { this.#prepared.clear(); if (reset) this.#sessions.clear(); }
  #key(project) { return `${project.root}\0${project.mainFile}\0${project.engine}\0${project.build?.id}`; }

  async #load(project) {
    if (!project?.build?.contentFingerprint || !project.build.fingerprint) return null;
    const key = this.#key(project);
    if (this.#sessions.has(key)) return this.#sessions.get(key);
    let session;
    try {
      const full = strictPath(project.root, sessionPath(project), true);
      if ((await fs.stat(full)).size > MAX_SESSION) throw changed();
      session = JSON.parse(await fs.readFile(full, 'utf8'));
    } catch (error) {
      if (error.code === 'ENOENT' || (error.status === 409 && !syncFS.existsSync(path.join(project.root, SESSION_DIRECTORY)))) { this.#sessions.set(key, null); return null; }
      throw changed();
    }
    if (session?.version !== 2 || session.root !== project.root || session.mainFile !== project.mainFile || session.engine !== project.engine || session.buildId !== project.build.id || session.baseFingerprint !== project.build.contentFingerprint || !session.sources || typeof session.sources !== 'object') throw changed();
    let size = 0;
    for (const [file, source] of Object.entries(session.sources)) {
      strictPath(project.root, file);
      if (!/\.(tex|sty|cls)$/i.test(file) || typeof source.content !== 'string' || digest(Buffer.from(source.content)) !== source.hash) throw changed();
      size += Buffer.byteLength(source.content);
      if (size > MAX_BASELINE) throw changed();
    }
    const checkState = state => {
      if (!state || typeof state.revision !== 'string' || !Array.isArray(state.patches) || state.patches.length > 128 || !/^[a-f\d]{64}$/.test(state.currentFingerprint)) throw changed();
      for (const patch of state.patches) {
        if (!session.sources[patch.file] || !/\.tex$/i.test(patch.file) || typeof patch.replacement !== 'string' || typeof patch.original !== 'string' || !patch.anchor || typeof patch.id !== 'string') throw changed();
      }
      for (const file of new Set(state.patches.map(item => item.file))) patchedContent(session, file, state.patches);
    };
    checkState(session.state);
    if (session.transaction) {
      const transaction = session.transaction;
      checkState(transaction.nextState);
      const current = await readSource(project.root, transaction.file);
      if (current.hash === transaction.afterHash) session.state = transaction.nextState;
      else if (current.hash !== transaction.beforeHash) throw changed();
      session.transaction = null;
      const files = await listInputs(project.root);
      session.state.statFingerprint = await contentFingerprint(project.root, files) === session.state.currentFingerprint ? await sourceFingerprint(project.root, files) : null;
      await writeSession(project, session).catch(() => {});
    }
    this.#sessions.set(key, session);
    while (this.#sessions.size > 3) this.#sessions.delete(this.#sessions.keys().next().value);
    return session;
  }

  async #baseline(project) {
    if (!project.build?.fingerprint) throw changed();
    let session = await this.#load(project);
    if (!session) {
      session = await baselineSession(project);
      this.#sessions.set(this.#key(project), session);
    }
    return session;
  }

  async #verify(project, session, validate) {
    await validate();
    const current = await this.#load(project);
    if (!current || current.buildId !== session.buildId || current.state.revision !== session.state.revision || await contentFingerprint(project.root, await listInputs(project.root)) !== session.state.currentFingerprint) throw changed();
    await validate();
  }

  async revision(project) {
    try { return (await this.#load(project))?.state.revision || project?.build?.id || null; }
    catch { return null; }
  }

  // Comments may target the displayed PDF while tracked patches are pending.
  // Unlike overview (a cheap UI hint), every anchor mutation verifies real bytes.
  async validateReview(project, revision, validate) {
    await validate();
    if (!project.build?.fingerprint) throw changed();
    const session = await this.#load(project);
    if ((session?.state.revision || project.build.id) !== revision) throw changed();
    if (session) await this.#verify(project, session, validate);
    else {
      const files = await listInputs(project.root);
      if (await sourceFingerprint(project.root, files) !== project.build.fingerprint) throw changed();
      // Older PDFs lack a content digest; preserve their pre-existing stat guard.
      if (project.build.contentFingerprint && await contentFingerprint(project.root, files) !== project.build.contentFingerprint) throw changed();
    }
    if (await this.revision(project) !== revision) throw changed();
    await validate();
  }

  async overview(project, fingerprint) {
    if (!project?.build) return { ready: false, pdfMatches: false, revision: null, pending: [] };
    try {
      const session = await this.#load(project);
      if (!session) {
        const ready = project.build.fingerprint === fingerprint && /^[a-f\d]{64}$/.test(project.build.contentFingerprint || '');
        return { ready, pdfMatches: project.build.fingerprint === fingerprint, revision: project.build.id, pending: [] };
      }
      const ready = session.state.statFingerprint === fingerprint;
      return { ready, pdfMatches: ready && session.state.currentFingerprint === session.baseFingerprint && session.state.patches.length === 0,
        revision: session.state.revision, pending: publicPending(session) };
    } catch { return { ready: false, pdfMatches: false, revision: null, pending: [] }; }
  }

  async hasPending(project) { return Boolean((await this.#load(project))?.state.patches.length); }

  async invalidateAfterExternalEdit(project) {
    this.invalidate();
    const session = await this.#load(project);
    if (!session) return false;
    // Keep saved edits as historical evidence, but never map the old PDF onto
    // source files that Codex changed without a successful replacement PDF.
    session.state = { ...session.state, revision: randomUUID(), statFingerprint: null };
    await writeSession(project, session);
    return true;
  }

  async discardUndo(project) {
    await atomicMetadata(project, null);
    const session = await this.#load(project);
    if (session) { session.state.undo = null; session.state.hasActivity = true; await writeSession(project, session); }
  }

  async completeBuild(project, previousProject = null) {
    const old = previousProject ? await this.#load(previousProject).catch(() => null) : null;
    let session;
    try { session = await baselineSession(project); }
    catch (error) { if (error.status === 400) return; throw error; }
    const undo = old?.state.undo;
    if (undo?.delta && session.sources[undo.file]?.hash === undo.afterHash) {
      const delta = undo.delta, source = session.sources[undo.file];
      if (source.content.slice(delta.start, delta.end) === delta.afterLiteral) {
        const inverse = { id: randomUUID(), file: undo.file, start: delta.start, end: delta.end,
          line: source.content.slice(0, delta.start).split('\n').length, original: delta.afterText,
          replacement: delta.beforeText, literal: delta.beforeLiteral, anchor: delta.anchor };
        const bytes = Buffer.from(patchedContent(session, undo.file, [inverse]));
        if (digest(bytes) === undo.beforeHash) {
          session.state.undo = { ...undo, beforePatches: [inverse], beforeFingerprint: await contentFingerprint(project.root, await listInputs(project.root), new Map([[undo.file, bytes]])) };
          session.state.hasActivity = true;
        }
      }
    }
    await writeSession(project, session);
    this.#sessions.set(this.#key(project), session);
    this.invalidate();
  }

  async preparePending(project, pendingId, validate) {
    const session = await this.#baseline(project);
    await this.#verify(project, session, validate);
    const patch = session.state.patches.find(item => item.id === pendingId);
    if (!patch) throw changed();
    return this.#remember(project, session, { ...patch, original: patch.replacement, baseOriginal: patch.original }, patch.anchor);
  }

  #remember(project, session, match, anchor) {
    const id = randomUUID();
    this.#prepared.set(id, { ...match, anchor: clone(anchor), project, build: project.build,
      revision: session.state.revision, fingerprint: session.state.currentFingerprint, expires: Date.now() + 15 * 60 * 1000 });
    while (this.#prepared.size > 16) this.#prepared.delete(this.#prepared.keys().next().value);
    return { supported: true, id, file: match.file, line: match.line, original: match.original };
  }

  async prepare(project, anchor, validate) {
    await validate();
    const quoteLength = Array.from(anchor.quote.replace(/\s/gu, '')).length;
    if (anchor.kind === 'document' || !quoteLength) return unsupported('PDF上の修正する文字を選択してください。');
    if (!project.build?.contentFingerprint) return unsupported('直接修正を使う前に、PDFを一度更新してください。');
    let session;
    try { session = await this.#baseline(project); }
    catch (error) { if (error.status === 400) return unsupported(error.message); throw error; }
    await this.#verify(project, session, validate);
    const files = Object.keys(session.sources);
    const sources = files.filter(file => /\.tex$/i.test(file));
    if (sources.length > 300) return unsupported('原稿ファイルが多いため、直接修正できません。');
    const matches = [], broad = [], contents = new Map(), blockedCommands = new Set();
    const citations = await numericCitations(project);
    let requiresMapping = false;
    for (const file of files.filter(file => /\.(tex|sty|cls)$/i.test(file))) {
      const source = session.sources[file];
      const safety = syntaxSafety(source.content);
      if (safety.unsupportedSyntax) return unsupported('文字やコマンドの意味を変更する設定があるため、この文書は直接修正に対応していません。');
      for (const command of safety.blocked) blockedCommands.add(command);
      requiresMapping ||= safety.requiresMapping;
      contents.set(file, source);
    }
    if ([...blockedCommands].some(command => ['cite', '@cite', '@citex', '@biblabel', 'biblabel'].includes(command) || /^(?:NAT@|blx@)/.test(command))) citations.clear();
    for (const [file, source] of contents) {
      const ranges = /\.tex$/i.test(file) ? literalRanges(source.content, anchor.quote, blockedCommands, citations) : [];
      const occurrences = broadMatches(source.content, anchor.quote, citations);
      if (ranges.truncated || occurrences.truncated) return unsupported('同じ文字が多く見つかりました。前後を含めて少し広く選択してください。');
      for (const range of ranges) matches.push({ file, source, ...range, renderedAt: titleFields.has(range.origin) && ranges.titleBridgeSafe ? titleRenderingLines(source.content, blockedCommands) : [] });
      for (const offset of occurrences) broad.push({ file, offset, line: source.content.slice(0, offset).split('\n').length });
    }
    if (!matches.length) return unsupported('選択範囲を普通の文章に対応させられません。数式やコマンドを含めずに選び直してください。');
    if (matches.length > 1 && !anchor.before?.trim() && !anchor.after?.trim()) return unsupported('同じ文字が複数あります。PDF上で前後の文章を少し含めて選び直してください。');
    const mapping = await resolveSyncTeX({ projectRoot: project.root, buildDirectory: path.join(project.root, project.build.directory), pdfPath: path.join(project.root, project.build.pdfFile), anchor }).catch(() => null);
    if (!mapping && requiresMapping) return unsupported('この文書の直接修正にはPDFと原稿を対応させるSyncTeX情報が必要です。PDFを更新してから選び直してください。');
    // SyncTeX often points to a neighboring source line in the same paragraph.
    // Accept only the same uninterrupted literal run, with no intervening
    // command, formula, blank paragraph or hazardous line; never a ±N heuristic.
    const mappedFile = mapping ? path.relative(project.root, path.resolve(project.root, mapping.file)) : null;
    const located = mapping ? matches.filter(match => mappedFile === match.file && ((mapping.line >= match.contextStartLine && mapping.line <= match.contextEndLine) || match.renderedAt.some(range => mapping.line >= range.start && mapping.line <= range.end))) : matches;
    if (!located.length) return unsupported('PDFの選択位置と原稿の位置が一致しません。対象の文章を選び直してください。');
    const candidates = located.filter(match => {
      const evidence = matchingContext(match, anchor);
      if (evidence < 0 || ((located.length > 1 || quoteLength < 3) && (!mapping || evidence < 6))) return false;
      // Count unsafe occurrences too. A formula/macro on the mapped source
      // block must never be silently redirected to the one safe prose match.
      const nearby = mapping ? broad.filter(item => item.file === match.file && item.line >= match.contextStartLine && item.line <= match.contextEndLine) : broad;
      return nearby.some(item => item.file === match.file && item.offset === match.start) && nearby.every(item => matches.some(candidate => candidate.file === item.file && candidate.start === item.offset));
    });
    if (candidates.length !== 1) return unsupported('同じ文字の位置を確定できません。前後の文章を少し含めて選び直してください。');
    const match = candidates[0];
    const range = currentRange(session.state.patches, match.file, match.start, match.end);
    if (!range) return unsupported('保存済みの修正範囲と一部が重なっています。修正一覧から再編集するか、PDFを更新して選び直してください。');
    await this.#verify(project, session, validate);
    return this.#remember(project, session, { ...match, baseOriginal: match.original, original: range.existing?.replacement ?? match.original }, anchor);
  }

  async apply(project, id, replacement, validate) {
    const snapshot = this.#prepared.get(id);
    if (!snapshot || snapshot.project !== project || snapshot.build !== project.build || snapshot.expires < Date.now()) throw changed();
    if (typeof replacement !== 'string' || !replacement.trim() || replacement.length > 20000 || /[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]/u.test(replacement)) throw new HttpError(400, '修正後の文章を1〜20,000文字で入力してください。');
    if (replacement === snapshot.original) throw new HttpError(400, '文章を変更してから保存してください。');
    const session = await this.#load(project);
    if (!session || session.state.revision !== snapshot.revision) throw changed();
    const verify = async () => {
      if (snapshot.project !== project || snapshot.build !== project.build) throw changed();
      await this.#verify(project, session, validate);
    };
    await verify();
    const current = await readSource(project.root, snapshot.file);
    if (current.content !== patchedContent(session, snapshot.file)) throw changed();
    const range = currentRange(session.state.patches, snapshot.file, snapshot.start, snapshot.end);
    if (!range) throw changed();
    const newline = current.content.includes('\r\n') ? '\r\n' : '\n';
    const literal = escapeLiteral(replacement.replace(/\r\n?|\n/g, '\n')).replace(/\n/g, newline);
    const after = Buffer.from(current.content.slice(0, range.start) + literal + current.content.slice(range.end));
    if (after.length > MAX_SOURCE) throw new HttpError(400, '修正後の原稿が大きすぎます。');
    if (after.equals(current.bytes)) throw new HttpError(400, '文章を変更してから保存してください。');
    const patch = { id: range.existing?.id || id, file: snapshot.file, start: snapshot.start, end: snapshot.end,
      line: snapshot.line, original: snapshot.baseOriginal, replacement, literal, anchor: range.existing?.anchor || snapshot.anchor };
    const patches = session.state.patches.filter(item => item.id !== range.existing?.id);
    if (literal !== session.sources[snapshot.file].content.slice(snapshot.start, snapshot.end)) patches.push(patch);
    if (patches.length > 128) throw new HttpError(400, '保存済みの修正が多いため、PDFを更新してから続けてください。');
    const nextState = { revision: randomUUID(), patches, currentFingerprint: await contentFingerprint(project.root, await listInputs(project.root), new Map([[snapshot.file, after]])), statFingerprint: null, hasActivity: true,
      undo: { id, file: snapshot.file, before: current.bytes.toString('base64'), beforeHash: current.hash, afterHash: digest(after),
        beforePatches: clone(session.state.patches), beforeFingerprint: session.state.currentFingerprint,
        delta: { start: range.start, end: range.start + literal.length, beforeLiteral: current.content.slice(range.start, range.end), afterLiteral: literal,
          beforeText: snapshot.original, afterText: replacement, anchor: snapshot.anchor } } };
    await this.#saveSource(project, session, snapshot.file, current, after, nextState, verify);
    return { id, file: snapshot.file };
  }

  async #saveSource(project, session, file, current, bytes, nextState, validate) {
    const staged = { ...session, transaction: { file, beforeHash: current.hash, afterHash: digest(bytes), nextState } };
    // One durable record contains both sides. A restart picks the side whose
    // source hash actually exists; the last successful undo is never lost.
    await writeSession(project, staged);
    try { await atomicSource(project, file, current.hash, bytes, current.mode, validate); }
    catch (error) { await writeSession(project, session).catch(() => {}); throw error; }
    try {
      const files = await listInputs(project.root);
      nextState.statFingerprint = await contentFingerprint(project.root, files) === nextState.currentFingerprint ? await sourceFingerprint(project.root, files) : null;
    } catch { nextState.statFingerprint = null; }
    const committed = { ...session, state: nextState, transaction: null };
    this.#sessions.set(this.#key(project), committed);
    this.invalidate();
    // A failure here is recoverable from the already durable staged record.
    await writeSession(project, committed).catch(() => {});
  }

  async undo(project, id, validate) {
    await validate();
    const session = await this.#load(project);
    const record = session?.state.undo;
    if (record?.id === id) {
      const verify = () => this.#verify(project, session, validate);
      await verify();
      const current = await readSource(project.root, record.file), before = Buffer.from(record.before, 'base64');
      if (current.hash !== record.afterHash || digest(before) !== record.beforeHash) throw changed();
      const patches = clone(record.beforePatches);
      if (Buffer.from(patchedContent(session, record.file, patches)).compare(before) !== 0) throw changed();
      const nextState = { revision: randomUUID(), patches, currentFingerprint: record.beforeFingerprint, statFingerprint: null, undo: null, hasActivity: true };
      await this.#saveSource(project, session, record.file, current, before, nextState, verify);
      return { id, file: record.file };
    }
    // Compatibility with the one-shot undo written by v0.5.x. Its old format
    // has no base offsets, so after restoring it a PDF update is required.
    if (session?.state.hasActivity) throw new HttpError(409, '取り消せる直接修正がありません。');
    const legacy = await readUndo(project);
    if (!legacy || legacy.id !== id) throw new HttpError(409, '取り消せる直接修正がありません。');
    const current = await readSource(project.root, legacy.file);
    if (current.hash !== legacy.afterHash) throw changed();
    await atomicSource(project, legacy.file, legacy.afterHash, legacy.before, current.mode, validate);
    this.invalidate(true);
    await atomicMetadata(project, null).catch(() => {});
    return { id, file: legacy.file };
  }

  async status(project) {
    if (!project) return null;
    try {
      const session = await this.#load(project);
      if (session && !session.state.statFingerprint) return null;
      const record = session?.state.undo || (!session?.state.hasActivity ? await readUndo(project) : null);
      if (record && (await readSource(project.root, record.file)).hash === record.afterHash) return { id: record.id, file: record.file };
    } catch { /* changed/deleted/unsafe file */ }
    return null;
  }
}
