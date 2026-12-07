#!/usr/bin/env python3
import json
import os
import re
import sys
import urllib.request
from datetime import datetime, timedelta, timezone

SOFA_URL = os.environ.get("SOFA_URL", "https://sofafeed.macadmins.io/v1/macos_data_feed.json")
POLICY_NAME = os.environ.get("POLICY_NAME", "macOS - Operating system up to date")
GRACE_DAYS = int(os.environ.get("GRACE_DAYS", "14"))
SUPPORTED_MAJORS = int(os.environ.get("SUPPORTED_MAJORS", "3"))
DRY_RUN = os.environ.get("DRY_RUN") == "1"
POLICY_FILE = os.environ.get("POLICY_FILE")    # if set, rewrite the query in this policies YAML
SKIP_FLEET = os.environ.get("SKIP_FLEET") == "1"  # only update POLICY_FILE, don't call the Fleet API

VERSION_RE = re.compile(r"^(\d+)(?:\.(\d+))?(?:\.(\d+))?$")


def norm(name):
    """Case/punctuation-insensitive name: 'MACOS : Operating System Up To Date' == 'macOS - Operating system up to date'."""
    return re.sub(r"[^a-z0-9]", "", name.lower())


def parse_version(v):
    """'15.7.2' -> (15, 7, 2). Returns None for RSR builds like '13.4.1 (a)'."""
    m = VERSION_RE.match((v or "").strip())
    if not m:
        return None
    return tuple(int(x or 0) for x in m.groups())


def parse_date(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00"))
    except Exception:
        return None


def load_feed():
    if os.environ.get("SOFA_FILE"):
        with open(os.environ["SOFA_FILE"]) as f:
            return json.load(f)
    req = urllib.request.Request(SOFA_URL, headers={"User-Agent": "rubico-fleet-policy-bot/1.0"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def baselines(feed):
    """Return {major: (major, minor, patch)} — the required minimum per major."""
    cutoff = datetime.now(timezone.utc) - timedelta(days=GRACE_DAYS)
    result = {}
    for osv in feed.get("OSVersions", []):
        candidates = []
        for rel in osv.get("SecurityReleases", []):
            ver = parse_version(rel.get("ProductVersion"))
            date = parse_date(rel.get("ReleaseDate", ""))
            if ver and date and date <= cutoff:
                candidates.append(ver)
        if not candidates:  # nothing older than the grace period -> fall back to Latest
            ver = parse_version(osv.get("Latest", {}).get("ProductVersion"))
            if ver:
                candidates.append(ver)
        if candidates:
            best = max(candidates)
            result[best[0]] = best

    majors = sorted(result, reverse=True)[:SUPPORTED_MAJORS]
    return {m: result[m] for m in majors}


def build_sql(base):
    # Encode version as one integer: 15.7.2 -> 15007002 (safe: minor/patch < 1000)
    cases = "\n".join(
        f"    WHEN {maj} THEN {maj * 1000000 + mi * 1000 + pa}  -- {maj}.{mi}.{pa}"
        for maj, (_, mi, pa) in sorted(base.items(), reverse=True)
    )
    return (
        "SELECT 1 FROM os_version\n"
        "WHERE (major * 1000000 + minor * 1000 + patch) >=\n"
        "  CASE major\n"
        f"{cases}\n"
        "    ELSE 999999999  -- unsupported major -> fail\n"
        "  END;"
    )


def fleet(method, path, body=None):
    url = os.environ["FLEET_URL"].rstrip("/") + path
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method, headers={
        "Authorization": f"Bearer {os.environ['FLEET_API_TOKEN']}",
        "Content-Type": "application/json",
    })
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def update_policy_file(path, sql):
    """Replace the `query: |` block of POLICY_NAME in a fleet policies YAML, preserving the rest of the file.
    Returns True if the file changed."""
    with open(path) as f:
        lines = f.read().split("\n")

    start = next((i for i, l in enumerate(lines)
                  if re.match(r"^\s*-\s*name:\s*", l)
                  and norm(l.split("name:", 1)[1].strip().strip("'\"")) == norm(POLICY_NAME)), None)
    if start is None:
        sys.exit(f"ERROR: policy '{POLICY_NAME}' not found in {path}")

    # find `query: |` inside this policy item (stop at the next list item)
    q = None
    for i in range(start + 1, len(lines)):
        if re.match(r"^\s*-\s*name:", lines[i]):
            break
        if re.match(r"^\s*query:\s*\|", lines[i]):
            q = i
            break
    if q is None:
        sys.exit(f"ERROR: no 'query: |' block for '{POLICY_NAME}' in {path}")

    key_indent = len(lines[q]) - len(lines[q].lstrip())
    end = q + 1
    while end < len(lines) and (lines[end].strip() == "" or
                                len(lines[end]) - len(lines[end].lstrip()) > key_indent):
        end += 1
    while end > q + 1 and lines[end - 1].strip() == "":  # keep blank separator lines
        end -= 1

    body_indent = " " * (key_indent + 2)
    new_block = [body_indent + l if l else l for l in sql.split("\n")]
    if lines[q + 1:end] == new_block:
        print(f"No change — {path} already up to date.")
        return False

    lines[q + 1:end] = new_block
    with open(path, "w") as f:
        f.write("\n".join(lines))
    print(f"Updated query for '{POLICY_NAME}' in {path}")
    return True


def main():
    base = baselines(load_feed())
    if not base:
        sys.exit("ERROR: no versions parsed from SOFA feed — refusing to touch the policy")

    sql = build_sql(base)
    print("Required minimum per major:",
          ", ".join(".".join(map(str, v)) for v in base.values()))
    print(sql)

    if DRY_RUN:
        return

    if POLICY_FILE:
        update_policy_file(POLICY_FILE, sql)
    if SKIP_FLEET:
        return

    policies = fleet("GET", "/api/v1/fleet/global/policies").get("policies", [])
    match = [p for p in policies if norm(p["name"]) == norm(POLICY_NAME)]
    if not match:
        sys.exit(f"ERROR: global policy '{POLICY_NAME}' not found on {os.environ['FLEET_URL']}")
    policy = match[0]

    if policy["query"].strip() == sql.strip():
        print(f"No change — policy #{policy['id']} already up to date.")
        return

    fleet("PATCH", f"/api/v1/fleet/global/policies/{policy['id']}", {"query": sql})
    print(f"Updated policy #{policy['id']} '{policy['name']}' on {os.environ['FLEET_URL']}")


if __name__ == "__main__":
    main()