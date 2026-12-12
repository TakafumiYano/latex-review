import { getDocument, GlobalWorkerOptions, TextLayer } from '/vendor/pdfjs/build/pdf.mjs';

GlobalWorkerOptions.workerSrc = '/vendor/pdfjs/build/pdf.worker.mjs';

const $ = (id) => document.getElementById(id);
const escapeHtml = (value = '') => String(value).replace(/[&<>"']/g, (character) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[character]));
const state = { project: null, comments: [], job: null, environment: {} };
let pdf = null;
let pdfKey = '';
let pdfGeneration = 0;
let layoutGeneration = 0;
let pageObserver = null;
let pageViews = [];
let zoom = 1;
let tool = 'text';
let filter = 'active';
let selectedIds = new Set();
let composer = null;
let reanchorComment = null;
let composerGeneration = 0;
let lastCommentsKey = '';
let lastJobKey = '';
let dismissedJob = null;
let polling = false;
let toastTimer;
let regionDrag = null;
let currentPage = 1;
let focusId = null;
let hasConnected = false;
let fetchingPDF = false;

const isBusy = () => state.job?.status === 'running';
const editableComments = () => state.comments.filter((comment) => !['resolved', 'running'].includes(comment.status) && !isStale(comment));
const isStale = (comment) => comment.anchor?.kind !== 'document' && Boolean(comment.stale || (comment.anchor?.buildId && state.project?.pdfBuildId && comment.anchor.buildId !== state.project.pdfBuildId));

async function api(path, options = {}) {
  const response = await fetch(path, { cache: 'no-store', ...options, headers: { 'Content-Type': 'application/json', ...options.headers } });
  const result = await response.json().catch(() => ({}));
  if (!response.ok) throw new Error(typeof result.error === 'string' ? result.error : result.error?.message || result.message || `リクエストに失敗しました（${response.status}）`);
  return result;
}

function toast(message, error = false) {
  clearTimeout(toastTimer);
  $('toast').textContent = message;
  $('toast').classList.toggle('is-error', error);
  $('toast').hidden = false;
  toastTimer = setTimeout(() => { $('toast').hidden = true; }, error ? 6500 : 3800);
}

async function refreshState() {
  if (polling) return;
  polling = true;
  try {
    applyState(await api('/api/state'));
    $('connection-status').innerHTML = '<i></i>ローカル';
    $('connection-status').classList.remove('offline');
    hasConnected = true;
  } catch (error) {
    $('connection-status').innerHTML = '<i></i>接続を確認中';
    $('connection-status').classList.add('offline');
    if (!hasConnected) {
      $('project-name').textContent = 'ローカルサーバーへ接続できません';
      $('viewer-hint').textContent = error.message;
    }
  } finally { polling = false; }
}

function applyState(next) {
  const oldRoot = state.project?.root;
  Object.assign(state, next);
  state.comments ||= [];
  state.environment ||= {};
  if (oldRoot && oldRoot !== state.project?.root) {
    selectedIds.clear();
    closeComposer();
    zoom = 1;
  }
  $('project-name').textContent = state.project?.mainFile ? `${state.project.root.split('/').filter(Boolean).pop()} / ${state.project.mainFile}` : 'ローカルの原稿を開く';
  $('project-name').title = state.project?.root || '';
  $('build-button').disabled = !state.project?.root || isBusy();
  $('open-project').disabled = isBusy();
  $('document-comment').disabled = !state.project?.root || isBusy();
  $('tool-text').disabled = !pdf;
  $('tool-region').disabled = !pdf;
  $('view-source-button').disabled = !state.project?.mainFile;
  $('empty-demo').hidden = !state.environment.demoRoot;
  $('load-demo').hidden = !state.environment.demoRoot;
  const warning = state.project?.pdfStale ? '原稿と表示中のPDFが一致していません。「PDFを更新」してから、新しい箇所へのコメントを追加してください。' : '';
  $('document-notice').textContent = warning;
  $('document-notice').hidden = !warning;
  const nextKey = state.project?.pdfUrl ? `${state.project.root}|${state.project.pdfUrl}|${state.project.pdfBuildId || ''}` : '';
  if (nextKey !== pdfKey) {
    pdfKey = nextKey;
    void loadPDF(state.project?.pdfUrl);
  }
  const commentsKey = JSON.stringify([state.comments, state.project?.pdfBuildId, state.job?.status]);
  if (commentsKey !== lastCommentsKey) {
    lastCommentsKey = commentsKey;
    selectedIds = new Set([...selectedIds].filter((id) => editableComments().some((comment) => comment.id === id)));
    renderComments();
    drawAnnotations();
  }
  updateDispatch();
  renderJob();
}

async function loadPDF(url) {
  const generation = ++pdfGeneration;
  pageObserver?.disconnect();
  for (const view of pageViews) view.renderTask?.cancel();
  pageViews = [];
  const previousPDF = pdf;
  pdf = null;
  previousPDF?.destroy().catch(() => {});
  $('pdf-pages').replaceChildren();
  $('page-total').textContent = '/ —';
  $('page-input').value = '1';
  currentPage = 1;
  $('empty-document').hidden = Boolean(url);
  $('pdf-pages').hidden = !url;
  if (!url) return;
  fetchingPDF = true;
  $('pdf-pages').innerHTML = '<p class="loading-text">PDFを読み込んでいます…</p>';
  try {
    const loading = getDocument({ url, cMapUrl: '/vendor/pdfjs/cmaps/', cMapPacked: true, standardFontDataUrl: '/vendor/pdfjs/standard_fonts/', wasmUrl: '/vendor/pdfjs/wasm/' });
    const loaded = await loading.promise;
    if (generation !== pdfGeneration) { await loaded.destroy(); return; }
    pdf = loaded;
    $('page-total').textContent = `/ ${pdf.numPages}`;
    $('page-input').max = String(pdf.numPages);
    $('tool-text').disabled = false;
    $('tool-region').disabled = false;
    await renderPages(generation);
  } catch (error) {
    if (generation !== pdfGeneration) return;
    $('pdf-pages').innerHTML = `<div class="pdf-error">PDFを表示できませんでした。<br />${escapeHtml(error.message)}<br />「PDFを更新」から再生成できます。</div>`;
  } finally { if (generation === pdfGeneration) fetchingPDF = false; }
}

async function renderPages(generation = pdfGeneration) {
  if (!pdf) return;
  const layout = ++layoutGeneration;
  pageObserver?.disconnect();
  for (const view of pageViews) view.renderTask?.cancel();
  const doc = pdf;
  const oldPage = currentPage;
  const views = [];
  $('pdf-pages').replaceChildren();
  const firstPage = await doc.getPage(1);
  if (generation !== pdfGeneration || doc !== pdf || layout !== layoutGeneration) return;
  const initialViewport = firstPage.getViewport({ scale: 1 });
  const availableWidth = Math.max(180, $('pdf-scroll').clientWidth - (innerWidth <= 620 ? 32 : innerWidth <= 1150 ? 44 : 72));
  const fitScale = Math.min(1.5, availableWidth / initialViewport.width);
  const scale = fitScale * zoom;
  $('zoom-reset').textContent = zoom === 1 ? '幅に合わせる' : `${Math.round(zoom * 100)}%`;
  const fragment = document.createDocumentFragment();
  for (let number = 1; number <= doc.numPages; number++) {
    const page = number === 1 ? firstPage : await doc.getPage(number);
    if (generation !== pdfGeneration || doc !== pdf || layout !== layoutGeneration) return;
    const viewport = page.getViewport({ scale });
    const nativeViewport = page.getViewport({ scale: 1 });
    const element = document.createElement('div');
    element.className = `pdf-page${tool === 'region' ? ' region-mode' : ''}`;
    element.dataset.page = number;
    element.style.width = `${viewport.width}px`;
    element.style.height = `${viewport.height}px`;
    element.style.setProperty('--scale-factor', scale);
    element.style.setProperty('--total-scale-factor', scale);
    element.innerHTML = `<div class="page-loading">ページ ${number}</div><canvas aria-label="PDF ${number}ページ"></canvas><div class="textLayer"></div><div class="annotation-layer"></div><span class="page-number-label">${number}</span>`;
    fragment.append(element);
    views.push({ number, page, viewport, nativeViewport, element, ready: false, rendering: false, generation });
  }
  pageViews = views;
  $('pdf-pages').append(fragment);
  pageObserver = new IntersectionObserver((entries) => {
    for (const entry of entries) {
      if (!entry.isIntersecting) continue;
      const view = pageViews.find((item) => item.element === entry.target);
      if (view && !view.ready && !view.rendering) void renderPage(view);
    }
  }, { root: $('pdf-scroll'), rootMargin: '700px 0px' });
  pageViews.forEach((view) => pageObserver.observe(view.element));
  drawAnnotations();
  if (oldPage > 1) jumpToPage(Math.min(oldPage, pageViews.length), false);
}

async function renderPage(view) {
  view.rendering = true;
  const canvas = view.element.querySelector('canvas');
  const ratio = Math.min(window.devicePixelRatio || 1, 2);
  canvas.width = Math.round(view.viewport.width * ratio);
  canvas.height = Math.round(view.viewport.height * ratio);
  try {
    view.renderTask = view.page.render({ canvasContext: canvas.getContext('2d'), viewport: view.viewport, transform: ratio !== 1 ? [ratio, 0, 0, ratio, 0, 0] : null });
    await view.renderTask.promise;
    if (view.generation !== pdfGeneration || !view.element.isConnected) return;
    const content = await view.page.getTextContent();
    const textLayer = new TextLayer({ textContentSource: content, container: view.element.querySelector('.textLayer'), viewport: view.viewport });
    await textLayer.render();
    view.ready = true;
    view.element.querySelector('.page-loading')?.remove();
  } catch (error) {
    if (error.name !== 'RenderingCancelledException' && view.element.isConnected) {
      view.element.querySelector('.page-loading').textContent = `表示エラー: ${error.message}`;
    }
  } finally { view.rendering = false; }
}

function jumpToPage(number, smooth = true) {
  const view = pageViews.find((item) => item.number === number);
  if (!view) return;
  $('pdf-scroll').scrollTo({ top: Math.max(0, view.element.offsetTop - 25), behavior: smooth ? 'smooth' : 'instant' });
  currentPage = number;
  $('page-input').value = number;
}

function setTool(next) {
  tool = next;
  for (const name of ['text', 'region']) {
    $(`tool-${name}`).classList.toggle('is-active', name === tool);
    $(`tool-${name}`).setAttribute('aria-pressed', String(name === tool));
  }
  for (const view of pageViews) view.element.classList.toggle('region-mode', tool === 'region');
  $('viewer-hint').textContent = tool === 'region' ? '数式・図表などをドラッグして囲み、コメントを追加' : '文字を選択して、修正したい内容をコメント';
  window.getSelection()?.removeAllRanges();
}

function makeAnchor(kind, view, rects, quote = '') {
  return { kind, page: view?.number || null, rects: rects || [], quote, buildId: state.project?.pdfBuildId || null, ...(view ? { pageWidth: view.nativeViewport.width, pageHeight: view.nativeViewport.height, rotation: view.page.rotate || 0 } : {}) };
}

function canAddAnchor() {
  if (isBusy()) { toast('処理が終わってから、新しい箇所にコメントしてください。'); return false; }
  if (state.project?.pdfStale) { toast('先に「PDFを更新」して、原稿とPDFを揃えてください。'); return false; }
  return true;
}

function selectedTextAnchor() {
  if (tool !== 'text' || !pdf || regionDrag) return;
  const selection = window.getSelection();
  if (!selection || selection.isCollapsed || !selection.rangeCount || !selection.toString().trim()) return;
  const range = selection.getRangeAt(0);
  const startElement = range.startContainer.nodeType === Node.ELEMENT_NODE ? range.startContainer : range.startContainer.parentElement;
  const endElement = range.endContainer.nodeType === Node.ELEMENT_NODE ? range.endContainer : range.endContainer.parentElement;
  const startPage = startElement?.closest('.pdf-page');
  const endPage = endElement?.closest('.pdf-page');
  if (!startPage || !endPage) return;
  if (startPage !== endPage) { toast('ページをまたぐ場合は、ページごとにコメントを付けてください。'); return; }
  if (!canAddAnchor()) return;
  const view = pageViews.find((item) => item.element === startPage);
  const bounds = startPage.getBoundingClientRect();
  const rects = [...range.getClientRects()].filter((rect) => rect.width > 1 && rect.height > 1).map((rect) => ({ x: Math.max(0, (rect.left - bounds.left) / bounds.width), y: Math.max(0, (rect.top - bounds.top) / bounds.height), width: Math.min(rect.width / bounds.width, 1), height: Math.min(rect.height / bounds.height, 1) }));
  if (!rects.length) return;
  const quote = selection.toString().trim();
  const textContent = startPage.querySelector('.textLayer').textContent;
  const position = textContent.indexOf(quote);
  const anchor = makeAnchor('text', view, rects, quote);
  if (position >= 0) { anchor.before = textContent.slice(Math.max(0, position - 100), position); anchor.after = textContent.slice(position + quote.length, position + quote.length + 100); }
  openComposer(anchor);
  selection.removeAllRanges();
}

function startRegion(event) {
  if (tool !== 'region' || event.button !== 0 || !pdf) return;
  const element = event.target.closest('.pdf-page');
  if (!element || event.target.closest('.annotation-rect') || !canAddAnchor()) return;
  event.preventDefault();
  const bounds = element.getBoundingClientRect();
  const selection = document.createElement('div');
  selection.className = 'region-selection';
  element.append(selection);
  regionDrag = { view: pageViews.find((item) => item.element === element), startX: Math.max(0, Math.min(1, (event.clientX - bounds.left) / bounds.width)), startY: Math.max(0, Math.min(1, (event.clientY - bounds.top) / bounds.height)), bounds, selection, pointerId: event.pointerId };
  element.setPointerCapture(event.pointerId);
  updateRegion(event);
}

function updateRegion(event) {
  if (!regionDrag || event.pointerId !== regionDrag.pointerId) return;
  const { bounds, startX, startY, selection } = regionDrag;
  const endX = Math.max(0, Math.min(1, (event.clientX - bounds.left) / bounds.width));
  const endY = Math.max(0, Math.min(1, (event.clientY - bounds.top) / bounds.height));
  const rect = { x: Math.min(startX, endX), y: Math.min(startY, endY), width: Math.abs(endX - startX), height: Math.abs(endY - startY) };
  regionDrag.rect = rect;
  Object.assign(selection.style, { left: `${rect.x * 100}%`, top: `${rect.y * 100}%`, width: `${rect.width * 100}%`, height: `${rect.height * 100}%` });
}

function finishRegion(event) {
  if (!regionDrag || event.pointerId !== regionDrag.pointerId) return;
  updateRegion(event);
  const drag = regionDrag;
  regionDrag = null;
  drag.selection.remove();
  drag.view.element.releasePointerCapture(event.pointerId);
  if (drag.rect.width * drag.bounds.width < 8 || drag.rect.height * drag.bounds.height < 8) return;
  const canvas = drag.view.element.querySelector('canvas');
  let imageData;
  if (drag.view.ready && canvas.width && canvas.height) {
    const crop = document.createElement('canvas');
    crop.width = Math.max(1, Math.round(drag.rect.width * canvas.width));
    crop.height = Math.max(1, Math.round(drag.rect.height * canvas.height));
    crop.getContext('2d').drawImage(canvas, drag.rect.x * canvas.width, drag.rect.y * canvas.height, drag.rect.width * canvas.width, drag.rect.height * canvas.height, 0, 0, crop.width, crop.height);
    imageData = crop.toDataURL('image/png');
  }
  openComposer(makeAnchor('region', drag.view, [drag.rect]), imageData);
}

function drawAnnotations() {
  for (const view of pageViews) {
    const layer = view.element.querySelector('.annotation-layer');
    layer.replaceChildren();
    const comments = state.comments.filter((comment) => comment.anchor?.page === view.number && comment.status !== 'resolved' && !isStale(comment));
    for (const comment of comments) {
      for (const rect of comment.anchor.rects || []) {
        const annotation = makeRect(rect, `annotation-rect ${comment.status === 'review' ? 'review' : ''} ${focusId === comment.id ? 'focused' : ''}`);
        annotation.title = comment.text;
        annotation.dataset.commentId = comment.id;
        annotation.addEventListener('click', (event) => { event.stopPropagation(); focusComment(comment.id); });
        layer.append(annotation);
      }
    }
    if (composer?.anchor.page === view.number && composer.anchor.buildId === state.project?.pdfBuildId) {
      for (const rect of composer.anchor.rects || []) layer.append(makeRect(rect, 'annotation-rect draft'));
    }
  }
}

function makeRect(rect, className) {
  const element = document.createElement('div');
  element.className = className;
  Object.assign(element.style, { left: `${rect.x * 100}%`, top: `${rect.y * 100}%`, width: `${rect.width * 100}%`, height: `${rect.height * 100}%` });
  return element;
}

async function openComposer(anchor, imageData, existing) {
  if (composer && $('comment-text').value.trim() && !existing) {
    toast('入力中のコメントを保存するか閉じてから、次の箇所を選択してください。');
    drawAnnotations();
    return;
  }
  const anchorChanged = Boolean(reanchorComment && !existing);
  if (anchorChanged) {
    existing = { ...reanchorComment, anchor, source: null };
    reanchorComment = null;
    $('reanchor-notice').hidden = true;
  }
  const generation = ++composerGeneration;
  composer = { anchor, imageData, id: existing?.id || null, source: existing?.source || null, anchorChanged };
  $('comment-composer').hidden = false;
  $('composer-target').textContent = `${existing ? 'コメントを編集 · ' : ''}${anchor.kind === 'document' ? '文書全体' : `${anchor.page}ページ · ${anchor.kind === 'region' ? '選択した範囲' : '選択した本文'}`}`;
  $('composer-quote').textContent = anchor.quote || '';
  $('composer-quote').hidden = !anchor.quote;
  $('comment-text').value = existing?.text || '';
  $('comment-save').textContent = existing ? '変更を保存' : 'コメントを保存';
  $('composer-source').textContent = anchor.kind === 'document' ? '' : '対応する原稿を確認中…';
  $('composer-source').hidden = anchor.kind === 'document';
  $('empty-comments').hidden = true;
  $('comments-scroll').scrollTo({ top: 0, behavior: 'smooth' });
  drawAnnotations();
  $('comment-text').focus({ preventScroll: true });
  if (anchor.kind === 'document') return;
  try {
    const source = existing?.source || await api('/api/anchor', { method: 'POST', body: JSON.stringify({ anchor }) });
    if (generation !== composerGeneration || !composer) return;
    composer.source = source;
    $('composer-source').replaceChildren();
    if (source?.file) {
      const button = document.createElement('button');
      button.type = 'button';
      button.textContent = `${source.file}${source.line ? `:${source.line}` : ''}${source.confidence === 'low' ? ' · 対応箇所は候補です' : ''} ↗`;
      button.title = source.excerpt || '';
      button.addEventListener('click', () => showSource(source.file, source.line));
      $('composer-source').append(button);
    } else { $('composer-source').textContent = '原稿の対応箇所を特定できません。指示に章名や対象を添えてください。'; }
  } catch { if (generation === composerGeneration) $('composer-source').textContent = '原稿の位置は、修正時にCodexが確認します。'; }
}

function closeComposer() {
  composerGeneration++;
  composer = null;
  reanchorComment = null;
  $('reanchor-notice').hidden = true;
  $('comment-composer').hidden = true;
  $('comment-text').value = '';
  drawAnnotations();
  renderComments();
}

async function saveComment(event) {
  event?.preventDefault();
  if (!composer || !$('comment-text').value.trim()) return;
  const current = composer;
  const previousIds = new Set(state.comments.map((comment) => comment.id));
  $('comment-save').disabled = true;
  try {
    const payload = { text: $('comment-text').value.trim(), ...(!current.id || current.anchorChanged ? { anchor: current.anchor, ...(current.imageData ? { imageData: current.imageData } : {}) } : {}) };
    const result = await api(current.id ? `/api/comments/${encodeURIComponent(current.id)}` : '/api/comments', { method: current.id ? 'PATCH' : 'POST', body: JSON.stringify(payload) });
    const comment = result.comment || (Array.isArray(result.comments) ? result.comments.find((item) => current.id ? item.id === current.id : !previousIds.has(item.id)) : result);
    if (comment?.id) selectedIds.add(comment.id);
    if (result.project) applyState(result);
    closeComposer();
    await refreshState();
    toast(current.id ? 'コメントを更新しました。' : 'コメントを保存しました。');
  } catch (error) { toast(error.message, true); }
  finally { $('comment-save').disabled = false; }
}

function renderComments() {
  const comments = state.comments.filter((comment) => filter === 'all' || (filter === 'review' ? comment.status === 'review' : comment.status !== 'resolved'));
  $('comment-count').textContent = state.comments.length;
  $('active-count').textContent = state.comments.filter((comment) => comment.status !== 'resolved').length;
  $('review-count').textContent = state.comments.filter((comment) => comment.status === 'review').length;
  $('empty-comments').hidden = comments.length > 0 || Boolean(composer);
  $('empty-comments').querySelector('h3').textContent = filter === 'review' ? '確認待ちのコメントはありません' : state.comments.length ? 'この表示条件のコメントはありません' : 'まだコメントはありません';
  $('empty-comments').querySelector('p').innerHTML = filter === 'review' ? 'Codexの修正が終わると、<br />ここで内容を確認できます。' : 'PDFで文字を選択するか、<br />上の「＋」から文書全体に指示できます。';
  const labels = { open: '未対応', running: '修正中', review: '確認待ち', resolved: '確認済み', failed: '要確認' };
  $('comments-list').innerHTML = comments.map((comment) => {
    const source = comment.source || {};
    const location = comment.anchor?.kind === 'document' ? '文書全体' : `${comment.anchor?.page || '?'}ページ · ${comment.anchor?.kind === 'region' ? '範囲' : '本文'}`;
    const rawResult = typeof comment.result === 'string' ? comment.result : comment.result?.summary || comment.result?.message || '';
    const result = rawResult.replace(/\[([^\]]+)\]\([^)]*\)/g, '$1').replace(/`([^`]+)`/g, '$1');
    return `<article class="comment-card ${selectedIds.has(comment.id) ? 'is-selected' : ''} ${comment.status === 'resolved' ? 'is-resolved' : ''} ${focusId === comment.id ? 'is-focused' : ''}" data-id="${escapeHtml(comment.id)}"><div class="comment-top"><input type="checkbox" class="comment-select" aria-label="このコメントを修正対象に選ぶ" ${selectedIds.has(comment.id) ? 'checked' : ''} ${['resolved', 'running'].includes(comment.status) || isStale(comment) || isBusy() ? 'disabled' : ''} /><button class="comment-location" data-action="locate">${escapeHtml(location)}</button><span class="comment-status ${escapeHtml(comment.status)}">${labels[comment.status] || escapeHtml(comment.status)}</span></div>${comment.anchor?.quote ? `<blockquote class="comment-quote">${escapeHtml(comment.anchor.quote)}</blockquote>` : ''}<p class="comment-body">${escapeHtml(comment.text)}</p>${source.file ? `<button class="comment-source-link" data-action="source" title="対応する原稿を開く">${escapeHtml(source.file)}${source.line ? `:${source.line}` : ''}${source.confidence === 'low' ? ' · 候補' : ''} ↗</button>` : ''}${isStale(comment) && comment.anchor?.kind !== 'document' ? '<p class="stale-anchor">PDFが更新されています。再度修正する場合は、位置を選び直してください。</p><button class="reanchor-button" data-action="reanchor">位置を選び直す</button>' : ''}${result ? `<details class="comment-result"><summary class="comment-result-label">Codexの対応を表示</summary><div>${escapeHtml(result)}</div></details>` : ''}<div class="comment-actions"><button data-action="edit" ${isBusy() ? 'disabled' : ''}>編集</button><button data-action="delete" ${isBusy() ? 'disabled' : ''}>削除</button>${comment.status === 'resolved' ? '<button class="resolve-button" data-action="reopen">未完了に戻す</button>' : `<button class="resolve-button" data-action="resolve" ${comment.status === 'running' || isBusy() ? 'disabled' : ''}>✓ 確認済みにする</button>`}</div></article>`;
  }).join('');
  updateDispatch();
}

function updateDispatch() {
  const eligible = editableComments();
  $('selected-count').textContent = `${selectedIds.size}件選択`;
  $('select-all').checked = eligible.length > 0 && eligible.every((comment) => selectedIds.has(comment.id));
  $('select-all').indeterminate = selectedIds.size > 0 && !$('select-all').checked;
  $('select-all').disabled = !eligible.length || isBusy();
  $('revise-button').disabled = !selectedIds.size || isBusy();
  $('revise-button').innerHTML = isBusy() ? '<span aria-hidden="true">↻</span> 処理中…' : '<span aria-hidden="true">↗</span> 選択したコメントをCodexへ';
}

function focusComment(id) {
  focusId = id;
  const comment = state.comments.find((item) => item.id === id);
  if (!comment) return;
  if (filter === 'review' && comment.status !== 'review') setFilter('active');
  renderComments();
  const card = [...$('comments-list').children].find((element) => element.dataset.id === id);
  card?.scrollIntoView({ behavior: 'smooth', block: 'nearest' });
  drawAnnotations();
}

function setFilter(next) {
  filter = next;
  document.querySelectorAll('[data-filter]').forEach((button) => button.classList.toggle('is-active', button.dataset.filter === filter));
  renderComments();
}

async function commentAction(event) {
  const card = event.target.closest('.comment-card');
  if (!card) return;
  const comment = state.comments.find((item) => item.id === card.dataset.id);
  if (!comment) return;
  if (event.target.matches('.comment-select')) {
    if (event.target.checked) selectedIds.add(comment.id); else selectedIds.delete(comment.id);
    card.classList.toggle('is-selected', event.target.checked);
    updateDispatch();
    return;
  }
  const button = event.target.closest('[data-action]');
  if (!button) return;
  const action = button.dataset.action;
  if (action === 'reanchor') {
    if (isBusy()) { toast('処理が終わってから、位置を選び直してください。'); return; }
    closeComposer();
    reanchorComment = comment;
    $('reanchor-notice').hidden = false;
    $('comments-scroll').scrollTo({ top: 0, behavior: 'smooth' });
    setTool(comment.anchor?.kind === 'region' ? 'region' : 'text');
    toast('最新のPDF上で、対象箇所を選び直してください。');
    return;
  }
  if (action === 'edit') { openComposer(comment.anchor, undefined, comment); return; }
  if (action === 'source') { showSource(comment.source.file, comment.source.line); return; }
  if (action === 'locate') {
    focusComment(comment.id);
    if (comment.anchor?.page && !isStale(comment)) jumpToPage(comment.anchor.page);
    else if (isStale(comment)) toast('PDFが更新されています。原稿へのリンクで対象箇所を確認できます。');
    return;
  }
  button.disabled = true;
  try {
    if (action === 'delete') {
      await api(`/api/comments/${encodeURIComponent(comment.id)}`, { method: 'DELETE' });
      selectedIds.delete(comment.id);
      if (composer?.id === comment.id) closeComposer();
      toast('コメントを削除しました。');
    } else {
      await api(`/api/comments/${encodeURIComponent(comment.id)}`, { method: 'PATCH', body: JSON.stringify({ status: action === 'resolve' ? 'resolved' : 'open' }) });
      if (action === 'resolve') selectedIds.delete(comment.id);
    }
    await refreshState();
  } catch (error) { toast(error.message, true); button.disabled = false; }
}

function renderJob() {
  const job = state.job;
  const jobKey = JSON.stringify(job);
  if (jobKey === lastJobKey) return;
  const previousKey = lastJobKey;
  lastJobKey = jobKey;
  if (!job || job.id === dismissedJob) { $('job-panel').hidden = true; return; }
  if (job.id !== $('job-panel').dataset.jobId) {
    $('job-panel').dataset.jobId = job.id;
    $('job-panel').classList.remove('is-collapsed');
  }
  $('job-panel').hidden = false;
  $('job-indicator').className = `job-indicator ${job.status}`;
  const names = { build: 'PDFを生成', revise: 'Codexで修正', revision: 'Codexで修正' };
  const statuses = { running: '中', completed: 'しました', failed: 'できませんでした', cancelled: 'を停止しました' };
  $('job-title').textContent = `${names[job.type] || '処理'}${statuses[job.status] || ''}`;
  $('job-phase').textContent = job.status === 'running' ? job.phase || '' : '';
  $('cancel-job').hidden = job.status !== 'running';
  $('close-job').hidden = job.status === 'running';
  $('job-summary').textContent = typeof job.summary === 'string' ? job.summary : '';
  $('job-summary').hidden = !$('job-summary').textContent;
  $('job-error').textContent = typeof job.error === 'string' ? job.error : job.error?.message || '';
  $('job-error').hidden = !$('job-error').textContent;
  const log = Array.isArray(job.log) ? job.log.map((entry) => typeof entry === 'string' ? entry : entry.message || JSON.stringify(entry)).join('\n') : String(job.log || '');
  const atBottom = $('job-log').scrollTop + $('job-log').clientHeight >= $('job-log').scrollHeight - 30;
  $('job-log').textContent = log || (job.status === 'running' ? '実行を準備しています…' : 'ログはありません。');
  if (atBottom) $('job-log').scrollTop = $('job-log').scrollHeight;
  if (previousKey && job.status === 'completed' && ['revise', 'revision'].includes(job.type)) selectedIds.clear();
  if (job.status === 'completed') $('job-panel').classList.add('is-collapsed');
  updateDispatch();
}

async function startJob(path, body = {}) {
  try {
    dismissedJob = null;
    const next = await api(path, { method: 'POST', body: JSON.stringify(body) });
    if (next.project || next.comments || next.environment) applyState(next);
    else if (next.job) { state.job = next.job; renderJob(); }
    else if (next.id && next.status) { state.job = next; renderJob(); }
    await refreshState();
  } catch (error) { toast(error.message, true); }
}

function showProject() {
  $('project-root').value = state.project?.root || '';
  $('main-file').value = state.project?.mainFile || '';
  $('engine').value = ['latexmk', 'tectonic'].includes(state.project?.engine) ? state.project.engine : 'auto';
  $('project-error').hidden = true;
  $('tex-files').innerHTML = (state.project?.files || []).filter((file) => typeof file === 'string' && file.endsWith('.tex')).map((file) => `<option value="${escapeHtml(file)}"></option>`).join('');
  $('project-dialog').showModal();
}

async function openProject(body) {
  $('project-submit').disabled = true;
  $('load-demo').disabled = true;
  $('empty-demo').disabled = true;
  $('project-error').hidden = true;
  try {
    const next = await api('/api/project', { method: 'POST', body: JSON.stringify(body) });
    selectedIds.clear();
    closeComposer();
    dismissedJob = null;
    if (next.project) applyState(next);
    await refreshState();
    $('project-dialog').close();
    if (state.project?.root && !state.project.pdfUrl && !isBusy()) await startJob('/api/build');
  } catch (error) {
    if ($('project-dialog').open) { $('project-error').textContent = error.message; $('project-error').hidden = false; }
    else toast(error.message, true);
  } finally { $('project-submit').disabled = false; $('load-demo').disabled = false; $('empty-demo').disabled = false; }
}

async function showSource(file, line) {
  $('source-title').textContent = file;
  $('source-location').textContent = line ? `${line}行目付近 · 読み取り専用` : '読み取り専用';
  $('source-content').textContent = '読み込んでいます…';
  if (!$('source-dialog').open) $('source-dialog').showModal();
  try {
    const result = await api(`/api/source?file=${encodeURIComponent(file)}`);
    $('source-content').innerHTML = String(result.content || '').split('\n').map((text, index) => `<span class="source-line ${index + 1 === Number(line) ? 'is-highlighted' : ''}"><span class="source-line-number">${index + 1}</span>${escapeHtml(text) || ' '}</span>`).join('');
    $('source-content').querySelector('.is-highlighted')?.scrollIntoView({ block: 'center' });
  } catch (error) { $('source-content').textContent = error.message; }
}

$('open-project').addEventListener('click', showProject);
$('empty-open').addEventListener('click', showProject);
document.querySelectorAll('[data-close-dialog]').forEach((button) => button.addEventListener('click', () => button.closest('dialog').close()));
$('project-form').addEventListener('submit', (event) => { event.preventDefault(); openProject({ root: $('project-root').value.trim(), ...($('main-file').value.trim() ? { mainFile: $('main-file').value.trim() } : {}), engine: $('engine').value }); });
for (const id of ['load-demo', 'empty-demo']) $(id).addEventListener('click', () => { if (state.environment.demoRoot) openProject({ root: state.environment.demoRoot, engine: 'auto' }); });
$('build-button').addEventListener('click', () => startJob('/api/build'));
$('revise-button').addEventListener('click', () => { if (selectedIds.size) startJob('/api/revise', { commentIds: [...selectedIds] }); });
$('cancel-job').addEventListener('click', () => startJob('/api/jobs/cancel'));
$('close-job').addEventListener('click', () => { dismissedJob = state.job?.id; $('job-panel').hidden = true; });
$('toggle-job').addEventListener('click', () => $('job-panel').classList.toggle('is-collapsed'));
$('document-comment').addEventListener('click', () => openComposer(makeAnchor('document')));
$('comment-composer').addEventListener('submit', saveComment);
$('composer-close').addEventListener('click', closeComposer);
$('cancel-reanchor').addEventListener('click', () => { reanchorComment = null; $('reanchor-notice').hidden = true; });
$('comment-text').addEventListener('keydown', (event) => { if ((event.metaKey || event.ctrlKey) && event.key === 'Enter') { event.preventDefault(); saveComment(); } });
$('comments-list').addEventListener('click', commentAction);
document.querySelectorAll('[data-filter]').forEach((button) => button.addEventListener('click', () => setFilter(button.dataset.filter)));
$('select-all').addEventListener('change', () => { selectedIds = $('select-all').checked ? new Set(editableComments().map((comment) => comment.id)) : new Set(); renderComments(); });
$('view-source-button').addEventListener('click', () => { if (state.project?.mainFile) showSource(state.project.mainFile); });
$('tool-text').addEventListener('click', () => setTool('text'));
$('tool-region').addEventListener('click', () => setTool('region'));
$('pdf-pages').addEventListener('pointerdown', startRegion);
document.addEventListener('pointermove', updateRegion);
document.addEventListener('pointerup', (event) => { if (regionDrag) finishRegion(event); else if (event.target.closest?.('.pdf-page')) setTimeout(selectedTextAnchor, 0); });
document.addEventListener('mouseup', (event) => { if (tool === 'text' && event.target.closest?.('.pdf-page')) setTimeout(selectedTextAnchor, 0); });
document.addEventListener('pointercancel', () => { if (regionDrag) { regionDrag.selection.remove(); regionDrag = null; } });
$('previous-page').addEventListener('click', () => jumpToPage(Math.max(1, currentPage - 1)));
$('next-page').addEventListener('click', () => jumpToPage(Math.min(pageViews.length, currentPage + 1)));
$('page-input').addEventListener('change', () => jumpToPage(Math.min(pageViews.length, Math.max(1, Number($('page-input').value) || 1))));
async function changeZoom(next) { if (!pdf || fetchingPDF) return; zoom = Math.max(.5, Math.min(2.5, next)); await renderPages(); }
$('zoom-out').addEventListener('click', () => changeZoom(zoom - .2));
$('zoom-in').addEventListener('click', () => changeZoom(zoom + .2));
$('zoom-reset').addEventListener('click', () => changeZoom(1));
let scrollTick = false;
$('pdf-scroll').addEventListener('scroll', () => { if (scrollTick) return; scrollTick = true; requestAnimationFrame(() => { const midpoint = $('pdf-scroll').scrollTop + $('pdf-scroll').clientHeight * .35; const nearest = pageViews.find((view) => view.element.offsetTop + view.element.offsetHeight > midpoint); if (nearest) { currentPage = nearest.number; if (document.activeElement !== $('page-input')) $('page-input').value = currentPage; } scrollTick = false; }); });
let resizeTimer;
new ResizeObserver(() => { clearTimeout(resizeTimer); resizeTimer = setTimeout(() => { if (pdf && !fetchingPDF && !regionDrag) renderPages().catch(() => {}); }, 250); }).observe($('pdf-scroll'));

await refreshState();
setInterval(refreshState, 1200);
