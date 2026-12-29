#!/usr/bin/env python3
"""The running kube-apiserver, as JSON. Run on the control plane.

Usage: apiserver_state.py <encryption config file>

  running  a kube-apiserver process exists
  flag     it was started with --encryption-provider-config=<file>
  fresh    it started after <file> was last written, so it has read it
  ready    /readyz passes (kubectl, so KUBECONFIG must be set)

The old process keeps answering /readyz for a few seconds after a change, so
ready alone says nothing about the new settings.
"""

import json
import os
import subprocess
import sys
import time


def find():
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/cmdline", "rb") as f:
                argv = f.read().split(b"\0")
            if os.path.basename(argv[0]) != b"kube-apiserver":
                continue
            with open(f"/proc/{pid}/stat") as f:
                # Field 22, start time in ticks since boot; the name before ")" may hold spaces.
                ticks = int(f.read().rsplit(")", 1)[1].split()[19])
        except (OSError, IndexError):
            continue
        return argv, ticks / os.sysconf("SC_CLK_TCK")
    return None, None


def main():
    config = sys.argv[1]
    state = {"running": False, "flag": False, "fresh": False, "ready": False}
    argv, started = find()
    if argv is not None:
        state["running"] = True
        state["flag"] = f"--encryption-provider-config={config}".encode() in argv
        if os.path.exists(config):
            with open("/proc/uptime") as f:
                age = float(f.read().split()[0]) - started
            state["fresh"] = age < time.time() - os.stat(config).st_mtime
        ready = subprocess.run(["kubectl", "--request-timeout=5s", "get", "--raw", "/readyz"], capture_output=True)
        state["ready"] = ready.returncode == 0
    print(json.dumps(state))


if __name__ == "__main__":
    main()
