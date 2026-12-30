# PatchPilot

Automated Ubuntu OS and Docker container patching with a web dashboard for patch history and status reporting.

Built for homelab and small-fleet servers where you want unattended patching but still want to see what happened and when.

---

## Features

- **OS patching** — `apt update` + `full-upgrade`, autoremove, autoclean, reboot-required detection
- **Docker patching** — pulls each running container's image, recreates containers that have updates while preserving ports, volumes, env vars, networks, and restart policy
- **Web dashboard** — run history, success rate, packages upgraded, containers updated, per-run event logs
- **Scheduled runs** — systemd timer, weekly by default, any `OnCalendar` expression
- **On-demand runs** — trigger from the browser with scope selection (OS only / Docker only / both) and a dry-run mode
- **No database** — run records are append-only JSONL, read directly by the API

---

## Requirements

- Ubuntu or Debian with `systemd`
- `python3` (present on any standard Ubuntu install)
- `docker` (optional — Docker updates are skipped if not installed)
- Node.js 18+ (installed automatically if missing)

---

## Install

```bash
git clone https://github.com/devinmm/patchpilot.git
cd patchpilot
sudo bash install.sh
```

Then open `http://<your-server-ip>:7070`.

The installer creates a `patchpilot` service account, deploys to `/opt/patchpilot/`, starts the dashboard on port 7070, and enables a weekly timer for Sundays at 03:00.

---

## Usage

### Web dashboard

| Tab | Contents |
|---|---|
| **Dashboard** | Stats cards, run history chart, latest run detail |
| **Run History** | Paginated table of all runs — click a row to expand full details |
| **Containers** | Live view of running Docker containers |

The **Run Now** button triggers an immediate run. Choose scope and optionally enable dry-run mode to check for updates without applying them. A dry run still downloads newer container images so that it can compare them, but it doesn't touch the running containers.

### Command line

```bash
sudo /opt/patchpilot/bin/patch-runner.sh              # full run
sudo /opt/patchpilot/bin/patch-runner.sh --dry-run    # check only
sudo /opt/patchpilot/bin/patch-runner.sh --system-only
sudo /opt/patchpilot/bin/patch-runner.sh --docker-only

journalctl -u patchpilot-trigger.service -f           # watch a run
```

---

## Configuration

### Schedule

Edit `/etc/systemd/system/patchpilot-run.timer`:

```ini
OnCalendar=Sun *-*-* 03:00:00    # weekly Sunday 3am (default)
OnCalendar=*-*-* 02:00:00        # daily at 2am
OnCalendar=Mon..Fri 23:00:00     # weeknights at 11pm
OnCalendar=*-*-01 04:00:00       # 1st of each month at 4am
```

```bash
sudo systemctl daemon-reload && sudo systemctl restart patchpilot-run.timer
```

### Port

Edit `PATCHPILOT_PORT` in `/etc/systemd/system/patchpilot-web.service`, then:

```bash
sudo systemctl daemon-reload && sudo systemctl restart patchpilot-web
```

---

## Architecture

```
/opt/patchpilot/
  bin/
    patch-runner.sh      orchestrator (runs as root)
    system-updater.sh    apt update + upgrade
    docker-updater.sh    docker pull + recreate
    make-record.py       composes the JSON run record
  web/
    server.js            Express API + static server
    public/index.html    dashboard SPA

/var/log/patchpilot/
    runs.jsonl           append-only log, one JSON record per run
    runner-output.log    raw stdout/stderr from recent runs

/var/run/patchpilot/     trigger files written by the web UI
```

**systemd units**

| Unit | Runs as | Purpose |
|---|---|---|
| `patchpilot-web.service` | `patchpilot` | The dashboard |
| `patchpilot-trigger.path` | — | Watches `/var/run/patchpilot/` for trigger files |
| `patchpilot-trigger.service` | `root` | Executes `patch-runner.sh` |
| `patchpilot-run.timer` | — | Scheduled runs |

`systemd/patchpilot.tmpfiles.conf` is installed to `/etc/tmpfiles.d/` and recreates `/run/patchpilot/` at boot. `/var/run` is a link to `/run`, which is cleared on every restart.

### How privilege escalation works

The web server runs unprivileged and never calls `sudo`. To request a run it writes a timestamped file to `/var/run/patchpilot/`. A systemd path unit watches that directory and launches the trigger service, which runs as root. The web process can request a run but cannot control what runs — the command is fixed in the unit file.

This design also avoids depending on how `sudo` is implemented. Ubuntu 25.10 and later use `sudo-rs` by default, and versions before 0.2.13 don't support a wildcard in a sudoers rule's command arguments.

---

## API

| Endpoint | Method | Purpose |
|---|---|---|
| `/api/runs?limit=&page=` | GET | Paginated run history |
| `/api/runs/:id` | GET | Single run record |
| `/api/stats` | GET | Dashboard summary figures |
| `/api/docker/containers` | GET | Currently running containers |
| `/api/trigger` | POST | Queue a run — body: `{dry_run, system_only, docker_only}` |
| `/api/trigger/check` | GET | Readiness probe |
| `/api/diag` | GET | Full system state for troubleshooting |
| `/api/fixlog` | POST | Strip corrupt lines from `runs.jsonl` |
| `/api/healthz` | GET | Health check |

---

## Security

- The dashboard has **no authentication**. Put it behind a reverse proxy with auth, or bind it to localhost and reach it over an SSH tunnel, before exposing it beyond a trusted network.
- The web service runs as the unprivileged `patchpilot` user.
- Set `PATCHPILOT_TRIGGER_TOKEN` in `patchpilot-web.service` to require an `x-patchpilot-token` header on the trigger endpoint.

---

## Notes and limitations

- Containers are recreated with `docker run`, reconstructing config from `docker inspect`. Uncommon flags (`--cap-add`, `--device`, custom seccomp profiles) are not carried over. For complex stacks, Docker Compose remains the better tool — `docker compose pull && docker compose up -d`.
- Containers are briefly offline during recreation. Volume data is preserved; anything written to the container's writable layer is not.
- Run records are capped at 200 by default (`PATCHPILOT_MAX_LOGS`).

---

## Troubleshooting

| Symptom | Check |
|---|---|
| Dashboard won't load | `journalctl -u patchpilot-web -n 50` |
| Run Now does nothing | `curl -s localhost:7070/api/trigger/check \| python3 -m json.tool` |
| Run fails or hangs | `journalctl -u patchpilot-trigger.service -n 100` |
| Timer not firing | `systemctl list-timers 'patchpilot*'` |
| Dashboard shows parse errors | `curl -s -X POST localhost:7070/api/fixlog` |

For a full picture of system state: `curl -s localhost:7070/api/diag | python3 -m json.tool`

---

## License

MIT — see [LICENSE](LICENSE).
