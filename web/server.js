#!/usr/bin/env node
// PatchPilot Web Server
// Serves the dashboard and exposes a JSON API over the JSONL log file.

'use strict';

const express  = require('express');
const fs       = require('fs');
const path     = require('path');
const { execFile } = require('child_process');

const PORT     = parseInt(process.env.PATCHPILOT_PORT  || '7070', 10);
const LOG_FILE = process.env.PATCHPILOT_LOG_FILE || '/var/log/patchpilot/runs.jsonl';
const BIN_DIR  = process.env.PATCHPILOT_BIN_DIR  || path.join(__dirname, '..', 'bin');
const STATIC   = path.join(__dirname, 'public');

const app = express();
app.use(express.json());
app.use(express.static(STATIC));

// ── Helpers ──────────────────────────────────────────────────────────
function readRuns() {
  if (!fs.existsSync(LOG_FILE)) return [];
  const lines = fs.readFileSync(LOG_FILE, 'utf8').trim().split('\n').filter(Boolean);
  const runs = [];
  for (const line of lines) {
    try { runs.push(JSON.parse(line)); } catch { /* skip malformed */ }
  }
  return runs.reverse(); // newest first
}

// ── API ───────────────────────────────────────────────────────────────

// GET /api/runs?limit=50&page=1
app.get('/api/runs', (req, res) => {
  const limit = Math.min(parseInt(req.query.limit || '50', 10), 200);
  const page  = Math.max(parseInt(req.query.page  || '1',  10), 1);
  const all   = readRuns();
  const total = all.length;
  const items = all.slice((page - 1) * limit, page * limit);
  res.json({ total, page, limit, items });
});

// GET /api/runs/:id
app.get('/api/runs/:id', (req, res) => {
  const run = readRuns().find(r => r.run_id === req.params.id);
  if (!run) return res.status(404).json({ error: 'Not found' });
  res.json(run);
});

// GET /api/stats — summary numbers for dashboard cards
app.get('/api/stats', (req, res) => {
  const runs = readRuns();
  if (runs.length === 0) return res.json({
    total_runs: 0, last_run: null, success_rate: 0,
    os_packages_upgraded: 0, docker_containers_updated: 0,
    last_status: null, reboot_required: false
  });

  const last = runs[0];
  const successes = runs.filter(r => r.status === 'success').length;
  const osTotal   = runs.reduce((s, r) => s + (r.system?.upgraded || 0), 0);
  const dkTotal   = runs.reduce((s, r) => s + (r.docker?.updated  || 0), 0);

  res.json({
    total_runs:                runs.length,
    last_run:                  last.started_at,
    last_run_id:               last.run_id,
    last_status:               last.status,
    success_rate:              Math.round((successes / runs.length) * 100),
    os_packages_upgraded:      osTotal,
    docker_containers_updated: dkTotal,
    reboot_required:           last.system?.reboot_required || false,
    last_duration_sec:         last.duration_sec || 0,
    hostname:                  last.hostname || 'unknown',
  });
});

// GET /api/docker/containers — current running containers
app.get('/api/docker/containers', (req, res) => {
  execFile('docker', ['ps', '--format', '{{json .}}'], { timeout: 10000 }, (err, stdout) => {
    if (err) return res.json({ error: err.message, containers: [] });
    const containers = stdout.trim().split('\n').filter(Boolean).map(l => {
      try { return JSON.parse(l); } catch { return null; }
    }).filter(Boolean);
    res.json({ containers });
  });
});

// POST /api/trigger — queue a patch run via trigger file
// Writes a unique timestamped file to the trigger directory.
// patchpilot-trigger.path (systemd) watches the directory with PathModified
// and launches patchpilot-trigger.service (runs as root) on any change.
app.post('/api/trigger', (req, res) => {
  const token = process.env.PATCHPILOT_TRIGGER_TOKEN;
  if (token && req.headers['x-patchpilot-token'] !== token) {
    return res.status(403).json({ error: 'Forbidden' });
  }

  const runnerPath = path.join(BIN_DIR, 'patch-runner.sh');
  if (!fs.existsSync(runnerPath)) {
    return res.status(500).json({ error: `Runner script not found at: ${runnerPath}` });
  }

  const args = [];
  if (req.body.dry_run)     args.push('--dry-run');
  if (req.body.system_only) args.push('--system-only');
  if (req.body.docker_only) args.push('--docker-only');

  // Write a unique trigger file — PathModified fires on every new file
  const triggerDir  = process.env.PATCHPILOT_TRIGGER_DIR || '/var/run/patchpilot';
  const triggerFile = path.join(triggerDir, `trigger-${Date.now()}`);

  try {
    fs.mkdirSync(triggerDir, { recursive: true });
    fs.writeFileSync(triggerFile, args.join(' '), { mode: 0o644 });
    console.log(`[trigger] wrote ${triggerFile} args="${args.join(' ')}"`);
    res.json({ triggered: true, message: 'Patch run queued. The dashboard will update automatically when complete.' });
  } catch (err) {
    console.error('[trigger] failed to write trigger file:', err.message);
    res.status(500).json({ error: `Could not write trigger file: ${err.message}` });
  }
});

