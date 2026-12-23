#!/usr/bin/env bash
# monitor.sh - record CPU, memory and PHP-FPM usage to a CSV file, then print a
# summary. Read-only; changes nothing.
#
# Usage: ./monitor.sh [INTERVAL_SECONDS] [DURATION_MINUTES] [OUTPUT_CSV]
#   defaults: every 10 s, for 60 min, to monitor-YYYYmmdd-HHMM.csv
#   Set MAX_CHILDREN=24 to count how often PHP-FPM ran at its worker limit.
#
# In the background:  nohup ./monitor.sh 10 240 > monitor.log 2>&1 &

set -u
INTERVAL="${1:-10}"
DURATION="${2:-60}"
OUT="${3:-monitor-$(date +%Y%m%d-%H%M).csv}"
MAX_CHILDREN="${MAX_CHILDREN:-}"

# /proc/stat cpu: user nice system idle iowait irq softirq steal
read_cpu() {
    awk '/^cpu / {print $2+$3+$4+$7+$8, $6, $9, $2+$3+$4+$5+$6+$7+$8+$9}' /proc/stat
}

echo "time,load1,cpu_busy_pct,iowait_pct,steal_pct,mem_used_mb,mem_avail_mb,swap_used_mb,fpm_workers,fpm_rss_mb" > "$OUT"
echo "Recording every ${INTERVAL}s for ${DURATION} min to $OUT"

end=$(( $(date +%s) + DURATION * 60 ))
read -r b0 w0 s0 t0 < <(read_cpu)
while [ "$(date +%s)" -lt "$end" ]; do
    sleep "$INTERVAL"
    read -r b1 w1 s1 t1 < <(read_cpu)
    dt=$(( t1 - t0 )); [ "$dt" -gt 0 ] || dt=1
    busy=$(( 100 * (b1 - b0) / dt ))
    iow=$(( 100 * (w1 - w0) / dt ))
    steal=$(( 100 * (s1 - s0) / dt ))
    b0=$b1; w0=$w1; s0=$s1; t0=$t1
    load=$(cut -d' ' -f1 /proc/loadavg)
    mem=$(awk '/^MemTotal/ {t=$2} /^MemAvailable/ {a=$2} /^SwapTotal/ {st=$2} /^SwapFree/ {sf=$2}
               END {printf "%d,%d,%d", (t-a)/1024, a/1024, (st-sf)/1024}' /proc/meminfo)
    fpm=$(ps -eo rss=,args= | awk '/php-fpm: pool/ {n++; r+=$1} END {printf "%d,%d", n, r/1024}')
    echo "$(date '+%F %T'),$load,$busy,$iow,$steal,$mem,$fpm" >> "$OUT"
done

awk -F, -v maxc="$MAX_CHILDREN" '
    NR == 1 { next }
    { n++; cpu += $3
      if ($3 > pc) pc = $3; if ($4 > pw) pw = $4; if ($5 > ps) ps = $5; if ($2 > pl) pl = $2
      if (n == 1 || $7 < ma) ma = $7; if ($8 > sw) sw = $8
      if ($9 > fw) fw = $9; if ($10 > fr) fr = $10
      if (maxc != "" && $9 >= maxc) full++ }
    END {
      if (!n) { print "no samples recorded"; exit }
      printf "\nSummary of %d samples\n", n
      printf "  CPU busy:        avg %d%%, peak %d%%\n", cpu / n, pc
      printf "  Disk wait peak:  %d%%   (high = disk is the bottleneck)\n", pw
      printf "  CPU steal peak:  %d%%   (high = the VPS host is overloaded)\n", ps
      printf "  Load peak:       %s\n", pl
      printf "  Lowest free mem: %d MB, swap used peak %d MB\n", ma, sw
      printf "  PHP-FPM peak:    %d workers, %d MB\n", fw, fr
      if (maxc != "") printf "  At worker limit: %d of %d samples (max_children=%s)\n", full + 0, n, maxc
    }' "$OUT"
