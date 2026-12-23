#!/usr/bin/env bash
# cloudflare-realip.sh - print web server config that restores the real visitor IP
# behind Cloudflare. Without it, every request seems to come from Cloudflare, so
# IP-based blocks, rate limits and log analysis on the server stop working.
#
# Prints to the screen only; changes nothing. Review, then paste into the config.
#
# Usage: ./cloudflare-realip.sh nginx|apache
#
# If a proxy sits in front of the store (for example host nginx -> Docker
# container), the inner server must also trust the outer proxy's address.

set -euo pipefail
kind="${1:-nginx}"

ranges=$( { curl -fsS https://www.cloudflare.com/ips-v4; echo; curl -fsS https://www.cloudflare.com/ips-v6; echo; } \
    | grep -E '^[0-9a-fA-F:.]+/[0-9]+$' )
[ -n "$ranges" ] || { echo "Could not download the Cloudflare IP list." >&2; exit 1; }

echo "# Cloudflare IP ranges, fetched $(date +%F). Refresh a few times a year."
case "$kind" in
    nginx)
        echo "# nginx: put inside the http { } block, e.g. /etc/nginx/conf.d/cloudflare-realip.conf"
        while read -r ip; do echo "set_real_ip_from $ip;"; done <<< "$ranges"
        echo "real_ip_header CF-Connecting-IP;"
        ;;
    apache)
        echo "# Apache: enable with 'a2enmod remoteip', and use %a instead of %h in LogFormat"
        echo "RemoteIPHeader CF-Connecting-IP"
        while read -r ip; do echo "RemoteIPTrustedProxy $ip"; done <<< "$ranges"
        ;;
    *)
        echo "Usage: $0 nginx|apache" >&2
        exit 1
        ;;
esac
