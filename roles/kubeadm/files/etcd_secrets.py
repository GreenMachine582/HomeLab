#!/usr/bin/env python3
"""How the Secrets in an etcd are stored, as JSON. Never prints a value.

Reads etcd directly, so it shows what is on disk, not what the API server
returns. Run on the control plane by tasks/encryption_check.yml: any argument
other than --want goes to etcdctl (endpoint and certificates).

  total        number of Secrets
  by_key       {key name: how many Secrets are stored with it}
  unencrypted  namespace/name of each Secret stored in plain form
  pending      namespace/name of each Secret not stored with the --want key
"""

import base64
import json
import subprocess
import sys

PREFIX = "/registry/secrets/"


def main():
    args = sys.argv[1:]
    want = None
    if "--want" in args:
        at = args.index("--want")
        want = args[at + 1]
        del args[at:at + 2]
    cmd = ["etcdctl", *args, "--command-timeout=60s", "get", PREFIX, "--prefix", "--write-out=json"]
    run = subprocess.run(cmd, capture_output=True)
    if run.returncode != 0:
        sys.exit("etcdctl failed: " + run.stderr.decode(errors="replace").strip()[-500:])

    total, by_key, unencrypted, pending = 0, {}, [], []
    for kv in json.loads(run.stdout).get("kvs", []):
        total += 1
        name = base64.b64decode(kv["key"]).decode()[len(PREFIX):]
        value = base64.b64decode(kv.get("value", ""))
        key = None
        if value.startswith(b"k8s:enc:"):
            # k8s:enc:<provider>:v1:<key name>:<ciphertext>
            parts = value.split(b":", 5)
            provider = parts[2].decode(errors="replace")
            key = parts[4].decode(errors="replace") if provider == "secretbox" else "other:" + provider
            by_key[key] = by_key.get(key, 0) + 1
        else:
            unencrypted.append(name)
        if want is not None and key != want:
            pending.append(name)

    print(json.dumps({"total": total, "by_key": by_key, "unencrypted": unencrypted, "pending": pending}))


if __name__ == "__main__":
    main()
