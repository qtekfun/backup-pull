#!/bin/bash
#
# pull.sh — a NAS collects the backups of a server, read-only, over SSH (README.md)
#
#   pull loop          what the container runs: once every weekend, and again if it failed
#   pull now           collect now
#   pull force <name>  collect now, and accept many deletions or changes in that folder
#   pull check         log in and list what is offered; copies nothing
#   pull key           print the public key of this NAS
#
# The origin is not trusted: it only offers files to read. Nothing here takes orders from it, and a copy
# that would delete or change too much stops and asks.

set -uo pipefail
umask 077

BACKUP=${BACKUP:-/backup}   # the copies
STATE=${STATE:-/state}      # key of this NAS, time of the last good run
SEED=${SEED:-/seed}         # optional, read-only: the old copy, to avoid the network the first time
SOURCE_USER=${SOURCE_USER:-backup}
DUMPS=${DUMPS-dumps/current}                 # folder of the dumps at the origin; empty: there are none
RUN_HOUR=${RUN_HOUR:-6}                      # Saturday, local time (TZ)
MAX_DUMP_AGE_HOURS=${MAX_DUMP_AGE_HOURS:-48}
MAX_PERCENT=${MAX_PERCENT:-5}                # of the files of a folder, deleted or changed in one run
MIN_LIMIT=${MIN_LIMIT:-500}                  # but never stop below this number of files
KEEP_DUMPS=${KEEP_DUMPS:-8}
RETRY_HOURS=${RETRY_HOURS:-6}

# One folder per line: name (at the origin and here) | folder of an old copy, below SEED | patterns to skip
#   photos|old/photos|
#   cloud||/cache/ *.log
readarray -t MIRRORS < <(grep -vE '^[[:space:]]*(#|$)' <<<"${MIRRORS:-}")

PROBLEMS=()
SUMMARY=()
FORCE=""
WORK=""

log() { echo "[$(date '+%F %T')] $*"; }
problem() { log "PROBLEM: $*"; PROBLEMS+=("$*"); }

# notify <topic> <title> <message> <priority>
notify() {
  if [[ -z "${NTFY_URL:-}" || -z "${NTFY_TOKEN:-}" ]]; then log "ntfy is not set, message not sent: $2"; return 0; fi
  # The token goes in through stdin: it never shows up in the process list
  printf 'header = "Authorization: Bearer %s"\n' "$NTFY_TOKEN" | curl -fsS --retry 3 --max-time 20 -K - \
    -H "Title: $2" -H "Priority: $4" --data-binary "$3" "${NTFY_URL%/}/$1" >/dev/null || log "ntfy failed"
}
hc_ping() {
  [[ -n "${HC_PING_URL:-}" ]] || return 0
  curl -fsS --retry 3 --max-time 20 -o /dev/null "${HC_PING_URL%/}$1" || log "healthchecks failed"
}

