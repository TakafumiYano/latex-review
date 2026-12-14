import fs from 'node:fs';
import path from 'node:path';
import { AsyncLocalStorage } from 'node:async_hooks';
import { randomUUID } from 'node:crypto';

// Only semantic events and explicitly permitted scalar values reach disk. In
// particular, callers must never turn stderr, HTTP bodies or command lines into
// diagnostics fields. The native exporter applies another allowlist on export.
const events = new Set([
  'request.started', 'request.completed', 'request.failed',
  'job.started', 'job.completed', 'job.failed', 'job.cancelled',
  'process.started', 'process.exited', 'process.failed',
  'backend.started', 'backend.ready', 'backend.exited', 'backend.start_failed',
  'build.started', 'build.completed'
]);
const operations = new Set([
  'project.open', 'anchor.resolve', 'comment.create', 'comment.update', 'comment.delete',
  'build', 'revise', 'job.cancel', 'git.status', 'git.diff', 'git.init', 'git.commit',
  'git.branch', 'git.switch', 'export.prepare', 'export.create', 'pdf.load', 'source.read',
  'text_edit.prepare', 'text_edit.apply', 'text_edit.undo'
]);
const enums = {
  operation: operations,
  role: new Set(['codex', 'tex', 'git']),
  result: new Set(['success', 'error', 'timeout', 'cancelled']),
  reason: new Set(['spawn_error', 'exception', 'parent_exit', 'signal', 'server_error', 'pipe_closed', 'normal', 'timeout', 'output_limit']),
  engine: new Set(['auto', 'latexmk', 'tectonic']),
  signal: new Set(['SIGABRT', 'SIGALRM', 'SIGBUS', 'SIGFPE', 'SIGHUP', 'SIGILL', 'SIGINT', 'SIGKILL', 'SIGPIPE', 'SIGQUIT', 'SIGSEGV', 'SIGTERM', 'SIGTRAP', 'SIGUSR1', 'SIGUSR2', 'SIGXCPU', 'SIGXFSZ'])
};
const uuidKeys = new Set(['action_id', 'request_id', 'job_id', 'build_id', 'process_id']);
const numericKeys = new Set(['status', 'code', 'child_pid', 'duration_ms']);
export const validDiagnosticID = value => typeof value === 'string' && /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value);

function fieldsFor(input) {
  const result = {};
  for (const [key, value] of Object.entries(input || {})) {
    if (uuidKeys.has(key) && validDiagnosticID(value)) result[key] = value.toLowerCase();
    else if (numericKeys.has(key) && typeof value === 'number' && Number.isFinite(value) && value >= -1 && value <= 1e12) result[key] = Math.round(value);
    else if (enums[key] instanceof Set && enums[key].has(value)) result[key] = value;
  }
  return result;
}

export class DiagnosticLog {
  constructor({ directory = process.env.LATEX_REVIEW_DIAGNOSTICS_DIR, sessionID = process.env.LATEX_REVIEW_SESSION_ID, maxFileBytes = 512 * 1024 } = {}) {
    this.sessionID = validDiagnosticID(sessionID) ? sessionID.toLowerCase() : null;
    this.directory = typeof directory === 'string' && path.isAbsolute(directory) ? directory : null;
    this.started = performance.now();
    this.seq = 0;
    this.maxFileBytes = Math.max(1024, Math.min(512 * 1024, maxFileBytes));
    this.available = false;
    if (!this.directory || !this.sessionID) return;
    try {
      // The parent creates the session directory. Never create paths derived
      // from an untrusted request or follow a diagnostics-directory symlink.
      const info = fs.lstatSync(this.directory);
      if (!info.isDirectory() || info.isSymbolicLink()) return;
      this.file = path.join(this.directory, `backend-${process.pid}.jsonl`);
      this.previous = path.join(this.directory, `backend-${process.pid}.1.jsonl`);
      this.available = true;
    } catch { /* Diagnostics are optional and must not prevent app startup. */ }
  }

