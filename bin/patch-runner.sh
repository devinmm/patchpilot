#!/usr/bin/env bash
# patch-runner.sh — PatchPilot orchestrator
# NOTE: Do NOT use set -e — we want to capture failures, not abort on them
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_DIR="${PATCHPILOT_LOG_DIR:-/var/log/patchpilot}"
MAX_LOGS="${PATCHPILOT_MAX_LOGS:-200}"
LOG_FILE="${LOG_DIR}/runs.jsonl"
LOCK_FILE="/var/run/patchpilot.lock"

DRY_RUN="false"
RUN_SYSTEM="true"
RUN_DOCKER="true"

for arg in "$@"; do
  case "$arg" in
    --dry-run)      DRY_RUN="true" ;;
    --system-only)  RUN_DOCKER="false" ;;
    --docker-only)  RUN_SYSTEM="false" ;;
    --help|-h) echo "Usage: patch-runner.sh [--dry-run] [--system-only] [--docker-only]"; exit 0 ;;
  esac
done

export DRY_RUN

ts()       { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
ts_local() { date +"%Y-%m-%d %H:%M:%S %Z"; }
log()      { echo "[$(ts_local)] $*"; }

mkdir -p "$LOG_DIR"
chmod 750 "$LOG_DIR"

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
  echo "ERROR: Another patch-runner instance is already running" >&2
  exit 1
fi

RUN_ID="run-$(date -u +%Y%m%dT%H%M%SZ)-$$"
RUN_START="$(ts)"
HOSTNAME_VAL="$(hostname -f 2>/dev/null || hostname)"

log "PatchPilot starting  run_id=${RUN_ID}"
log "dry_run=${DRY_RUN}  system=${RUN_SYSTEM}  docker=${RUN_DOCKER}"

TMP_EVENTS=$(mktemp /tmp/patchpilot-events.XXXXXX)
TMP_SYS_RESULT=$(mktemp /tmp/patchpilot-sys.XXXXXX)
TMP_DOCK_RESULT=$(mktemp /tmp/patchpilot-dock.XXXXXX)
cleanup() { rm -f "$TMP_EVENTS" "$TMP_SYS_RESULT" "$TMP_DOCK_RESULT"; }
trap cleanup EXIT

SYSTEM_RESULT='{"status":"skipped"}'
DOCKER_RESULT='{"status":"skipped"}'

# Run a sub-script capturing FD3 events and stdout separately
# Usage: run_subscript <script> <result_tmpfile> <sentinel>
run_subscript() {
  local script="$1"
  local result_file="$2"
  local sentinel="$3"

  # Named pipe so FD3 from child can stream structured events
  local event_pipe
  event_pipe=$(mktemp -u /tmp/patchpilot-pipe.XXXXXX)
  mkfifo "$event_pipe"
  cat "$event_pipe" >> "$TMP_EVENTS" &
  local drain_pid=$!

  # Capture stdout+stderr to temp file (avoids pipeline which would break FD3)
  local out_tmp
  out_tmp=$(mktemp /tmp/patchpilot-out.XXXXXX)

  bash "$script" 3>"$event_pipe" >"$out_tmp" 2>&1 || true

  rm -f "$event_pipe"
  wait "$drain_pid" 2>/dev/null || true

  # Process output: log each line, extract sentinel result line
  while IFS= read -r line; do
    log "$line"
    if [[ "$line" == "${sentinel} "* ]]; then
      printf '%s' "${line#${sentinel} }" > "$result_file"
    fi
  done < "$out_tmp"
  rm -f "$out_tmp"
}

# ── OS update ─────────────────────────────────────────────────────────
if [[ "$RUN_SYSTEM" == "true" ]]; then
  log "--- OS Update starting ---"
  if [[ $EUID -ne 0 ]]; then
    log "WARNING: Not running as root — OS update skipped"
    SYSTEM_RESULT='{"status":"skipped","reason":"not-root"}'
  else
    run_subscript "${SCRIPT_DIR}/system-updater.sh" "$TMP_SYS_RESULT" "__SYSTEM_RESULT__"
    if [[ -s "$TMP_SYS_RESULT" ]]; then
      SYSTEM_RESULT=$(cat "$TMP_SYS_RESULT")
    else
      SYSTEM_RESULT='{"status":"error","reason":"no-result-captured"}'
    fi
  fi
  log "--- OS Update complete ---"
fi

# ── Docker update ─────────────────────────────────────────────────────
if [[ "$RUN_DOCKER" == "true" ]]; then
  log "--- Docker Update starting ---"
  run_subscript "${SCRIPT_DIR}/docker-updater.sh" "$TMP_DOCK_RESULT" "__DOCKER_RESULT__"
  if [[ -s "$TMP_DOCK_RESULT" ]]; then
    DOCKER_RESULT=$(cat "$TMP_DOCK_RESULT")
  else
    DOCKER_RESULT='{"status":"error","reason":"no-result-captured"}'
  fi
  log "--- Docker Update complete ---"
fi

# ── Compose JSON record ───────────────────────────────────────────────
RUN_END="$(ts)"
START_EPOCH=$(date -d "$RUN_START" +%s 2>/dev/null || date +%s)
END_EPOCH=$(date   -d "$RUN_END"   +%s 2>/dev/null || date +%s)
DURATION_SECS=$(( END_EPOCH - START_EPOCH )) || DURATION_SECS=0

EVENTS_JSON="[]"
if [[ -s "$TMP_EVENTS" ]]; then
  EVENTS_JSON=$(python3 -c "
import sys, json
events = []
for line in open('${TMP_EVENTS}'):
    line = line.strip()
    if line:
        try: events.append(json.loads(line))
        except: pass
print(json.dumps(events))
" 2>/dev/null || echo "[]")
fi

SYS_STATUS=$(python3  -c "import sys,json; print(json.loads(sys.argv[1]).get('status','unknown'))"  "$SYSTEM_RESULT" 2>/dev/null || echo "unknown")
DOCK_STATUS=$(python3 -c "import sys,json; print(json.loads(sys.argv[1]).get('status','unknown'))"  "$DOCKER_RESULT" 2>/dev/null || echo "unknown")

OVERALL_STATUS="success"
[[ "$SYS_STATUS"  == "error"           ]] && OVERALL_STATUS="error"
[[ "$DOCK_STATUS" == "error"           ]] && OVERALL_STATUS="error"
[[ "$DOCK_STATUS" == "failed"          ]] && OVERALL_STATUS="error"
[[ "$DOCK_STATUS" == "partial-failure" ]] && OVERALL_STATUS="partial"
[[ "$DRY_RUN"     == "true"            ]] && OVERALL_STATUS="dry-run"

# Write run record — all values passed as argv to avoid bash interpolation bugs.
# Python errors go to a temp file, never into runs.jsonl.
TMP_RECORD=$(mktemp /tmp/patchpilot-record.XXXXXX)
TMP_PY_ERR=$(mktemp /tmp/patchpilot-pyerr.XXXXXX)

python3 /opt/patchpilot/bin/make-record.py \
  "$RUN_ID" "$HOSTNAME_VAL" "$RUN_START" "$RUN_END" \
  "$DURATION_SECS" "$DRY_RUN" "$OVERALL_STATUS" \
  "$SYSTEM_RESULT" "$DOCKER_RESULT" "$EVENTS_JSON" \
  > "$TMP_RECORD" 2>"$TMP_PY_ERR"

if [[ -s "$TMP_RECORD" ]] && python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$TMP_RECORD" 2>/dev/null; then
  cat "$TMP_RECORD" >> "$LOG_FILE"
else
  log "ERROR: failed to write run record — see $TMP_PY_ERR"
fi
rm -f "$TMP_RECORD" "$TMP_PY_ERR"

python3 -c "
lines = open('${LOG_FILE}').readlines()
if len(lines) > ${MAX_LOGS}:
    open('${LOG_FILE}','w').writelines(lines[-${MAX_LOGS}:])
" 2>/dev/null || true

log "Run complete: ${RUN_ID}  status=${OVERALL_STATUS}  duration=${DURATION_SECS}s"
log "Record written to ${LOG_FILE}"