// GET /api/diag — system state + troubleshooting info in one place
app.get('/api/diag', (_req, res) => {
  const { spawnSync } = require('child_process');
  const runnerPath = path.join(BIN_DIR, 'patch-runner.sh');
  const triggerDir = process.env.PATCHPILOT_TRIGGER_DIR || '/var/run/patchpilot';

  const sh = (cmd, args) => {
    const r = spawnSync(cmd, args, { encoding: 'utf8', timeout: 5000 });
    return (r.stdout + r.stderr).trim();
  };

  // Readiness checks
  const runnerExists = fs.existsSync(runnerPath);
  let dirWritable = false;
  try {
    fs.mkdirSync(triggerDir, { recursive: true });
    fs.accessSync(triggerDir, fs.constants.W_OK);
    dirWritable = true;
  } catch (_) {}
  const pathUnitActive = sh('systemctl', ['is-active', 'patchpilot-trigger.path']) === 'active';

  res.json({
    ok: runnerExists && dirWritable && pathUnitActive,
    checks: {
      runner_exists:        runnerExists,
      runner_path:          runnerPath,
      trigger_dir:          triggerDir,
      trigger_dir_writable: dirWritable,
      path_unit_active:     pathUnitActive,
      trigger_running:      sh('systemctl', ['is-active', 'patchpilot-trigger.service']) === 'active',
    },
    process: {
      uid:  process.getuid(),
      gid:  process.getgid(),
      id:   sh('id', []),
    },
    state: {
      trigger_dir_contents: sh('ls', ['-la', triggerDir]),
      path_unit_status:     sh('systemctl', ['status', 'patchpilot-trigger.path', '--no-pager', '-l']),
      trigger_svc_status:   sh('systemctl', ['status', 'patchpilot-trigger.service', '--no-pager', '-l']),
      runner_log:           sh('tail', ['-20', `${path.dirname(LOG_FILE)}/runner-output.log`]),
    },
    ts: new Date().toISOString(),
  });
});

// GET /api/trigger/check — lightweight readiness probe
app.get('/api/trigger/check', (_req, res) => {
  const { spawnSync } = require('child_process');
  const runnerPath = path.join(BIN_DIR, 'patch-runner.sh');
  const triggerDir = process.env.PATCHPILOT_TRIGGER_DIR || '/var/run/patchpilot';

  const runnerExists = fs.existsSync(runnerPath);
  let dirWritable = false;
  try {
    fs.mkdirSync(triggerDir, { recursive: true });
    fs.accessSync(triggerDir, fs.constants.W_OK);
    dirWritable = true;
  } catch (_) {}

  const pathUnitActive = spawnSync('systemctl', ['is-active', 'patchpilot-trigger.path'],
    { encoding: 'utf8', timeout: 3000 }).stdout.trim() === 'active';

  const ok = runnerExists && dirWritable && pathUnitActive;
  res.json({
    ok, runner_exists: runnerExists, trigger_dir_writable: dirWritable, path_unit_active: pathUnitActive,
    reason: ok ? 'All checks passed' : [
      !runnerExists   && `Runner not found at ${runnerPath}`,
      !dirWritable    && `Trigger dir not writable: ${triggerDir}`,
      !pathUnitActive && 'Run: sudo systemctl enable --now patchpilot-trigger.path',
    ].filter(Boolean).join('; '),
  });
});

// POST /api/fixlog — remove corrupt lines from runs.jsonl
app.post('/api/fixlog', (_req, res) => {
  try {
    if (!fs.existsSync(LOG_FILE)) return res.json({ fixed: 0, kept: 0 });
    const lines  = fs.readFileSync(LOG_FILE, 'utf8').split('\n').filter(Boolean);
    const good   = []; const bad = [];
    for (const line of lines) {
      try { JSON.parse(line); good.push(line); } catch { bad.push(line.substring(0, 80)); }
    }
    fs.writeFileSync(LOG_FILE, good.join('\n') + (good.length ? '\n' : ''));
    res.json({ fixed: bad.length, kept: good.length, removed_preview: bad });
  } catch (err) {
    res.status(500).json({ error: err.message });
  }
});

// GET /api/healthz
app.get('/api/healthz', (_req, res) => res.json({ ok: true, ts: new Date().toISOString() }));

// ── Catch-all: serve SPA index ────────────────────────────────────────
app.get('*', (_req, res) => {
  res.sendFile(path.join(STATIC, 'index.html'));
});

app.listen(PORT, '0.0.0.0', () => {
  console.log(`PatchPilot dashboard running at http://0.0.0.0:${PORT}`);
  console.log(`Reading logs from: ${LOG_FILE}`);
});
