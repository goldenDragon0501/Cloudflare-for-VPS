#!/usr/bin/env bash
# nginx-asn-block.sh - print an nginx "geo" map that flags every IP range
# announced by the given networks (ASNs), using the public RIPEstat API.
# Useful against scrapers that rotate through thousands of IPs of one provider.
#
# Prints to the screen only; changes nothing.
#
# Usage: ./nginx-asn-block.sh ASN [ASN...] > /etc/nginx/conf.d/asn-block.conf
#   then, in each server block to protect:   if ($asn_block) { return 403; }
#
# Behind Cloudflare or another proxy, set up real-IP first (cloudflare-realip.sh),
# so the map sees the visitor's address instead of the proxy's.

set -euo pipefail
[ $# -gt 0 ] || { echo "Usage: $0 ASN [ASN...]" >&2; exit 1; }

echo "# Generated $(date +%F) by nginx-asn-block.sh for AS: $*"
echo "geo \$asn_block {"
echo "    default 0;"
for asn in "$@"; do
    asn="${asn#AS}"
    [[ "$asn" =~ ^[0-9]+$ ]] || { echo "invalid ASN: $asn" >&2; exit 1; }
    prefixes=$(curl -fsS "https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS$asn" \
        | grep -oE '"prefix": *"[0-9a-fA-F:.]+/[0-9]+"' | sed -E 's/.*"([^"]+)"$/\1/' | sort -u)
    [ -n "$prefixes" ] || { echo "no prefixes found for AS$asn" >&2; exit 1; }
    echo "    # AS$asn: $(wc -l <<< "$prefixes") prefixes"
    while read -r p; do echo "    $p 1;"; done <<< "$prefixes"
done
echo "}"
