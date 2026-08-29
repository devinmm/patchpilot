#!/usr/bin/env bash
# docker-updater.sh — Automated Docker container updater
# Safe to run standalone OR called by patch-runner.sh (which sets up FD3).
set -uo pipefail

DRY_RUN="${DRY_RUN:-false}"

ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }

# emit: write to FD3 only if it's open — never abort if FD3 is missing
emit() {
  local level="$1"; shift
  if { true >&3; } 2>/dev/null; then
    local msg
    msg=$(printf '%s' "$*" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read()))' 2>/dev/null || echo '"(encode error)"')
    echo "{\"ts\":\"$(ts)\",\"level\":\"${level}\",\"component\":\"docker\",\"msg\":${msg}}" >&3 2>/dev/null || true
  fi
}

recreate_container() {
  local cid="$1" cname="$2" image="$3"
  emit INFO "Recreating container: ${cname} (${image})"

  local inspect
  inspect=$(docker inspect "$cid" 2>/dev/null) || { emit ERROR "docker inspect failed for ${cname}"; return 1; }

  local restart_policy
  restart_policy=$(echo "$inspect" | python3 -c "
import sys,json; d=json.load(sys.stdin)[0]
rp=d['HostConfig']['RestartPolicy']
name=rp['Name']; mc=rp.get('MaximumRetryCount',0)
if name=='on-failure' and mc>0: print(f'on-failure:{mc}')
elif name: print(name)
else: print('no')
" 2>/dev/null || echo "unless-stopped")

  local run_flags=( --name "$cname" --restart "$restart_policy" -d )

  # Port bindings
  while IFS= read -r line; do
    [[ -n "$line" ]] && run_flags+=( -p "$line" )
  done < <(echo "$inspect" | python3 -c "
import sys,json
d=json.load(sys.stdin)[0]
pb=d['HostConfig'].get('PortBindings') or {}
for cp,bindings in pb.items():
  if bindings:
    for b in bindings:
      hp=b.get('HostPort','')
      if hp: print(f'{hp}:{cp}')
" 2>/dev/null)

  # Volume mounts
  while IFS= read -r line; do
    [[ -n "$line" ]] && run_flags+=( -v "$line" )
  done < <(echo "$inspect" | python3 -c "
import sys,json
d=json.load(sys.stdin)[0]
for m in d.get('Mounts',[]):
  t=m.get('Type','bind')
  src=m.get('Source','') if t=='bind' else m.get('Name','')
  dst=m.get('Destination','')
  mode=m.get('Mode','rw') or 'rw'
  if src and dst: print(f'{src}:{dst}:{mode}')
" 2>/dev/null)

  # Environment variables
  while IFS= read -r line; do
    [[ -n "$line" ]] && run_flags+=( -e "$line" )
  done < <(echo "$inspect" | python3 -c "
import sys,json
d=json.load(sys.stdin)[0]
skip={'PATH','HOME','TERM','HOSTNAME'}
for e in d['Config'].get('Env') or []:
  k=e.split('=',1)[0]
  if k not in skip: print(e)
" 2>/dev/null)

  # Network
  local primary_network
  primary_network=$(echo "$inspect" | python3 -c "
import sys,json
d=json.load(sys.stdin)[0]
nets=list(d['NetworkSettings']['Networks'].keys())
user=[n for n in nets if n not in ('bridge','host','none')]
print(user[0] if user else (nets[0] if nets else ''))
" 2>/dev/null || echo "")
  [[ -n "$primary_network" && "$primary_network" != "bridge" ]] && \
    run_flags+=( --network "$primary_network" )

  if [[ "$DRY_RUN" == "true" ]]; then
    emit INFO "DRY-RUN: would stop/rm/run ${cname} with: docker run ${run_flags[*]} ${image}"
    echo "DRY-RUN: would recreate ${cname}"
    return 0
  fi

  docker stop "$cid" 2>/dev/null || true
  docker rm   "$cid" 2>/dev/null || true

  if docker run "${run_flags[@]}" "$image" 2>/dev/null; then
    emit INFO "Container recreated successfully: ${cname}"
    return 0
  else
    emit ERROR "docker run failed for ${cname}"
    return 1
  fi
}

main() {
  emit INFO "Starting Docker container update check"

  if ! command -v docker &>/dev/null; then
    emit WARN "docker not found — skipping"
    echo "__DOCKER_RESULT__ {\"checked\":0,\"updated\":0,\"failed\":0,\"status\":\"skipped\",\"containers\":[]}"
    return 0
  fi

  if ! docker info &>/dev/null 2>&1; then
    emit WARN "Docker daemon not running — skipping"
    echo "__DOCKER_RESULT__ {\"checked\":0,\"updated\":0,\"failed\":0,\"status\":\"skipped\",\"containers\":[]}"
    return 0
  fi

  local containers=()
  while IFS='|' read -r cid cname image; do
    [[ -n "$cid" ]] && containers+=( "$cid|$cname|$image" )
  done < <(docker ps --format '{{.ID}}|{{.Names}}|{{.Image}}' 2>/dev/null || true)

  if [[ ${#containers[@]} -eq 0 ]]; then
    emit INFO "No running containers found"
    echo "__DOCKER_RESULT__ {\"checked\":0,\"updated\":0,\"failed\":0,\"status\":\"no-containers\",\"containers\":[]}"
    return 0
  fi

  emit INFO "Found ${#containers[@]} running container(s)"

  local checked=0 updated=0 failed=0
  local results_json="["
  local total=${#containers[@]}

  for entry in "${containers[@]}"; do
    IFS='|' read -r cid cname image <<< "$entry"
    checked=$(( checked + 1 ))

    emit INFO "Checking ${cname} (${image})"
    echo "→ Checking ${cname}…"

    local old_id new_id pull_output container_status="up-to-date"

    old_id=$(docker image inspect "$image" --format '{{.Id}}' 2>/dev/null || echo "")
    pull_output=$(docker pull "$image" 2>&1) || true
    new_id=$(docker image inspect "$image" --format '{{.Id}}' 2>/dev/null || echo "")

    echo "  pull: $(echo "$pull_output" | tail -1)"

    local update_found="false"
    if ! echo "$pull_output" | grep -q "Image is up to date"; then
      if [[ -n "$old_id" && -n "$new_id" && "$old_id" != "$new_id" ]]; then
        update_found="true"
        container_status="update-available"
        emit INFO "Update found for ${cname}"
        echo "  ✔ Update available for ${cname}"
      fi
    else
      echo "  ✓ ${cname} is up to date"
    fi

    if [[ "$update_found" == "true" ]]; then
      if recreate_container "$cid" "$cname" "$image"; then
        updated=$(( updated + 1 ))
        container_status="updated"
        emit INFO "Successfully updated: ${cname}"
        echo "  ✔ ${cname} updated"
      else
        failed=$(( failed + 1 ))
        container_status="failed"
        emit ERROR "Failed to update: ${cname}"
        echo "  ✘ ${cname} failed to update"
      fi
    fi

    local comma=","
    [[ $checked -eq $total ]] && comma=""
    results_json+="{\"name\":\"${cname}\",\"image\":\"${image}\",\"status\":\"${container_status}\"}${comma}"
  done

  results_json+="]"

  if [[ "$DRY_RUN" != "true" ]]; then
    docker image prune -f &>/dev/null 2>&1 || true
  fi

  local overall_status="up-to-date"
  [[ $updated -gt 0 && $failed -eq 0 ]] && overall_status="updated"
  [[ $updated -gt 0 && $failed -gt 0 ]] && overall_status="partial-failure"
  [[ $updated -eq 0 && $failed -gt 0 ]] && overall_status="failed"

  emit INFO "Docker update complete. checked=${checked} updated=${updated} failed=${failed}"
  echo "__DOCKER_RESULT__ {\"checked\":${checked},\"updated\":${updated},\"failed\":${failed},\"status\":\"${overall_status}\",\"containers\":${results_json}}"
}

main "$@"