  record(event, fields = {}) {
    if (!this.available || !events.has(event)) return;
    try {
      const line = JSON.stringify({ schema_version: 1, time: new Date().toISOString(), elapsed_ms: Math.round(performance.now() - this.started),
        seq: ++this.seq, session_id: this.sessionID, process: 'backend', pid: process.pid, event, fields: fieldsFor(fields) }) + '\n';
      const bytes = Buffer.byteLength(line);
      if (bytes > this.maxFileBytes) return;
      let size = 0;
      try {
        const stat = fs.lstatSync(this.file);
        if (!stat.isFile() || stat.isSymbolicLink()) return;
        size = stat.size;
      } catch (error) { if (error.code !== 'ENOENT') return; }
      if (size + bytes + 1 > this.maxFileBytes) {
        try { fs.unlinkSync(this.previous); } catch (error) { if (error.code !== 'ENOENT') return; }
        fs.renameSync(this.file, this.previous);
      }
      const fd = fs.openSync(this.file, fs.constants.O_RDWR | fs.constants.O_APPEND | fs.constants.O_CREAT | fs.constants.O_NOFOLLOW, 0o600);
      try {
        // Each small line is written during normal operation, before the next
        // potentially failing step. No custom crash/signal writer is installed.
        const currentSize = fs.fstatSync(fd).size;
        const tail = Buffer.alloc(1);
        if (currentSize > 0 && fs.readSync(fd, tail, 0, 1, currentSize - 1) === 1 && tail[0] !== 10) fs.writeSync(fd, '\n');
        fs.writeSync(fd, line);
      } finally { fs.closeSync(fd); }
    } catch { /* Disk full, inaccessible paths and logging faults are nonfatal. */ }
  }
}

const context = new AsyncLocalStorage();
let defaultLog;
export function defaultDiagnostics() { return defaultLog ||= new DiagnosticLog(); }
export function diagnosticContext() { return context.getStore() || {}; }
export function withDiagnosticContext(values, callback) {
  return context.run({ ...diagnosticContext(), ...values }, callback);
}
export function recordDiagnostic(event, fields = {}) {
  const current = diagnosticContext();
  (current.logger || defaultDiagnostics()).record(event, { action_id: current.action_id, request_id: current.request_id, job_id: current.job_id, ...fields });
}

const routes = new Map([
  ['POST /api/project', 'project.open'], ['POST /api/anchor', 'anchor.resolve'],
  ['POST /api/text-edits/prepare', 'text_edit.prepare'], ['POST /api/text-edits/apply', 'text_edit.apply'], ['POST /api/text-edits/undo', 'text_edit.undo'],
  ['POST /api/comments', 'comment.create'], ['POST /api/build', 'build'],
  ['POST /api/revise', 'revise'], ['POST /api/jobs/cancel', 'job.cancel'],
  ['GET /api/git', 'git.status'], ['GET /api/git/diff', 'git.diff'],
  ['POST /api/git/init', 'git.init'], ['POST /api/git/commit', 'git.commit'],
  ['POST /api/git/branch', 'git.branch'], ['POST /api/git/switch', 'git.switch'],
  ['POST /api/export/prepare', 'export.prepare'], ['POST /api/export', 'export.create'],
  ['GET /api/pdf', 'pdf.load'], ['GET /api/source', 'source.read']
]);

export function requestOperation(method, route) {
  if (/^\/api\/comments\/[a-f0-9-]+$/i.test(route)) return method === 'PATCH' ? 'comment.update' : method === 'DELETE' ? 'comment.delete' : null;
  return routes.get(`${method} ${route}`) || null;
}

// The handler controls validation and responses; diagnostics never reads bodies.
export function instrumentRequest(req, res, logger, handler) {
  let route;
  try { route = decodeURIComponent(new URL(req.url, 'http://127.0.0.1').pathname); } catch { return handler(); }
  const operation = requestOperation(req.method, route);
  if (!operation) return handler();
  const action_id = validDiagnosticID(req.headers['x-latex-review-action-id']) ? req.headers['x-latex-review-action-id'] : randomUUID();
  const request_id = randomUUID(), started = performance.now();
  return withDiagnosticContext({ logger, action_id, request_id }, () => {
    res.setHeader('X-LaTeX-Review-Request-ID', request_id);
    recordDiagnostic('request.started', { operation });
    let ended = false;
    const finish = (closed = false) => {
      if (ended) return; ended = true;
      const success = !closed && res.statusCode < 400;
      // Response events run on an HTTP emitter; explicitly restore this
      // request's context so concurrent requests can never mix correlation IDs.
      withDiagnosticContext({ logger, action_id, request_id }, () => recordDiagnostic(success ? 'request.completed' : 'request.failed', {
        operation, status: res.statusCode, result: success ? 'success' : 'error', duration_ms: performance.now() - started,
        ...(closed ? { reason: 'pipe_closed' } : {})
      }));
    };
    res.once('finish', () => finish());
    res.once('close', () => finish(!res.writableFinished));
    return handler();
  });
}
