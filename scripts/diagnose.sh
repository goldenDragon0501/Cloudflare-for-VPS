#!/usr/bin/env bash
# diagnose.sh - read-only health snapshot of a Linux VPS running PHP-FPM
# (on the host or inside Docker containers). It changes nothing.
# Run as root for complete output.
#
# Usage: ./diagnose.sh [ACCESS_LOG] [LINES]
#   ACCESS_LOG  web server access log in "combined" format (auto-detected if omitted)
#   LINES       how many of the most recent log lines to analyse (default 50000)

set -u
LOG="${1:-}"
LINES="${2:-50000}"
CONF_RE='^[[:space:]]*(pm(\.[a-z_]+)?|request_terminate_timeout|request_slowlog_timeout|slowlog|process_control_timeout)[[:space:]]*='

section() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

section "System"
echo "Host:   $(hostname)"
echo "Date:   $(date '+%F %T %Z')"
echo "Uptime: $(uptime)"
echo "vCPUs:  $(nproc)  ($(grep -m1 'model name' /proc/cpuinfo | cut -d: -f2- | sed 's/^ *//'))"
free -m
df -hT -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null

section "CPU and disk wait (vmstat, 5 samples of 1s)"
if have vmstat; then
    vmstat -w 1 5
    echo "us+sy = CPU busy | wa = waiting on disk | st = stolen by the hypervisor | r above vCPUs = CPU queue"
else
    echo "vmstat not installed"
fi
if have iostat; then
    section "Disk I/O (iostat)"
    iostat -dx 1 3
fi

section "Top processes by CPU"
ps -eo pid,user,pcpu,pmem,rss,etime,args --sort=-pcpu | head -15

section "Out-of-memory events"
oom=$({ dmesg -T 2>/dev/null || journalctl -k --no-pager 2>/dev/null; } | grep -iE 'out of memory|oom-kill|killed process' | tail -10)
echo "${oom:-none found}"

section "PHP-FPM masters and workers (host and containers)"
ps -eo pid,args | grep '[p]hp-fpm: master' || echo "no php-fpm master found"
ps -eo rss=,args= | awk '/php-fpm: pool/ {p=$NF; n[p]++; r[p]+=$1; if ($1>m[p]) m[p]=$1; total++}
    END {
        if (!total) { print "no php-fpm workers found"; exit }
        printf "%-20s %8s %12s %12s %12s\n", "pool", "workers", "avg MB", "max MB", "total MB"
        for (p in n) printf "%-20s %8d %12.1f %12.1f %12.1f\n", p, n[p], r[p]/n[p]/1024, m[p]/1024, r[p]/1024
    }'

section "PHP-FPM settings (host)"
host_conf=$(find /etc/php* /etc/php-fpm* /usr/local/etc /opt -name '*.conf' -type f 2>/dev/null \
    | xargs -r grep -HE "$CONF_RE" 2>/dev/null)
echo "${host_conf:-no PHP-FPM config found on the host}"

section "\"max_children reached\" warnings (host logs)"
hits=$(grep -hs 'reached pm.max_children' /var/log/php*fpm*.log /var/log/php-fpm/*.log 2>/dev/null | tail -10)
echo "${hits:-none found}"

for path in $(printf '%s\n' "$host_conf" | sed -nE 's/.*:[[:space:]]*slowlog[[:space:]]*=[[:space:]]*//p' | grep -v '\$' | sort -u); do
    if [ -r "$path" ]; then
        section "Slow log $path (last 40 lines)"
        tail -n 40 "$path"
    fi
done

if have docker; then
    section "Docker containers"
    docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
    for c in $(docker ps --format '{{.Names}}'); do
        if docker exec "$c" sh -c 'ls /usr/local/sbin/php-fpm /usr/sbin/php-fpm* 2>/dev/null | grep -q .' 2>/dev/null; then
            section "PHP-FPM settings in container $c"
            docker exec "$c" sh -c "find /usr/local/etc /etc -name '*.conf' -type f 2>/dev/null | xargs grep -HE '$CONF_RE' 2>/dev/null"
            echo "\"max_children reached\" warnings in the last 24h of container output:"
            docker logs --since 24h "$c" 2>&1 | grep 'reached pm.max_children' | tail -5 || true
        fi
    done
    section "Container resource use"
    docker stats --no-stream
fi

if [ -z "$LOG" ]; then
    for f in /var/log/nginx/access.log /var/log/apache2/access.log /var/log/httpd/access_log; do
        if [ -r "$f" ]; then LOG="$f"; break; fi
    done
fi
if [ -z "$LOG" ] || [ ! -r "$LOG" ]; then
    section "Traffic"
    echo "No access log found. Pass its path as the first argument."
    echo "If the web server runs in Docker, use its bind-mounted log path, or:"
    echo "  docker logs --since 24h <web-container> > /tmp/access.log 2>/dev/null; ./diagnose.sh /tmp/access.log"
    exit 0
fi

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
tail -n "$LINES" "$LOG" > "$tmp"

section "Traffic: last $(wc -l < "$tmp") requests in $LOG"
awk -F'[][]' 'NR==1 {print "From: " $2} END {print "To:   " $2}' "$tmp"
top() { sort | uniq -c | sort -rn | head -"${1:-15}"; }
echo; echo "Top client IPs:";            awk '{print $1}' "$tmp" | top
echo; echo "Top /24 networks (rotating IPs often share one):"
awk '{split($1, a, "."); if (a[4] != "") print a[1] "." a[2] "." a[3] ".0/24"}' "$tmp" | top
echo; echo "Top user agents:";           awk -F'"' '{print $6}' "$tmp" | top
echo; echo "Top paths (without query):"; awk '{split($7, p, "?"); print p[1]}' "$tmp" | top
echo; echo "Status codes:";              awk '{print $9}' "$tmp" | top 10
echo; echo "Busiest minutes:";           awk -F'[][]' '{print substr($2, 1, 17)}' "$tmp" | top 10
