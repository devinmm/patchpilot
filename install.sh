#!/usr/bin/env bash
# install.sh — PatchPilot installer
# Run as root:  sudo bash install.sh
set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; RESET='\033[0m'

ok()   { echo -e "  ${GREEN}✔${RESET}  $*"; }
info() { echo -e "  ${CYAN}→${RESET}  $*"; }
warn() { echo -e "  ${YELLOW}⚠${RESET}  $*"; }
die()  { echo -e "  ${RED}✘${RESET}  $*" >&2; exit 1; }

INSTALL_DIR="/opt/patchpilot"
LOG_DIR="/var/log/patchpilot"
SERVICE_USER="patchpilot"
PORT="${PATCHPILOT_PORT:-7070}"

echo
echo -e "${BOLD}${CYAN}╔══════════════════════════════════════════════╗"
echo -e "║       PatchPilot  Installer                  ║"
echo -e "╚══════════════════════════════════════════════╝${RESET}"
echo

[[ $EUID -ne 0 ]] && die "Must run as root: sudo bash install.sh"

# ── Dependencies ──────────────────────────────────────────────────
info "Checking dependencies…"

if ! command -v node &>/dev/null || ! node -e "process.exit(parseInt(process.versions.node)<18?1:0)" 2>/dev/null; then
  info "Installing Node.js 20 LTS…"
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl gnupg
  curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null 2>&1
  apt-get install -y -qq nodejs
fi

ok "Node.js $(node --version)"

for cmd in python3 docker; do
  command -v "$cmd" &>/dev/null && ok "$cmd found" || warn "$cmd not found (some features will be limited)"
done

# ── Create service user ───────────────────────────────────────────
info "Creating service user: ${SERVICE_USER}…"
if ! id "$SERVICE_USER" &>/dev/null; then
  useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
  ok "User ${SERVICE_USER} created"
else
  ok "User ${SERVICE_USER} already exists"
fi

# Add to docker group if docker is installed
if getent group docker &>/dev/null; then
  usermod -aG docker "$SERVICE_USER" 2>/dev/null || true
  ok "Added ${SERVICE_USER} to docker group"
fi

# ── Copy files ────────────────────────────────────────────────────
info "Installing to ${INSTALL_DIR}…"
mkdir -p "${INSTALL_DIR}/bin" "${INSTALL_DIR}/web/public"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

cp "${SCRIPT_DIR}/bin/patch-runner.sh"   "${INSTALL_DIR}/bin/"
cp "${SCRIPT_DIR}/bin/system-updater.sh" "${INSTALL_DIR}/bin/"
cp "${SCRIPT_DIR}/bin/docker-updater.sh" "${INSTALL_DIR}/bin/"
cp "${SCRIPT_DIR}/bin/make-record.py"    "${INSTALL_DIR}/bin/"
chmod +x "${INSTALL_DIR}/bin/"*.sh

cp "${SCRIPT_DIR}/web/server.js"         "${INSTALL_DIR}/web/"
cp "${SCRIPT_DIR}/web/package.json"      "${INSTALL_DIR}/web/"
cp "${SCRIPT_DIR}/web/public/index.html" "${INSTALL_DIR}/web/public/"

ok "Files copied"

# Keep systemd/config files in install dir for reference and re-installs
mkdir -p "${INSTALL_DIR}/systemd"
cp "${SCRIPT_DIR}/systemd/"* "${INSTALL_DIR}/systemd/" 2>/dev/null || true

# ── npm install ───────────────────────────────────────────────────
info "Installing Node.js dependencies…"
cd "${INSTALL_DIR}/web"
npm install --omit=dev --silent
ok "npm packages installed"

# ── Log directory ─────────────────────────────────────────────────
info "Creating log directory ${LOG_DIR}…"
mkdir -p "$LOG_DIR"
chown root:"$SERVICE_USER" "$LOG_DIR"
chmod 770 "$LOG_DIR"
touch "${LOG_DIR}/runs.jsonl"
  touch "${LOG_DIR}/runner-output.log"
  chown root:"$SERVICE_USER" "${LOG_DIR}/runner-output.log"
  chmod 660 "${LOG_DIR}/runner-output.log"
chown root:"$SERVICE_USER" "${LOG_DIR}/runs.jsonl"
chmod 660 "${LOG_DIR}/runs.jsonl"
ok "Log directory ready"

# Create trigger directory — web server writes here to signal a run.
# It lives under /run, which is cleared at boot, so tmpfiles.d recreates it.
info "Creating trigger directory /run/patchpilot…"
install -m 644 "${SCRIPT_DIR}/systemd/patchpilot.tmpfiles.conf" /etc/tmpfiles.d/patchpilot.conf
systemd-tmpfiles --create /etc/tmpfiles.d/patchpilot.conf
ok "Trigger directory ready"

# ── systemd units ─────────────────────────────────────────────────
info "Installing systemd units…"

# Patch port into web service file
sed "s/PATCHPILOT_PORT=7070/PATCHPILOT_PORT=${PORT}/" \
  "${SCRIPT_DIR}/systemd/patchpilot-web.service" \
  > /etc/systemd/system/patchpilot-web.service

cp "${SCRIPT_DIR}/systemd/patchpilot-run.timer"        /etc/systemd/system/
cp "${SCRIPT_DIR}/systemd/patchpilot-trigger.path"     /etc/systemd/system/
cp "${SCRIPT_DIR}/systemd/patchpilot-trigger.service"  /etc/systemd/system/

systemctl daemon-reload
ok "systemd units installed"

# ── Enable & start ────────────────────────────────────────────────
info "Enabling and starting PatchPilot web service…"
systemctl enable --now patchpilot-web.service

info "Enabling trigger path watcher (allows Run Now from web UI)…"
systemctl enable --now patchpilot-trigger.path

info "Enabling patch timer (runs every Sunday at 03:00)…"
systemctl enable --now patchpilot-run.timer

# ── Verify ───────────────────────────────────────────────────────
sleep 2
if systemctl is-active --quiet patchpilot-web.service; then
  ok "patchpilot-web.service is running"
else
  warn "patchpilot-web.service did not start — check: journalctl -u patchpilot-web"
fi

LOCAL_IP=$(hostname -I | awk '{print $1}')

echo
echo -e "${BOLD}${GREEN}╔══════════════════════════════════════════════╗"
echo -e "║   PatchPilot installed successfully!         ║"
echo -e "╚══════════════════════════════════════════════╝${RESET}"
echo
echo -e "  Dashboard:    ${CYAN}http://${LOCAL_IP}:${PORT}${RESET}"
echo -e "  Logs:         ${LOG_DIR}/runs.jsonl"
echo -e "  Runner log:   ${LOG_DIR}/runner-output.log"
echo -e "  Timer status: systemctl status patchpilot-run.timer"
echo -e "  Web logs:     journalctl -u patchpilot-web -f"
echo -e "  Manual run:   sudo ${INSTALL_DIR}/bin/patch-runner.sh"
echo -e "  Dry run:      sudo ${INSTALL_DIR}/bin/patch-runner.sh --dry-run"
echo
echo -e "  Edit schedule: /etc/systemd/system/patchpilot-run.timer"
echo
