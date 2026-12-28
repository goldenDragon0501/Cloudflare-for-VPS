#!/usr/bin/env python3
"""Put a domain on Cloudflare from a DNS records file, safely.

Steps:
  --check-live  compare every record in the file with public DNS today
                (run it BEFORE the switch: anything missing breaks after it)
  (default)     dry run: show what would be created in Cloudflare
  --apply       create the zone if needed, add missing records, set SSL to
                Full (strict), Always Use HTTPS and minimum TLS 1.2, then print
                the nameservers to set at the registrar

Existing Cloudflare records are never changed or deleted: differences are
reported for review. Records file: JSON list of
  {"type": "A", "name": "@", "content": "1.2.3.4", "proxied": true}
  {"type": "MX", "name": "@", "content": "mx.example.com", "priority": 10}
"name" is relative to the domain ("@" = the domain itself).

Environment: CF_API_TOKEN with Zone:Edit, DNS:Edit, Zone Settings:Edit.
Only the Python standard library is needed.
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.cloudflare.com/client/v4"
DOH = "https://dns.google/resolve"
SETTINGS = {"ssl": "strict", "always_use_https": "on", "min_tls_version": "1.2"}


def fqdn(name, domain):
    return domain if name in ("@", "", domain) else f"{name}.{domain}"


def norm(rtype, content):
    """Comparable form of a record value (case, trailing dot and TXT quotes ignored)."""
    c = content.strip()
    if rtype == "TXT":
        return c.replace('" "', "").strip('"')
    return c.rstrip(".").lower()


def call(method, path, token, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method, headers={
        "Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as err:
        try:
            return json.load(err)
        except ValueError:
            return {"success": False, "errors": [{"message": str(err)}]}


def errors(payload):
    return "; ".join(e.get("message", "") for e in payload.get("errors", [])) or "unknown error"


def check_live(records, domain):
    """Look every record up in public DNS and report mismatches."""
    bad = 0
    for r in records:
        name = fqdn(r["name"], domain)
        query = urllib.parse.urlencode({"name": name, "type": r["type"]})
        with urllib.request.urlopen(f"{DOH}?{query}", timeout=15) as resp:
            answers = json.load(resp).get("Answer", [])
        type_code = {"A": 1, "CNAME": 5, "MX": 15, "TXT": 16, "AAAA": 28}[r["type"]]
        values = set()
        for a in answers:
            if a["type"] != type_code:
                continue
            data = a["data"]
            if r["type"] == "MX":
                prio, _, host = data.partition(" ")
                values.add((int(prio), norm("MX", host)))
            else:
                values.add(norm(r["type"], data))
        want = norm(r["type"], r["content"])
        if r["type"] == "MX":
            want = (r.get("priority", 10), want)
        ok = want in values
        bad += not ok
        print(f"{'OK  ' if ok else 'DIFF'} {r['type']:5} {name:45} {r['content']}"
              + ("" if ok else f"   live: {sorted(values) or 'nothing'}"))
    print(f"\n{len(records) - bad} of {len(records)} records match public DNS.")
    return bad == 0


def find_zone(domain, token):
    res = call("GET", f"/zones?name={domain}", token)
    if not res.get("success"):
        sys.exit(f"Cannot list zones: {errors(res)}")
    return res["result"][0] if res["result"] else None


def create_zone(domain, token):
    accounts = call("GET", "/accounts", token)
    if not accounts.get("success") or not accounts["result"]:
        sys.exit(f"Cannot list accounts: {errors(accounts)}")
    if len(accounts["result"]) > 1:
        names = ", ".join(f"{a['name']} ({a['id']})" for a in accounts["result"])
        if not os.environ.get("CF_ACCOUNT_ID"):
            sys.exit(f"Several accounts available; set CF_ACCOUNT_ID to one of: {names}")
    account = os.environ.get("CF_ACCOUNT_ID") or accounts["result"][0]["id"]
    res = call("POST", "/zones", token, {"name": domain, "account": {"id": account}, "type": "full"})
    if not res.get("success"):
        sys.exit(f"Cannot create zone: {errors(res)}")
    print(f"Zone created in account {account}.")
    return res["result"]


def record_body(r, domain):
    body = {"type": r["type"], "name": fqdn(r["name"], domain), "content": r["content"],
            "ttl": r.get("ttl", 1)}
    if r["type"] in ("A", "AAAA", "CNAME"):
        body["proxied"] = bool(r.get("proxied", False))
    if r["type"] == "MX":
        body["priority"] = r.get("priority", 10)
    if r["type"] == "TXT" and not r["content"].startswith('"'):
        body["content"] = f'"{r["content"]}"'
    return body


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("domain")
    ap.add_argument("records", help="JSON records file")
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--check-live", action="store_true", help="compare the file with public DNS")
    mode.add_argument("--apply", action="store_true", help="make the changes in Cloudflare")
    args = ap.parse_args()

    domain = args.domain.lower().rstrip(".")
    with open(args.records, encoding="utf-8") as fh:
        records = json.load(fh)

    if args.check_live:
        return 0 if check_live(records, domain) else 1

    token = os.environ.get("CF_API_TOKEN") or sys.exit("Set CF_API_TOKEN.")
    zone = find_zone(domain, token)
    if not zone:
        if not args.apply:
            print(f"Zone {domain} does not exist yet; --apply would create it "
                  f"and add all {len(records)} records.")
            return 0
        zone = create_zone(domain, token)
    zid = zone["id"]

    res = call("GET", f"/zones/{zid}/dns_records?per_page=500", token)
    if not res.get("success"):
        sys.exit(f"Cannot list DNS records: {errors(res)}")
    existing = res["result"]
    have = {(e["type"], e["name"].lower(), norm(e["type"], e["content"])): e for e in existing}

    created = conflicts = 0
    for r in records:
        name = fqdn(r["name"], domain).lower()
        key = (r["type"], name, norm(r["type"], r["content"]))
        if key in have:
            e = have[key]
            proxied_ok = r["type"] not in ("A", "AAAA", "CNAME") or \
                e.get("proxied") == bool(r.get("proxied", False))
            print(f"{'OK  ' if proxied_ok else 'PROX'} {r['type']:5} {name:45} {r['content']}"
                  + ("" if proxied_ok else f"   proxied is {e.get('proxied')}, wanted {r.get('proxied', False)}"))
            conflicts += not proxied_ok
            continue
        clash = [e for e in existing if e["name"].lower() == name and
                 (e["type"] == r["type"] or "CNAME" in (e["type"], r["type"])) and
                 r["type"] not in ("MX", "TXT")]
        if clash:
            print(f"DIFF {r['type']:5} {name:45} {r['content']}   Cloudflare has: "
                  + ", ".join(f"{e['type']} {e['content']}" for e in clash))
            conflicts += 1
            continue
        if args.apply:
            out = call("POST", f"/zones/{zid}/dns_records", token, record_body(r, domain))
            status = "ADD " if out.get("success") else "FAIL"
            if not out.get("success"):
                conflicts += 1
            print(f"{status} {r['type']:5} {name:45} {r['content']}"
                  + ("" if out.get("success") else f"   {errors(out)}"))
            created += out.get("success", False)
        else:
            print(f"NEW  {r['type']:5} {name:45} {r['content']}")

    wanted = {(r["type"], fqdn(r["name"], domain).lower(), norm(r["type"], r["content"])) for r in records}
    for e in existing:
        if (e["type"], e["name"].lower(), norm(e["type"], e["content"])) not in wanted:
            print(f"EXTRA {e['type']:5} {e['name']:44} {e['content']}   (in Cloudflare, not in the file)")

    if args.apply:
        for setting, value in SETTINGS.items():
            out = call("PATCH", f"/zones/{zid}/settings/{setting}", token, {"value": value})
            print(f"setting {setting} = {value}: {'OK' if out.get('success') else errors(out)}")
        zone = call("GET", f"/zones/{zid}", token).get("result", zone)
        print(f"\n{created} record(s) added, {conflicts} to review.")
    print(f"Zone status: {zone.get('status')}")
    print("Nameservers to set at the registrar: " + ", ".join(zone.get("name_servers", [])))
    return 0 if conflicts == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
