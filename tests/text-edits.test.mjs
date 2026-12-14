import test from 'node:test';
import assert from 'node:assert/strict';
import { literalRanges, escapeLiteral } from '../lib/text-edits.mjs';

test('日本語の行折り返しと見出し引数は原稿の正確な範囲を返す', () => {
  const source = '\\section{安全な見出しです}\r\n最初の文章です。\r\n続く文章です。\r\n';
  const quote = '最初の文章です。続く文章です。';
  const [range] = literalRanges(source, quote);
  assert.equal(source.slice(range.start, range.end), '最初の文章です。\r\n続く文章です。');
  assert.deepEqual([range.line, range.endLine], [2, 3]);
  assert.equal(literalRanges(source, '安全な見出しです').length, 1);
});

test('数式、コード、マクロ、コマンドを跨ぐ選択を拒否する', () => {
  for (const source of [
    '$対象の文章です$', '$$対象の文章です$$', '\\(対象の文章です\\)', '\\[対象の文章です\\]',
    '\\begin{align}対象の文章です\\end{align}', '\\ensuremath{対象の文章です}',
    '\\verb|対象の文章です|', '\\verb*|対象の文章です|',
    '\\begin{verbatim}対象の文章です\\end{verbatim}',
    '\\begin{lstlisting}対象の文章です\\end{lstlisting}',
    '\\begin{minted}{text}対象の文章です\\end{minted}',
    '\\newcommand{\\test}{対象の文章です}', '\\def\\test#1{対象の文章です}',
    '\\mycustom{対象の文章です}', '対象の\\textbf{文章}です',
    '対象の文章です \\mycustom',
  ]) assert.equal(literalRanges(source, '対象の文章です').length, 0, source);
});

test('単純なinline数式の前後にある普通の文章だけは候補にできる', () => {
  const source = '行列 $A$ は原因への対応を表し、$\\varepsilon$ は観測に含まれる誤差です。';
  const [range] = literalRanges(source, 'は観測に含まれる誤差です。');
  assert.equal(source.slice(range.start, range.end), 'は観測に含まれる誤差です。');
  assert.equal(range.besideMath, true);
  assert.equal(literalRanges(source, 'A').length, 0);
  assert.equal(literalRanges(source, 'ε').length, 0);
  assert.equal(literalRanges(source, '対応を表し、ε は観測').length, 0);
  assert.equal(literalRanges('未知の式 $\\custom{value}$ の横の本文です。', '横の本文です。').length, 0);
});

test('Latin空白と段落境界は無視せず、UTF-16 offsetとemojiを保持する', () => {
  assert.equal(literalRanges('longword prose', 'longwordprose').length, 0);
  assert.equal(literalRanges('longwordprose', 'longword prose').length, 0);
  assert.equal(literalRanges('前の文章です。\n\n次の文章です。', '前の文章です。次の文章です。').length, 0);
  const source = '前😀対象😀の文章です。後';
  const [match] = literalRanges(source, '対象😀の文章です。');
  assert.equal(source.slice(match.start, match.end), '対象😀の文章です。');
});

test('PDF抽出時に加わったCJKや数字の隣の空白だけを照合時に除く', () => {
  const source = 'ここでは、動作確認のために生成した60点の合成データを使います。';
  const [range] = literalRanges(source, 'ここでは、 動作確認のために生成した60 点の合成データを使います。');
  assert.equal(range.original, source);
  assert.equal(source.slice(range.start, range.end), source);
});

test('SyncTeX近傍行は連続した安全な文章の範囲だけで許容する', () => {
  const quote = '編集対象の文章です。';
  const source = `前の段落です。\n\n段落の最初の文章です。\n${quote}\n続く文章です。\n\n次の段落です。`;
  const [range] = literalRanges(source, quote);
  assert.deepEqual([range.line, range.contextStartLine, range.contextEndLine], [4, 3, 5]);
  const [withMath] = literalRanges(`数式 $x$ の文章です。\n${quote}`, quote);
  assert.equal(withMath.contextStartLine, 2);
  const [withMacro] = literalRanges(`\\textbf{前の文章です。}\n${quote}`, quote);
  assert.deepEqual([withMacro.line, withMacro.contextStartLine], [2, 2]);
  const [withSuffix] = literalRanges(`$x$ plainSuffix\n${quote}`, quote);
  assert.equal(withSuffix.contextStartLine, 2);
});

test('全てのTeX特殊文字をliteral化し、そのliteralを再度選択できる', () => {
  const plain = '特殊記号 % & _ $ # { } \\ ^ ~ と $& を表示。';
  const escaped = escapeLiteral(plain);
  assert.equal(escaped, '特殊記号 \\% \\& \\_ \\$ \\# \\{ \\} \\textbackslash{} \\textasciicircum{} \\textasciitilde{} と \\$\\& を表示。');
  const [match] = literalRanges(`前文。${escaped}後文。`, plain);
  assert.ok(match);
  assert.equal(`前文。${escaped}後文。`.slice(match.start, match.end), escaped);
});