setup() {
  mkdir -p "$STATE/ssh" "$BACKUP/dumps" "$BACKUP/files" || return 1
  if [[ ! -s "$STATE/ssh/id_ed25519" ]]; then
    ssh-keygen -q -t ed25519 -N "" -C nas-pull -f "$STATE/ssh/id_ed25519" || return 1
  fi
  if [[ -z "${SOURCE_HOST:-}" || -z "${SOURCE_HOST_KEY:-}" ]]; then log "SOURCE_HOST and SOURCE_HOST_KEY are needed"; return 1; fi
  if (( ${#MIRRORS[@]} == 0 )) && [[ -z "$DUMPS" ]]; then log "nothing to collect: MIRRORS and DUMPS are empty"; return 1; fi
  # A name is a relative folder, and nothing else: it ends up in paths of this side
  local entry
  for entry in "${MIRRORS[@]}"; do
    if [[ ! "${entry%%|*}" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*(/[A-Za-z0-9_][A-Za-z0-9._-]*)*$ ]]; then log "not a valid folder: ${entry%%|*}"; return 1; fi
  done
  # The identity of the origin is written down here: a different server is refused
  echo "$SOURCE_HOST $SOURCE_HOST_KEY" >"$STATE/ssh/known_hosts"
  export RSYNC_RSH="ssh -p ${SOURCE_PORT:-22} -i $STATE/ssh/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=$STATE/ssh/known_hosts -o ConnectTimeout=20 -o ServerAliveInterval=30 -o ServerAliveCountMax=4"
}

# rsync says 24 when a file vanished while it copied: normal in a service that is running
run_rsync() {
  local rc
  rsync --timeout=600 "$@"; rc=$?
  [[ $rc -eq 24 ]] && rc=0
  return $rc
}

collect_dumps() {
  local new="$BACKUP/dumps/.incoming" created age target listed found
  log "dumps: collecting"
  if ! run_rsync -rt --delete "$SOURCE_USER@$SOURCE_HOST:$DUMPS/" "$new/"; then problem "dumps: could not be read"; return; fi
  created=$(head -c 20 "$new/CREATED" 2>/dev/null | tr -d '\n')
  if [[ ! "$created" =~ ^[0-9]{9,11}$ ]]; then problem "dumps: no date"; return; fi
  age=$(( ($(date +%s) - created) / 3600 ))
  if (( age > MAX_DUMP_AGE_HOURS || age < -1 )); then problem "dumps: ${age} hours old, the limit is ${MAX_DUMP_AGE_HOURS}"; return; fi
  if ! (cd "$new" && sha256sum --check --quiet --strict SHA256SUMS) >&2; then problem "dumps: checksums do not match"; return; fi
  listed=$(wc -l <"$new/SHA256SUMS")
  found=$(find "$new" -type f ! -path "$new/SHA256SUMS" ! -path "$new/CREATED" | wc -l)
  if [[ "$listed" -ne "$found" || "$listed" -eq 0 ]]; then problem "dumps: ${found} files, ${listed} in the list"; return; fi
  target="$BACKUP/dumps/$(date -d "@$created" +%F_%H%M)"
  if [[ -e "$target" ]]; then
    rm -rf "${new:?}"
  else
    mv "$new" "$target" || { problem "dumps: could not be stored"; return; }
  fi
  find "$BACKUP/dumps" -mindepth 1 -maxdepth 1 -type d -name '20*' | sort | head -n "-$KEEP_DUMPS" | xargs -r -d '\n' rm -rf --
  SUMMARY+=("dumps: $(basename "$target"), $(du -sh "$target" | cut -f1)")
}

# mirror <name> <seed> <patterns>
mirror() {
  local name="$1" dst="$BACKUP/files/$1" plan="$WORK/plan" total limit deleted changed new rc pattern patterns
  local opts=(-a --numeric-ids --no-devices --no-specials --delete-delay --partial-dir=.rsync-partial)
  read -r -a patterns <<<"$3"
  for pattern in "${patterns[@]}"; do opts+=("--exclude=$pattern"); done
  mkdir -p "$dst" || { problem "$name: no folder"; return; }
  if [[ -n "$2" && -d "$SEED/$2" ]]; then opts+=("--copy-dest=$SEED/$2"); fi

  log "$name: comparing"
  if ! run_rsync "${opts[@]}" --dry-run --itemize-changes "$SOURCE_USER@$SOURCE_HOST:$name/" "$dst/" >"$plan"; then problem "$name: could not be compared"; return; fi
  total=$(find "$dst" -type f | wc -l)
  deleted=$(grep -c '^\*deleting' "$plan")
  new=$(grep -cE '^[>c]f\+' "$plan")
  changed=$(grep -cE '^[>c]f[^+]*[cst]' "$plan")
  limit=$(( total * MAX_PERCENT / 100 ))
  if (( limit < MIN_LIMIT )); then limit=$MIN_LIMIT; fi
  log "$name: ${total} files here; ${new} new, ${changed} changed, ${deleted} deleted; limit ${limit}"
  # The first time there is nothing to protect (with an old copy at hand, its differences count as changes)
  if [[ "$FORCE" != "$name" ]] && (( total > 0 )); then
    if (( deleted > limit || changed > limit )); then
      problem "$name: NOT copied, it would delete ${deleted} and change ${changed} of ${total}. If you did that: pull force $name"
      return
    fi
    # A folder that is small enough to stay below the minimum must not be emptied either
    if (( deleted >= total )); then problem "$name: NOT copied, the origin is empty"; return; fi
    # Belt and braces: the origin may change between the comparison and the copy
    opts+=("--max-delete=$limit")
  fi

  log "$name: copying"
  run_rsync "${opts[@]}" "$SOURCE_USER@$SOURCE_HOST:$name/" "$dst/"; rc=$?
  if [[ $rc -ne 0 ]]; then problem "$name: rsync failed (exit ${rc})"; return; fi
  SUMMARY+=("$name: +${new} ~${changed} -${deleted}")
}

run() {
  local entry name seed patterns used
  exec 9>"$STATE/lock"
  flock -n 9 || { log "another run is in progress"; return 1; }
  PROBLEMS=(); SUMMARY=()
  WORK=$(mktemp -d) || return 1
  date +%s >"$STATE/last_try"
  log "Starting"
  hc_ping /start
  if [[ -n "$DUMPS" ]]; then collect_dumps; fi
  for entry in "${MIRRORS[@]}"; do
    IFS='|' read -r name seed patterns <<<"$entry"
    mirror "$name" "$seed" "$patterns"
  done
  rm -rf "${WORK:?}"
  used=$(df --output=pcent "$BACKUP" | tail -1 | tr -dc 0-9)
  if (( ${used:-0} >= 90 )); then problem "the disk is ${used} % full"; fi
  flock -u 9
  if (( ${#PROBLEMS[@]} == 0 )); then
    date +%s >"$STATE/last_ok"
    log "OK"
    notify "${NTFY_OK_TOPIC:-homelab-warnings}" "NAS: backup collected" "$(printf '%s\n' "${SUMMARY[@]}" "disk: ${used} %")" low
    hc_ping ""
    return 0
  fi
  log "Finished WITH PROBLEMS"
  notify "${NTFY_ALERT_TOPIC:-homelab-alerts}" "NAS: backup NOT complete" "$(printf '%s\n' "${PROBLEMS[@]}")" high
  hc_ping /fail
  return 1
}

read_time() { local t; t=$(cat "$1" 2>/dev/null); [[ "$t" =~ ^[0-9]+$ ]] && echo "$t" || echo 0; }

# The weekend that is due: from Saturday at RUN_HOUR to Sunday at 18:00, before the NAS goes off
due() {
  local now start
  now=$(date +%s)
  case "$(date +%u)" in
    6) start=$(date -d "today ${RUN_HOUR}:00" +%s) ;;
    7) start=$(date -d "yesterday ${RUN_HOUR}:00" +%s)
       (( now < $(date -d "today 18:00" +%s) )) || return 1 ;;
    *) return 1 ;;
  esac
  (( now >= start && $(read_time "$STATE/last_ok") < start )) || return 1
  (( now - $(read_time "$STATE/last_try") >= RETRY_HOURS * 3600 || $(read_time "$STATE/last_try") < start ))
}

setup || exit 1
case "${1:-loop}" in
  loop)
    log "Waiting for Saturday ${RUN_HOUR}:00 (${TZ:-UTC}). Public key of this NAS:"
    cat "$STATE/ssh/id_ed25519.pub"
    trap 'exit 0' TERM INT
    while true; do
      if due; then run; fi
      sleep 300 & wait $!
    done ;;
  now) run ;;
  force) FORCE="${2:?name of the folder}"; run ;;
  check)
    for entry in ${DUMPS:+"$DUMPS"} "${MIRRORS[@]}"; do
      name="${entry%%|*}"
      printf '%s: ' "$name"
      if rsync --timeout=60 --list-only "$SOURCE_USER@$SOURCE_HOST:$name/" >/dev/null; then echo "readable"; else echo "FAILED"; fi
    done ;;
  key) cat "$STATE/ssh/id_ed25519.pub" ;;
  *) echo "usage: pull loop|now|force <name>|check|key" >&2; exit 2 ;;
esac
