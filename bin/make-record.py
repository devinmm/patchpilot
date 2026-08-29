#!/usr/bin/env python3
"""
make-record.py — Compose a PatchPilot run record JSON from argv.
Called by patch-runner.sh with all values as arguments so no bash
variable interpolation can corrupt the output.

Usage:
  python3 make-record.py RUN_ID HOSTNAME STARTED FINISHED \
    DURATION_SECS DRY_RUN STATUS SYSTEM_JSON DOCKER_JSON EVENTS_JSON
"""
import json, sys

def safe_parse(s, name):
    """Parse JSON, returning an error object if it fails."""
    try:
        return json.loads(s)
    except Exception as e:
        return {"status": "parse-error", "field": name, "error": str(e), "raw": s[:300]}

if len(sys.argv) < 11:
    print(json.dumps({"status": "error", "reason": f"make-record.py: expected 10 args, got {len(sys.argv)-1}"}))
    sys.exit(1)

run_id       = sys.argv[1]
hostname     = sys.argv[2]
started_at   = sys.argv[3]
finished_at  = sys.argv[4]
duration_sec = int(sys.argv[5]) if sys.argv[5].isdigit() else 0
dry_run      = sys.argv[6].lower() == 'true'
status       = sys.argv[7]
system       = safe_parse(sys.argv[8],  'system')
docker       = safe_parse(sys.argv[9],  'docker')
events       = safe_parse(sys.argv[10], 'events')

record = {
    "run_id":       run_id,
    "hostname":     hostname,
    "started_at":   started_at,
    "finished_at":  finished_at,
    "duration_sec": duration_sec,
    "dry_run":      dry_run,
    "status":       status,
    "system":       system,
    "docker":       docker,
    "events":       events,
}
print(json.dumps(record))
