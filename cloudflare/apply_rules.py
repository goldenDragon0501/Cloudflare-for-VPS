#!/usr/bin/env python3
"""Anti-scraper WAF rules for a Cloudflare zone (works on the Free plan).

Rules, in order:
  1. Skip      - verified bots (Google, Bing...), the store API (/api/),
                 payment notifications (POST) and, with --hosts, every hostname
                 that is not the store, so they never hit rules 2-4.
  2. Block     - GET/HEAD with an empty user agent or from common scraping tools.
  3. Challenge - GET/HEAD from cloud/datacenter networks. Real shoppers browse
                 from home or mobile networks; people still pass the challenge.
  4. Rate limit- more than RL_REQUESTS dynamic requests in 10 s from one IP
                 is blocked for 10 s (images, CSS and JS are not counted).

POST requests are never blocked by rules 2-3, so webhooks from integrations
keep working. Bot Fight Mode is deliberately NOT used: on the Free plan it
cannot be bypassed and can break integrations.

Dry run by default: prints the rules. Add --apply to send them.
It never overwrites rules it did not create (tagged "[cf-vps]").
--remove deletes only the rules it created.

Environment:
  CF_API_TOKEN  API token with Zone > Zone WAF > Edit (and Zone > Zone > Read
                when using --domain)
  CF_ZONE_ID    zone id (or pass --domain example.com)

Only the Python standard library is needed.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.request

API = "https://api.cloudflare.com/client/v4"
TAG = "[cf-vps]"
CUSTOM_PHASE = "http_request_firewall_custom"
RATELIMIT_PHASE = "http_ratelimit"

SCRAPER_UA = [
    "python-requests", "python-urllib", "aiohttp", "httpx", "scrapy",
    "curl/", "wget/", "go-http-client", "okhttp", "java/", "apache-httpclient",
    "libwww-perl", "node-fetch", "axios/", "headlesschrome", "phantomjs",
    "puppeteer", "playwright", "selenium", "httrack", "colly",
]
# Large cloud / hosting / proxy networks.
DATACENTER_ASNS = [
    16509, 14618,      # Amazon AWS
    15169, 396982,     # Google Cloud
    8075,              # Microsoft Azure
    14061,             # DigitalOcean
    16276,             # OVH
    24940,             # Hetzner
    63949,             # Akamai / Linode
    20473,             # Vultr
    51167,             # Contabo
    45102,             # Alibaba Cloud
    132203,            # Tencent Cloud
    31898,             # Oracle Cloud
    150436, 396986,    # BytePlus / ByteDance (seen scraping with rotating IPs)
    9009,              # M247 (VPN / proxy)
    212238,            # Datacamp (proxy)
]
# CS-Cart static files; not counted by the rate limit.
STATIC_PREFIXES = ["/images/", "/design/", "/js/", "/var/"]

READ_ONLY = 'http.request.method in {"GET" "HEAD"}'


def custom_rules(hosts=None):
    tools = " or ".join(f'lower(http.user_agent) contains "{t}"' for t in SCRAPER_UA)
    asns = " ".join(str(a) for a in DATACENTER_ASNS)
    skip = (
        '(cf.client.bot)'
        ' or (starts_with(http.request.uri.path, "/api/"))'
        ' or (http.request.method eq "POST"'
        ' and http.request.uri.query contains "dispatch=payment_notification")'
    )
    if hosts:
        # Other hostnames in the zone (tag servers, chatbots...) are left alone.
        skip += " or (not http.host in {%s})" % " ".join(f'"{h}"' for h in hosts)
    return [
        {
            "description": f"{TAG} skip: verified bots, store API, payment notifications, other hosts",
            "expression": skip,
            "action": "skip",
            "action_parameters": {"ruleset": "current", "phases": [RATELIMIT_PHASE]},
            "logging": {"enabled": True},
        },
        {
            "description": f"{TAG} block: scraping tools and empty user agents",
            "expression": f'({READ_ONLY}) and (http.user_agent eq "" or {tools})',
            "action": "block",
        },
        {
            "description": f"{TAG} challenge: cloud and datacenter networks",
            "expression": f"({READ_ONLY}) and (ip.src.asnum in {{{asns}}})",
            "action": "managed_challenge",
        },
    ]


def ratelimit_rules(requests_per_10s):
    not_static = " and ".join(
        f'not starts_with(http.request.uri.path, "{p}")' for p in STATIC_PREFIXES)
    return [{
        "description": f"{TAG} rate limit: dynamic pages per IP",
        "expression": f"({not_static})",
        "action": "block",
        "ratelimit": {
            "characteristics": ["cf.colo.id", "ip.src"],
            "period": 10,
            "requests_per_period": requests_per_10s,
            "mitigation_timeout": 10,
        },
    }]


def call(method, path, token, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method, headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, json.load(resp)
    except urllib.error.HTTPError as err:
        try:
            return err.code, json.load(err)
        except ValueError:
            return err.code, {"errors": [{"message": str(err)}]}


def errors(payload):
    return "; ".join(f"{e.get('code', '')} {e.get('message', '')}".strip()
                     for e in payload.get("errors", [])) or "unknown error"


def zone_id_for(domain, token):
    status, payload = call("GET", f"/zones?name={domain}", token)
    if status != 200 or not payload.get("result"):
        sys.exit(f"Zone {domain} not found or not accessible: {errors(payload)}")
    return payload["result"][0]["id"]


def current_rules(zone, phase, token):
    """Return the rules of the phase entrypoint, or [] when it does not exist yet."""
    status, payload = call("GET", f"/zones/{zone}/rulesets/phases/{phase}/entrypoint", token)
    if status == 404:
        return []
    if status != 200:
        sys.exit(f"[{phase}] cannot read current rules: {errors(payload)}")
    return payload["result"].get("rules", [])


def put_rules(zone, phase, rules, token):
    status, payload = call("PUT", f"/zones/{zone}/rulesets/phases/{phase}/entrypoint",
                           token, {"rules": rules})
    if status == 200 and payload.get("success"):
        print(f"[{phase}] OK: {len(rules)} rule(s) now active")
        return True
    print(f"[{phase}] FAILED: {errors(payload)}")
    return False


def strip(rule):
    keep = ("description", "expression", "action", "action_parameters",
            "ratelimit", "enabled", "logging")
    return {k: v for k, v in rule.items() if k in keep}


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--domain", help="look up the zone id by domain name")
    ap.add_argument("--hosts", help="comma-separated store hostnames to protect, e.g. "
                    "example.com,www.example.com; other hostnames in the zone are skipped "
                    "(default: protect every hostname)")
    ap.add_argument("--rate", type=int, default=int(os.environ.get("RL_REQUESTS", 30)),
                    help="dynamic requests allowed per IP per 10 s (default 30)")
    ap.add_argument("--no-ratelimit", action="store_true", help="skip the rate limit rule")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--apply", action="store_true", help="send the rules to Cloudflare")
    mode.add_argument("--remove", action="store_true", help="delete the rules this script created")
    args = ap.parse_args()

    hosts = [h.strip().lower() for h in (args.hosts or "").split(",") if h.strip()]
    wanted = {CUSTOM_PHASE: custom_rules(hosts)}
    if not args.no_ratelimit:
        wanted[RATELIMIT_PHASE] = ratelimit_rules(args.rate)

    if not (args.apply or args.remove):
        print(json.dumps(wanted, indent=2))
        print("\nDry run only. Add --apply to send these rules.", file=sys.stderr)
        return 0

    token = os.environ.get("CF_API_TOKEN") or sys.exit("Set CF_API_TOKEN.")
    zone = os.environ.get("CF_ZONE_ID") or (args.domain and zone_id_for(args.domain, token)) \
        or sys.exit("Set CF_ZONE_ID or pass --domain.")

    ok = True
    for phase, rules in wanted.items():
        existing = current_rules(zone, phase, token)
        foreign = [strip(r) for r in existing if not r.get("description", "").startswith(TAG)]
        if args.remove:
            ok &= put_rules(zone, phase, foreign, token)
        elif foreign:
            print(f"[{phase}] SKIPPED: the zone already has {len(foreign)} rule(s) "
                  "not created by this script:")
            for r in foreign:
                print(f"    - {r.get('description') or r.get('expression')}")
            print("    Review them in the dashboard first; nothing was changed in this phase.")
            ok = False
        else:
            ok &= put_rules(zone, phase, rules, token)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
