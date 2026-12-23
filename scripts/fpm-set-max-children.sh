#!/usr/bin/env bash
# fpm-set-max-children.sh - safely change pm.max_children of a PHP-FPM pool and
# reload PHP-FPM gracefully (no restart, the site stays up).
#
# Dry run by default: runs every check and shows what would change.
# Add --apply to make the change.
#
# Checks (all must pass, otherwise nothing is changed):
#   * the server has at least --min-cpus vCPUs (default 4: the CPU upgrade is done)
#   * exactly one PHP-FPM master (or the one in --container) and one config line to edit
#   * the new worker count fits in memory, based on the current average worker size
#   * the PHP-FPM config test passes after the edit (otherwise the backup is restored)
#
# Usage (as root):
#   ./fpm-set-max-children.sh [--value 24] [--min-cpus 4] [--container NAME]
#                             [--pool-file PATH] [--check-url URL] [--apply]

set -euo pipefail

VALUE=24
MIN_CPUS=4
CONTAINER=""
POOL_FILE=""
CHECK_URL=""
APPLY=0
MEM_BUDGET_PCT=80

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "-> $*"; }
warn() { echo "WARNING: $*" >&2; }

while [ $# -gt 0 ]; do
    case "$1" in
        --value)     VALUE="$2"; shift 2 ;;
        --min-cpus)  MIN_CPUS="$2"; shift 2 ;;
        --container) CONTAINER="$2"; shift 2 ;;
        --pool-file) POOL_FILE="$2"; shift 2 ;;
        --check-url) CHECK_URL="$2"; shift 2 ;;
        --apply)     APPLY=1; shift ;;
        -h|--help)   sed -n '2,18p' "$0"; exit 0 ;;
        *)           die "unknown option: $1 (see --help)" ;;
    esac
done
[[ "$VALUE" =~ ^[1-9][0-9]*$ ]] || die "--value must be a positive integer"
[ "$(id -u)" -eq 0 ] || die "run as root"

# Run a shell command on the host, or inside the container.
run() {
    if [ -n "$CONTAINER" ]; then docker exec "$CONTAINER" sh -c "$1"; else sh -c "$1"; fi
}

# 1. CPU: the change is only allowed after the upgrade.
cpus=$(nproc)
info "vCPUs: $cpus (required: $MIN_CPUS)"
[ "$cpus" -ge "$MIN_CPUS" ] || die "only $cpus vCPUs: the CPU upgrade is not active yet. Nothing changed."

# 2. Find the PHP-FPM master (host PID) and its main config file.
if [ -n "$CONTAINER" ]; then
    masters=$(docker top "$CONTAINER" -eo pid,args | grep 'php-fpm: master' || true)
else
    masters=$(ps -eo pid,args | grep '[p]hp-fpm: master' || true)
fi
[ -n "$masters" ] || die "no running PHP-FPM master found${CONTAINER:+ in container $CONTAINER}"
[ "$(printf '%s\n' "$masters" | wc -l)" -eq 1 ] || die "several PHP-FPM masters found:
$masters
If PHP-FPM runs in Docker, pass --container NAME."
MASTER_PID=$(printf '%s\n' "$masters" | awk '{print $1}')
MAIN_CONF=$(printf '%s\n' "$masters" | sed -nE 's/.*master process \((.*)\).*/\1/p')
FPM_BIN=$(readlink "/proc/$MASTER_PID/exe" | sed 's/ (deleted)$//')
[ -n "$MAIN_CONF" ] && [ -n "$FPM_BIN" ] || die "cannot read the PHP-FPM master details (PID $MASTER_PID)"
run "test -f '$MAIN_CONF'" || die "$MAIN_CONF is not on the host. Is PHP-FPM running in Docker? Pass --container NAME."
info "PHP-FPM master: PID $MASTER_PID, binary $FPM_BIN, config $MAIN_CONF"

# 3. Find the one file and line that sets pm.max_children.
MC_RE='^[[:space:]]*pm\.max_children[[:space:]]*='
if [ -z "$POOL_FILE" ]; then
    files=$(run "find '$(dirname "$MAIN_CONF")' -name '*.conf' -type f -exec grep -lE '$MC_RE' {} +" || true)
    [ -n "$files" ] || die "no pool file sets pm.max_children under $(dirname "$MAIN_CONF")"
    [ "$(printf '%s\n' "$files" | wc -l)" -eq 1 ] || die "several files set pm.max_children:
$files
Choose one with --pool-file PATH."
    POOL_FILE="$files"
fi
lines=$(run "grep -cE '$MC_RE' '$POOL_FILE'" || true)
[ "$lines" = "1" ] || die "$POOL_FILE has ${lines:-0} pm.max_children lines (expected exactly 1)"
CURRENT=$(run "sed -nE 's/$MC_RE[[:space:]]*([0-9]+).*/\1/p' '$POOL_FILE'")
[ -n "$CURRENT" ] || die "cannot read the current pm.max_children in $POOL_FILE"
info "pool file: $POOL_FILE"
info "pm.max_children: $CURRENT -> $VALUE"
[ "$CURRENT" != "$VALUE" ] || { info "already $VALUE, nothing to do."; exit 0; }

