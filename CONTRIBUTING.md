# 🤝 Contributing

How changes get into HomeLab. The same rules apply in
[homelab-cluster](https://github.com/GreenMachine582/homelab-cluster/blob/main/CONTRIBUTING.md).
Who can do what, and who grants and removes access:
[🪪 Access](https://github.com/GreenMachine582/homelab-cluster/blob/main/docs/ACCESS.md).

**Quick links:** [🔀 Flow](#-flow) · [🔀 Branches](#-branches) · [📬 Pull requests](#-pull-requests) ·
[🚢 Releasing](#-releasing) · [💻 Where to work](#-where-to-work) · [✍️ Commit messages](#️-commit-messages) ·
[⚙️ Ansible changes](#️-ansible-changes) · [👥 Onboarding a co-developer](#-onboarding-a-co-developer)

---

## 🔀 Flow

```
branch ──► commits (signed) ──► PR to main ──► checks pass ──► merge ──► git pull in WSL ──► run the playbook
```

- 🌿 `main` is the only long-lived branch: the default branch and the base of every PR. Releases are
  release-please PRs on `main`, merged whenever you want one ([🚢 Releasing](#-releasing)). The repo-kit sections below hold the branch, PR and release rules;
  `.repo-kit.toml` configures them, and `rk github` applies the rulesets.
- 🐧 The WSL clone stays on `main`, so a playbook runs as merged. Releases have no fixed cadence: merge the
  release PR when you want a tagged changelog entry.
- 🎯 One change per PR. A playbook change and the docs that describe it go in the same PR.

---

<!-- >>> repo-kit: branches -->
## 🔀 Branches

```
feat/x ──commits──► draft PR to main ──► ready ──► checks pass ──► merge commit ──► main
```

- **`main`** is the one long-lived branch: the default branch and the base for every PR. It is protected:
  no direct push, no force-push, no deletion, and every required check must pass.
- Every change goes through a PR, merged with a **merge commit**.
- Branches are named `<type>/<short-description>` (`feat/folder-picker`, `docs/adoption`), using the commit types
  below. Each holds one topic and lives until its PR merges.
- One branch is one worktree: `rk wt start <branch>` creates both and sets the worktree up. When the PR has merged,
  `rk wt done <branch>` removes them.
<!-- <<< repo-kit: branches -->

<!-- >>> repo-kit: pull-requests -->
## 📬 Pull requests

- A PR is one topic, made of related commits. Code and the docs that describe it go in the same PR.
- Open it as a **draft**, and mark it ready when it's done. Only ready PRs are kept current by the PR bot, which
  merges the base in when it moves. Add the `wip` label to a ready PR under rework.
- Update an open PR by adding commits, or by merging its base in with `rk wt sync`. Never rebase or force-push:
  others may have the branch, or have chained a PR on it.

### Commits

PRs are merged with a merge commit, so every commit lands on `main` as written and release-please reads each one.
**Every commit** must be a [Conventional Commit](https://www.conventionalcommits.org), with a first line of at most
100 characters and a body that explains why. Merge commits are skipped by the `commits` check. `rk install --hooks` runs the same check on each
commit, before it's made.

| Type | For | In the changelog |
|---|---|---|
| `feat` | New behaviour | Yes (minor bump) |
| `fix` | Something that was broken | Yes (patch) |
| `perf` | Faster or lighter, same behaviour | Yes (patch) |
| `build` | Tooling and dependencies | Yes (patch) |
| `docs` | Documentation only | No |
| `refactor` | Restructuring with the same behaviour | No |
| `test` | Tests only | No |
| `ci` | GitHub Actions workflows | No |
| `chore` | Housekeeping that changes no behaviour | No |
| `style` | Formatting only | No |
| `revert` | Undoing an earlier commit | Yes |

A breaking change is `feat!:` (or any type with `!`), plus a `BREAKING CHANGE:` footer in that commit's body
explaining what to change.

### PR titles

PR titles are **not** Conventional Commits: write a plain sentence, such as `Add the folder picker`. The merge commit carries the title, and release-please reads a conventional line there as one more change, so a `feat: …` title would list that change twice. GitHub suggests a one-commit PR's subject as its title, so rewrite it. Release PRs (`release: …`, `chore(main): release …`) are allowed.
<!-- <<< repo-kit: pull-requests -->

<!-- >>> repo-kit: chained-prs -->
## 🔗 Several PRs at once

Small PRs are reviewed faster and conflict less. When one piece of work builds on another, chain them instead of
opening one big PR:

1. `feat/a` → a PR into `main`.
2. `rk wt start feat/b --from feat/a` → a PR with **base `feat/a`**. Its diff shows only B's commits, and the checks
   run on it as usual.
3. Merge A. GitHub deletes `feat/a` and retargets B's PR to `main` by itself. B already holds A's commits
   (merge commits keep them), so nothing conflicts and nothing needs rebasing.
4. Merge B, and so on down the chain.

Merge the chain in order, starting from the PR nearest `main`: merging B first would land A's commits with
it. To pick up a fix made in A after B was branched, merge `feat/a` into `feat/b`.
<!-- <<< repo-kit: chained-prs -->

<!-- >>> repo-kit: releasing -->
## 🚢 Releasing

Release whenever `main` is worth shipping. There's no fixed cadence, and no release branch.

1. release-please keeps **`chore(main): release X.Y.Z`** open on `main`, with the version
   bump and the new `CHANGELOG.md` section worked out from the commits merged since the last tag. It's opened by the
   `gth-release-bot` GitHub App, so the checks run on it.
2. Review the notes and merge it. That merge is the release approval: it tags `vX.Y.Z` and publishes the GitHub
   Release with the same notes. Merging a feature PR never releases anything by itself.

Never bump a version or edit a released `CHANGELOG.md` section by hand, and never move a `v*` tag: consumers pin
exact tags.
<!-- <<< repo-kit: releasing -->

---

## 💻 Where to work

| Clone                         | Used for |
|-------------------------------|----------|
| 🪟 Windows (OneDrive) `HomeLab/` | Editing, committing (signed) and pushing |
| 🌳 Windows `~/dev/wt/GreenMachine582-HomeLab/…` | One worktree per branch, from `rk wt start <type>/<desc>` (Claude sessions) |
| 🐧 WSL `~/homelab`               | Running Ansible. It holds `vault.yml`, `.vault_pass`, `overrides.yml` and the SSH keys |

> [!IMPORTANT]
> **Commit and push from Windows.** Windows git signs commits with an SSH key. WSL git has no signing key, so its
> commits are rejected on `main`. After a merge, `git switch main && git pull` in WSL and run from there.
>
> `git log --show-signature` reports "No signature" because no allowed-signers file is set. Check a commit with
> `git cat-file -p <sha> | grep "BEGIN SSH SIGNATURE"` instead.

> [!TIP]
> Don't `git stash -u` in the OneDrive clone: OneDrive can block git from removing untracked folders, which leaves
> the stash half-applied. Carry local changes with `git switch -c`, or commit them first.

---

## ✍️ Commit messages

[Conventional Commits](https://www.conventionalcommits.org):

```
type(scope): subject

Why the change was needed: what was broken or missing, and anything a reviewer
wouldn't guess from the diff.

Co-Authored-By: …            (optional trailers)
```

- **scope** (optional): lowercase, naming what the change is about: the role, playbook or area, such as `k8s`,
  `cilium`, `flux`, `cluster_status`, `k8s_prereqs` or `etcd_backup`.
- **subject**: imperative or descriptive, no trailing period. The whole first line is at most **100 characters**.
- **`!`** after the type or scope marks a breaking change, for example a variable that must now be set in
  `overrides.yml`: `feat(k8s)!: require k8s_api_client_ip`.
- **The PR title doesn't.** It's plain English, such as `Add the secrets guard`. PRs merge with a merge commit
  whose body is the title, and a conventional title would list the change twice in the changelog.

<details>
<summary><b>Types</b></summary>

| type       | for                                                  |
|------------|------------------------------------------------------|
| `feat`     | new behaviour: a role, playbook, task or option      |
| `fix`      | something that was broken                            |
| `docs`     | documentation only                                   |
| `chore`    | housekeeping that changes no behaviour (renames, version pins) |
| `refactor` | restructuring with the same behaviour                |
| `test`     | rehearsals and checks (restore tests, smoke tests)   |
| `ci`       | GitHub Actions workflows                             |
| `build`    | tooling and dependencies (`requirements.yml`, the controller toolchain) |
| `perf`     | faster or lighter, same behaviour                    |
| `revert`   | undoing an earlier commit                            |

</details>

<details>
<summary><b>Examples from this repo</b></summary>

```
feat(k8s): etcd snapshots, fetch home, restore rehearsal (M2 part B)
fix(k8s_prereqs): keep k8s-api in the cloud-init hosts template
feat(controller): pinned cloudflared CLI for the M4 tunnel
fix(cluster_status): tell "site route off" from a broken Gateway
```

</details>

<details>
<summary><b>The <code>commit-style</code> check</b></summary>

`.github/workflows/commit-style.yml` runs on every PR. Its `commit-style` job checks each
non-merge commit in the PR, and is a required status check on `main` (`[checks].required` in
`.repo-kit.toml`), next to repo-kit's `pr-checks / commits` and `pr-checks / pr-title`. GitHub's own `Merge pull request …` / `Merge branch …`
commits and `git revert`'s `Revert "…"` are exempt. Commits from before the check aren't re-checked.

To fix a bad message, do it **before pushing**: `git commit --amend` for the last commit. Once a commit is pushed,
don't rewrite it. Instead, cherry-pick the changes onto a new branch with fixed messages, open a new PR, and close
the old one.

</details>

---

## ⚙️ Ansible changes

- [ ] 🎨 Follow the surrounding style: task names `"Area | What it does"`, comments that say why, `changed_when` on
  read-only commands.
- [ ] 🧪 Diagnostics and checks go into playbooks (`cluster_status.yml`), not one-off command lists in docs.
- [ ] 📝 Say in the PR what a changing playbook will do to the nodes and what you checked (the diff, the CI results,
  and any `--check` run from merged `main`). Read-only playbooks (`cluster_status.yml`) are safe any time.
- [ ] 📌 Versions are pinned in `group_vars/k8s.yml`, with checksums where the download has them. A version Renovate
  should track gets a `# renovate: datasource=… depName=…` comment on the line above (`.github/renovate.json5`).
  A held version also gets a `packageRules` entry with an `allowedVersions` cap, `dependencyDashboardApproval: true`
  and a description saying why. The cap is the hold: approving an update in the dashboard or the Mend portal can't
  move past it, only a PR that lifts it.
- [ ] 🔐 Never commit `vault.yml`, `.vault_pass`, `overrides.yml`, keys or tokens. They're gitignored. Keep it that
  way.

> [!WARNING]
> A free-form `shell:`/`command:` block can't contain an apostrophe, even in a comment. Ansible's argument splitter
> reads it as an unclosed quote and refuses the whole play.

---

## 👥 Onboarding a co-developer

The full steps, for both repos, are in
[homelab-cluster › Onboarding a co-developer](https://github.com/GreenMachine582/homelab-cluster/blob/main/CONTRIBUTING.md#-onboarding-a-co-developer):
the repo settings to have before the first invite, inviting, and their setup. Roles, and removing access, are in
[🪪 Access](https://github.com/GreenMachine582/homelab-cluster/blob/main/docs/ACCESS.md). In HomeLab:

- 🔑 **Rulesets:** the review on `main` is set through `.repo-kit.toml` and `rk github apply`, never only in the GitHub
  UI, which repo-kit would undo.
- 🌳 **Their setup:** SSH commit signing, `pre-commit install` (`.pre-commit-config.yaml`), then `rk install --hooks`
  and one `rk wt start <type>/<desc>` per change.
- 📝 **PR titles** are plain sentences, not Conventional Commits ([PR titles](#pr-titles)). Commits stay conventional.
- 🐧 **No controller access:** the WSL clone, `vault.yml`, `.vault_pass`, `overrides.yml`, the SSH keys and the CA
  stay with you. They don't run playbooks against the nodes. You do, after review.
- 🧪 **Playbook PRs:** they fill in the [⚙️ Ansible changes](#️-ansible-changes) checklist as far as they can without
  the nodes. You review the diff and the CI results, not by running the branch. The controller holds the keys, so it
  runs only merged `main`, and even `--check` executes the branch's code. After merging, `git pull` on the controller,
  run `--check`, then the real run, and say so in the PR.
