#!/usr/bin/env python3
"""Show how the live Cloudflare rules differ from the ones in git.

Used by playbooks/tasks/cloudflare_phase.yml. Both lists come in as JSON, in the
environment: LIVE (Cloudflare's reply) and NEW (cloudflare/rules.yml). Prints a
unified diff, or nothing when they mean the same. Everything Cloudflare adds to
a rule by itself is left out.

Usage:
  LIVE='[...]' NEW='[...]' python3 scripts/cloudflare-rules-diff.py
"""

import difflib
import json
import os
import sys

# Set by Cloudflare, and different after every change.
SERVER_KEYS = ("id", "ref", "version", "last_updated")


def normal(rule):
    """The rule with Cloudflare's own keys dropped and its defaults filled in."""
    rule = {"enabled": True, **{k: v for k, v in rule.items() if k not in SERVER_KEYS}}
    if "ratelimit" in rule:
        limit = {"requests_to_origin": False, **rule["ratelimit"]}
        # A set: the order means nothing.
        limit["characteristics"] = sorted(limit.get("characteristics", []))
        rule["ratelimit"] = limit
    return rule


def lines(rules):
    # The order of the rules is kept: they run in it.
    return json.dumps([normal(r) for r in rules], indent=2, sort_keys=True, ensure_ascii=False).splitlines()


def main():
    live, new = (json.loads(os.environ[name]) for name in ("LIVE", "NEW"))
    # Enough context to show every rule whole, so the output is also a record of
    # what was live before an apply.
    for line in difflib.unified_diff(lines(live), lines(new), "live", "git", lineterm="", n=1000):
        print(line)


if __name__ == "__main__":
    sys.exit(main())