# 4. Memory: estimate with the current average worker size.
read -r n_workers rss_kb max_kb < <(ps -o rss= --ppid "$MASTER_PID" | awk '{n++; s+=$1; if ($1>m) m=$1} END {print n+0, s+0, m+0}')
[ "$n_workers" -gt 0 ] || die "no PHP-FPM workers running, cannot estimate memory"
avg_kb=$(( rss_kb / n_workers ))
avail_kb=$(awk '/MemAvailable/ {print $2}' /proc/meminfo)
budget_kb=$(( (avail_kb + rss_kb) * MEM_BUDGET_PCT / 100 ))
need_kb=$(( VALUE * avg_kb ))
info "workers now: $n_workers, avg $(( avg_kb / 1024 )) MB, largest $(( max_kb / 1024 )) MB"
info "estimated need: $(( need_kb / 1024 )) MB for $VALUE workers; budget ($MEM_BUDGET_PCT% of available + current workers): $(( budget_kb / 1024 )) MB"
[ "$need_kb" -le "$budget_kb" ] || die "not enough memory for $VALUE workers. Nothing changed."
[ $(( VALUE * max_kb )) -le "$budget_kb" ] || warn "if every worker grew to the largest current size ($(( max_kb / 1024 )) MB), $VALUE workers would exceed the budget. Monitor memory after the change."
if [ -n "$CONTAINER" ]; then
    limit=$(docker inspect -f '{{.HostConfig.Memory}}' "$CONTAINER")
    if [ "$limit" -gt 0 ] && [ "$need_kb" -gt $(( limit / 1024 * MEM_BUDGET_PCT / 100 )) ]; then
        die "container memory limit ($(( limit / 1048576 )) MB) is too small for $VALUE workers"
    fi
    mounts=$(docker inspect -f '{{range .Mounts}}{{.Destination}}{{"\n"}}{{end}}' "$CONTAINER")
    persistent=0
    while read -r m; do
        [ -n "$m" ] && case "$POOL_FILE" in "$m"/*|"$m") persistent=1 ;; esac
    done <<< "$mounts"
    [ "$persistent" -eq 1 ] || warn "$POOL_FILE is inside the container image: the change is lost if the container is recreated. Also update the image or compose files."
fi

# 5. Graceful reload depends on process_control_timeout.
pct=$(run "'$FPM_BIN' -tt -y '$MAIN_CONF' 2>&1" | sed -nE 's/.*process_control_timeout = ([0-9]+).*/\1/p' | head -1)
if [ "${pct:-0}" = "0" ]; then
    warn "process_control_timeout is 0: requests in progress during the reload may be cut. Consider setting it to 10s in $MAIN_CONF."
fi

if [ "$APPLY" -ne 1 ]; then
    echo
    info "Dry run: all checks passed. Run again with --apply to make the change."
    exit 0
fi

# 6. Apply: backup, edit, test (restore on failure), graceful reload.
BACKUP="$POOL_FILE.bak-$(date +%Y%m%d-%H%M%S)"
run "cp -p '$POOL_FILE' '$BACKUP'"
info "backup: $BACKUP"
restore() { run "cp -p '$BACKUP' '$POOL_FILE'"; die "$1 The original file was restored; nothing else changed."; }

run "sed -i -E 's/($MC_RE[[:space:]]*)[0-9]+/\1$VALUE/' '$POOL_FILE'"
run "'$FPM_BIN' -t -y '$MAIN_CONF'" >/dev/null 2>&1 || restore "the PHP-FPM config test failed."
run "'$FPM_BIN' -tt -y '$MAIN_CONF' 2>&1" | grep -qE "pm\.max_children = $VALUE\b" \
    || restore "the new value is not effective (another file overrides it)."
info "config test passed"

kill -USR2 "$MASTER_PID"
info "graceful reload sent (USR2) to PID $MASTER_PID"
sleep 5
kill -0 "$MASTER_PID" 2>/dev/null || die "PHP-FPM master is not running after the reload! Restore with: cp -p '$BACKUP' '$POOL_FILE', then start PHP-FPM."
info "PHP-FPM is running with $(ps -o pid= --ppid "$MASTER_PID" | wc -l) workers"

if [ -n "$CHECK_URL" ]; then
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$CHECK_URL" || true)
    info "site check $CHECK_URL -> HTTP $code"
    [[ "$code" =~ ^(2|3) ]] || warn "the site did not answer with 2xx/3xx. Check it now."
fi

echo
info "Done. To undo: cp -p '$BACKUP' '$POOL_FILE' && kill -USR2 $MASTER_PID${CONTAINER:+ (run cp inside container $CONTAINER)}"
