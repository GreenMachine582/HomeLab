#!/usr/bin/env python3
"""Fail if a secret could reach git unencrypted, or encrypted the wrong way.

Checks every file git tracks (`git ls-files`), or the paths given:

  - Each *.sops.yaml / *.sops.yml is fully encrypted: a sops block with a mac,
    age recipients and no other key type, no option that leaves values in
    plaintext, and every value outside the sops block an ENC[AES256_GCM,...]
    string.
  - Each age recipient, in those files and in a .sops.yaml config, is
    post-quantum (age1pq1...). Classical X25519 (age1...), SSH and plugin
    recipients all fail.
  - No private keys: OpenSSH or PEM private key blocks, AGE-SECRET-KEY-...
    identities.
  - Every tracked vault.yml starts with $ANSIBLE_VAULT (Ansible Vault
    ciphertext). Only its first line is read.
  - No tracked overrides.yml or .vault_pass; they stay on the controller.

Used by .github/workflows/secrets-guard.yml and the pre-commit hook in
.pre-commit-config.yaml.

Usage:
  python3 scripts/secrets-guard.py            # every tracked file
  python3 scripts/secrets-guard.py FILE...    # just these
  python3 scripts/secrets-guard.py --self-test
"""

import re
import subprocess
import sys
from pathlib import PurePosixPath

# Files that would fail but are knowingly tracked. Maps a repo-relative path to
# the reason it is allowed; the guard skips every check for that path. Keep it
# empty unless there is no other way, and say why.
ALLOWLIST = {}

SOPS_CONFIG = ".sops.yaml"
ENC_VALUE = re.compile(r"^ENC\[AES256_GCM,data:.*,type:\w+\]$", re.DOTALL)
PQ_RECIPIENT = re.compile(r"^age1pq1[0-9a-z]+$")
# Key types other than age. Any of them adds a way to decrypt the file.
OTHER_KEY_TYPES = ("pgp", "kms", "gcp_kms", "azure_kv", "hc_vault", "shamir_threshold", "key_groups")
# Ways to leave part of a file in plaintext.
PLAINTEXT_OPTIONS = ("unencrypted_suffix", "unencrypted_regex", "unencrypted_comment_regex", "encrypted_suffix",
                     "encrypted_regex", "encrypted_comment_regex", "mac_only_encrypted")

# sops writes this into every file whose rule sets none of the options above. It
# only affects keys ending in _unencrypted, and check_sops_file still fails on
# any value that isn't encrypted, whatever its key.
SOPS_DEFAULT_SUFFIX = ("unencrypted_suffix", "_unencrypted")

AGE_IDENTITY = re.compile(r"AGE-SECRET-KEY-(PQ-)?1[0-9A-Z]{20,}")
PRIVATE_KEY_BLOCK = re.compile(r"-----BEGIN ([A-Z0-9]+ )*PRIVATE KEY-----")
VAULT_HEADER = b"$ANSIBLE_VAULT"
FORBIDDEN_NAMES = {
    "overrides.yml": "holds real IPs and the tailnet name; it lives only on the controller (copy overrides.yml.example)",
    ".vault_pass": "is the Ansible Vault password; it never goes in git",
}

errors = []


def error(path, msg):
    errors.append(msg)
    print(f"::error file={path}::{path}: {msg}")


def tracked_files():
    out = subprocess.run(["git", "ls-files", "-z"], check=True, capture_output=True).stdout
    return [p for p in out.decode().split("\0") if p]


def is_sops_file(path):
    name = PurePosixPath(path).name
    return name != SOPS_CONFIG and name.endswith((".sops.yaml", ".sops.yml"))


def check_recipient(path, recipient):
    if not PQ_RECIPIENT.match(recipient):
        error(path, f"age recipient {recipient} is not post-quantum (age1pq1...); "
                    "one classical recipient weakens the whole file")


def leaves(node, where):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from leaves(value, f"{where}.{key}")
    elif isinstance(node, list):
        for i, value in enumerate(node):
            yield from leaves(value, f"{where}[{i}]")
    else:
        yield where, node


