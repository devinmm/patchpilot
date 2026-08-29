#!/usr/bin/env bash
# system-updater.sh — Non-interactive Ubuntu/Debian OS updater
# Safe to run standalone OR called by patch-runner.sh (which sets up FD3).
set -uo pipefail

DRY_RUN="${DRY_RUN:-false}"

ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# emit: write a structured JSON event to FD3 if it's open, silently skip if not
emit() {
  local level="$1"; shift
  # Check FD3 is open before writing — avoids aborting with set -e
  if { true >&3; } 2>/dev/null; then
    local msg
    msg=$(printf '%s' "$*" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))' 2>/dev/null || echo '"(encode error)"')
    echo "{\"ts\":\"$(ts)\",\"level\":\"${level}\",\"component\":\"system\",\"msg\":${msg}}" >&3 2>/dev/null || true
  fi
}

run_apt() {
  if [[ "$DRY_RUN" == "true" ]]; then
    emit INFO "DRY-RUN: would run: $*"
    echo "DRY-RUN: $*"
    return 0
  fi
  "$@"
}

main() {
  emit INFO "Starting OS update"

  if [[ $EUID -ne 0 ]]; then
    emit ERROR "Must run as root"
    echo "ERROR: system-updater.sh must run as root"
    echo "__SYSTEM_RESULT__ {\"upgraded\":0,\"status\":\"error\",\"reason\":\"not-root\"}"
    return 1
  fi

  emit INFO "Running apt-get update"
  echo "→ Refreshing package lists…"
  run_apt apt-get update -qq 2>&1 || { emit ERROR "apt-get update failed"; echo "__SYSTEM_RESULT__ {\"upgraded\":0,\"status\":\"error\",\"reason\":\"apt-update-failed\"}"; return 1; }

  # Capture upgradeable packages
  local pkg_list upgradeable_count
  pkg_list=$(apt list --upgradeable 2>/dev/null | grep -v "^Listing" || true)
  upgradeable_count=$(echo "$pkg_list" | grep -c '/' 2>/dev/null; true)

  emit INFO "Packages available for upgrade: ${upgradeable_count}"
  echo "→ ${upgradeable_count} package(s) to upgrade"

  if [[ "$upgradeable_count" -eq 0 ]]; then
    emit INFO "System already up to date"
    echo "✔ System already up to date."
    echo "__SYSTEM_RESULT__ {\"upgraded\":0,\"status\":\"up-to-date\"}"
    return 0
  fi

  emit INFO "Running apt-get full-upgrade"
  echo "→ Running full upgrade…"

  local upgrade_output
  if [[ "$DRY_RUN" == "true" ]]; then
    upgrade_output="DRY-RUN: skipped"
    echo "$upgrade_output"
  else
    # Run upgrade, capture output — use temp file to avoid pipefail with grep
    local tmp_upgrade
    tmp_upgrade=$(mktemp /tmp/patchpilot-apt.XXXXXX)
    DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y \
      -o Dpkg::Options::="--force-confdef" \
      -o Dpkg::Options::="--force-confold" 2>&1 | tee "$tmp_upgrade" | \
      grep -E "^(Get|Unpacking|Setting up|Processing)" | head -60 || true
    rm -f "$tmp_upgrade"
  fi

  # autoremove + autoclean
  emit INFO "Running cleanup"
  run_apt apt-get autoremove -y -qq 2>/dev/null || true
  run_apt apt-get autoclean -qq 2>/dev/null || true

  # Check reboot
  local reboot_required="false"
  if [[ -f /var/run/reboot-required ]]; then
    reboot_required="true"
    emit WARN "Reboot required"
    echo "⚠  Reboot required."
  fi

  # Build package JSON
  local pkg_json
  pkg_json=$(echo "$pkg_list" | head -100 | python3 -c "
import sys,json
pkgs=[]
for line in sys.stdin:
    line=line.strip()
    if '/' in line:
        parts=line.split()
        if parts: pkgs.append(parts[0].split('/')[0])
print(json.dumps(pkgs))
" 2>/dev/null || echo "[]")

  emit INFO "OS upgrade complete. upgraded=${upgradeable_count} reboot_required=${reboot_required}"
  echo "__SYSTEM_RESULT__ {\"upgraded\":${upgradeable_count},\"status\":\"upgraded\",\"reboot_required\":${reboot_required},\"packages\":${pkg_json}}"
}

main "$@"