def check_sops_file(path, docs):
    if not docs:
        error(path, "empty; a *.sops.yaml must hold encrypted values")
    for doc in docs:
        meta = doc.get("sops")
        if not isinstance(meta, dict):
            error(path, "no sops metadata: this file is not encrypted")
            continue
        for key in ("mac", "version", "lastmodified"):
            if not meta.get(key):
                error(path, f"sops metadata has no {key}")
        if meta.get("mac") and not ENC_VALUE.match(str(meta["mac"])):
            error(path, "sops mac is not encrypted")
        for key in PLAINTEXT_OPTIONS:
            if key in meta and (key, meta[key]) != SOPS_DEFAULT_SUFFIX:
                error(path, f"sops metadata sets {key}, which can leave values in plaintext")
        for key in OTHER_KEY_TYPES:
            if meta.get(key):
                error(path, f"sops metadata has {key}: only age recipients are allowed")
        stanzas = meta.get("age") or []
        if not stanzas:
            error(path, "sops metadata has no age recipients")
        for stanza in stanzas:
            recipient = (stanza or {}).get("recipient", "")
            check_recipient(path, recipient)
            if "BEGIN AGE ENCRYPTED FILE" not in str((stanza or {}).get("enc", "")):
                error(path, f"age stanza for {recipient} has no encrypted data key")

        body = {k: v for k, v in doc.items() if k != "sops"}
        if not body:
            error(path, "nothing to encrypt outside the sops block")
        for where, value in leaves(body, "$"):
            if not isinstance(value, str) or not ENC_VALUE.match(value):
                error(path, f"{where} is not encrypted")


def check_sops_config(path, docs):
    for doc in docs:
        for i, rule in enumerate(doc.get("creation_rules") or []):
            for key in OTHER_KEY_TYPES + PLAINTEXT_OPTIONS:
                if key in rule:
                    error(path, f"creation_rules[{i}] sets {key}: only age recipients are allowed, "
                                "and every value must be encrypted")
            recipients = [r.strip() for r in str(rule.get("age") or "").replace("\n", ",").split(",") if r.strip()]
            if not recipients:
                error(path, f"creation_rules[{i}] has no age recipients")
            for recipient in recipients:
                check_recipient(path, recipient)


def load_yaml(path, text):
    import yaml  # PyYAML; only needed for SOPS files

    class Loader(yaml.SafeLoader):
        """SafeLoader that reads unknown tags as plain values."""

    def untagged(loader, _suffix, node):
        if isinstance(node, yaml.MappingNode):
            return loader.construct_mapping(node)
        if isinstance(node, yaml.SequenceNode):
            return loader.construct_sequence(node)
        return loader.construct_scalar(node)

    Loader.add_multi_constructor("!", untagged)
    try:
        return [d for d in yaml.load_all(text, Loader=Loader) if isinstance(d, dict)]  # noqa: S506 - SafeLoader
    except yaml.YAMLError as exc:
        error(path, f"not valid YAML: {exc}")
        return None


def check_vault(path):
    try:
        with open(path, "rb") as f:
            first = f.readline()
    except FileNotFoundError:
        return
    if not first.startswith(VAULT_HEADER):
        error(path, "vault.yml must be Ansible Vault ciphertext (first line starts with $ANSIBLE_VAULT); "
                    "this file is not encrypted")


def check(path, repo_path=None):
    repo_path = repo_path or path
    name = PurePosixPath(path).name
    if repo_path in ALLOWLIST:
        print(f"allowlisted: {repo_path} ({ALLOWLIST[repo_path]})")
        return
    if name in FORBIDDEN_NAMES:
        error(path, f"{name} {FORBIDDEN_NAMES[name]}")
    if name == "vault.yml":
        check_vault(path)
        return  # never read past the first line
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except (FileNotFoundError, IsADirectoryError):
        return  # deleted in the working tree, or a submodule
    text = raw.decode("utf-8", errors="replace")
    if AGE_IDENTITY.search(text):
        error(path, "contains an age private key (AGE-SECRET-KEY-...)")
    if PRIVATE_KEY_BLOCK.search(text):
        error(path, "contains a private key block (OpenSSH or PEM)")

    if not path.endswith((".yaml", ".yml")):
        return
    if name == SOPS_CONFIG:
        docs = load_yaml(path, text)
        if docs is not None:
            check_sops_config(path, docs)
    elif is_sops_file(path):
        docs = load_yaml(path, text)
        if docs is not None:
            check_sops_file(path, docs)


def run(paths):
    sops_files = 0
    for path in paths:
        path = path.replace("\\", "/")
        sops_files += is_sops_file(path)
        check(path)
    return sops_files


def self_test():
    import contextlib
    import io
    import os
    import tempfile

    pem = "-----BEGIN " + "OPENSSH PRIVATE KEY-----\nabc\n"
    age_id = "AGE-SECRET-" + "KEY-1" + "QQQQQQQQQQQQQQQQQQQQQQQQ"
    enc = "ENC[AES256_GCM,data:abc,iv:x,tag:y,type:str]"
    sops_tail = ("sops:\n  age:\n    - recipient: {rcpt}\n      enc: |\n        -----BEGIN AGE ENCRYPTED FILE-----\n"
                 "        abc\n        -----END AGE ENCRYPTED FILE-----\n  lastmodified: '2026-01-01T00:00:00Z'\n"
                 f"  mac: {enc}\n  version: 3.9.0\n")
    pq = "age1pq1" + "q" * 20
    good_sops = f"token: {enc}\n" + sops_tail.format(rcpt=pq)
    cases = [  # (relative path, content, should_pass)
        ("ok/vault.yml", "$ANSIBLE_VAULT;1.1;AES256\n6162\n", True),
        ("bad/vault.yml", "token: plaintext\n", False),
        ("a/overrides.yml", "ip: 1\n", False),
        ("a/overrides.yml.example", "ip: EDIT\n", True),
        (".vault_pass", "x\n", False),
        ("key.txt", pem, False),
        ("age.txt", age_id + "\n", False),
        ("doc.md", "mentions AGE-SECRET-KEY- only in prose\n", True),
        ("good.sops.yaml", good_sops, True),
        ("plain.sops.yaml", "token: hunter2\n", False),
        ("partial.sops.yaml", good_sops + f"other: hunter2\n", False),
        ("classic.sops.yaml", f"token: {enc}\n" + sops_tail.format(rcpt="age1" + "q" * 58), False),
        ("regex.sops.yaml", good_sops + "  encrypted_regex: ^data$\n", False),
        ("default.sops.yaml", good_sops + "  unencrypted_suffix: _unencrypted\n", True),
        ("suffix.sops.yaml", good_sops + "  unencrypted_suffix: _plain\n", False),
        ("leak.sops.yaml", "a_unencrypted: hunter2\n" + good_sops + "  unencrypted_suffix: _unencrypted\n", False),
        (".sops.yaml", f"creation_rules:\n  - age: {pq}\n", True),
        ("sub/.sops.yaml", "creation_rules:\n  - age: age1" + "q" * 58 + "\n", False),
    ]
    failures = 0
    with tempfile.TemporaryDirectory() as tmp:
        for rel, content, should_pass in cases:
            path = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(content)
            before = len(errors)
            with contextlib.redirect_stdout(io.StringIO()):
                check(path.replace("\\", "/"))
            passed = len(errors) == before
            if passed != should_pass:
                failures += 1
                print(f"SELF-TEST FAIL: {rel}: expected {'pass' if should_pass else 'fail'}")
        # Allowlist skips every check for its path.
        path = os.path.join(tmp, "allowed", "vault.yml").replace("\\", "/")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write("token: plaintext\n")
        before = len(errors)
        ALLOWLIST["allowed/vault.yml"] = "self-test"
        with contextlib.redirect_stdout(io.StringIO()):
            check(path, "allowed/vault.yml")
        del ALLOWLIST["allowed/vault.yml"]
        if len(errors) != before:
            failures += 1
            print("SELF-TEST FAIL: allowlist did not skip the file")
    errors.clear()
    print(f"secrets-guard self-test: {'FAILED, ' + str(failures) + ' case(s)' if failures else 'ok'}")
    return 1 if failures else 0


def main():
    args = sys.argv[1:]
    if args == ["--self-test"]:
        return self_test()
    paths = args or tracked_files()
    sops_files = run(paths)
    if errors:
        print(f"secrets-guard: {len(errors)} problem(s)")
        return 1
    print(f"secrets-guard: ok, {len(paths)} files, {sops_files} SOPS files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
