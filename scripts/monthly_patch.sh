#!/usr/bin/env bash
# scripts/monthly_patch.sh
#
# The monthly node patching (docs/K8S_PATCHING.md) as one command, run from
# WSL in the ~/homelab clone. It runs the runbook's steps in order, reads each
# step's output, and stops only for something a person has to look at, with
# the lines that matter rather than the whole log.
#
#   scripts/monthly_patch.sh                         # full run, one prompt before patching
#   scripts/monthly_patch.sh --report                # pending updates only; changes nothing
#   scripts/monthly_patch.sh --yes                   # no prompt (still stops on errors)
#   scripts/monthly_patch.sh -- -e patch_nodes=rpi-01  # args after -- go to patch_nodes.yml
#
# Stages: 0 pre-checks, 1 report (patch_nodes.yml --tags report), 2 patch
# (patch_nodes.yml), 3 health (cluster_status.yml), 4 Flux and pods, 5 record
# the month as done, 6 summary.
# It adds -e patch_held=true by itself when the report shows a containerd.io
# update. Kubernetes (kube*) updates are only reported: they go through
# k8s_upgrade.yml, never patching.
#
# Every stage's full output is kept in ~/homelab-patch-logs/<date-time>/.
# Exit status: 0 clean, 1 finished with warnings, 2 stopped on an error.
#
# A full run that finishes (clean or with warnings) records the month as done
# in the patch-status ConfigMap (flux-system, done=YYYY-MM), which stops
# homelab-cluster's daily patch-reminder until next month. It doesn't when a
# Kubernetes patch is still pending (k8s_upgrade.yml), with --no-status, or
# when args after -- limit the run. --mark-done records it on its own.
#
# Options:
#   --report    stages 0-1 only
#   --yes, -y   don't ask before patching
#   --no-pull   skip the git checks and pull (testing a branch)
#   --no-status skip cluster_status.yml (it runs the Cilium connectivity test, ~5 min)
#   --mark-done only record this month as done (a round finished by other means)

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INVENTORY="inventories/k8s.yml"
LOG_DIR="${PATCH_LOG_DIR:-$HOME/homelab-patch-logs}/$(date +%Y-%m-%d_%H%M)"

REPORT_ONLY=false
ASSUME_YES=false
DO_PULL=true
DO_STATUS=true
MARK_ONLY=false
EXTRA_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --report) REPORT_ONLY=true ;;
    --yes | -y) ASSUME_YES=true ;;
    --no-pull) DO_PULL=false ;;
    --no-status) DO_STATUS=false ;;
    --mark-done) MARK_ONLY=true ;;
    --) shift; EXTRA_ARGS=("$@"); break ;;
    -h | --help) sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done

# ---------------------------------------------------------------- output

if [[ -t 1 ]]; then
  C_OK=$'\e[32m' C_WARN=$'\e[33m' C_ERR=$'\e[31m' C_BOLD=$'\e[1m' C_DIM=$'\e[2m' C_OFF=$'\e[0m'
else
  C_OK='' C_WARN='' C_ERR='' C_BOLD='' C_DIM='' C_OFF=''
fi

WARNINGS=()
STAGE_RESULTS=()

stage() { printf '\n%s== %s ==%s\n' "$C_BOLD" "$1" "$C_OFF"; }
ok()    { printf '%s✅ %s%s\n' "$C_OK" "$1" "$C_OFF"; }
info()  { printf '   %s\n' "$1"; }
warn()  { printf '%s⚠️  %s%s\n' "$C_WARN" "$1" "$C_OFF"; WARNINGS+=("$1"); }
indent() { sed 's/^/   /'; }

# die <stage label> <message>: stop with context, print the summary, exit 2.
die() {
  printf '%s❌ %s%s\n' "$C_ERR" "$2" "$C_OFF"
  STAGE_RESULTS+=("❌ $1")
  summary
  exit 2
}

# ---------------------------------------------------------------- helpers

# run_playbook <log name> <playbook> [args...]: runs it from the repo root,
# shows only task headers and ok/changed/fatal lines live, keeps the full
# output in the log. Returns ansible-playbook's exit status.
run_playbook() {
  local log="$LOG_DIR/$1.log"
  shift
  info "${C_DIM}ansible-playbook -i $INVENTORY $* (log: $log)${C_OFF}"
  local rc=0
  (cd "$REPO" && ANSIBLE_FORCE_COLOR=0 ANSIBLE_NOCOLOR=1 \
    ansible-playbook -i "$INVENTORY" "$@") >"$log" 2>&1 &
  local pid=$!
  # Progress: the play/task names as they go by, so a long reboot wait
  # doesn't look like a hang.
  tail -n +1 -F "$log" 2>/dev/null --pid="$pid" \
    | grep --line-buffered -E '^(PLAY \[|TASK \[)' \
    | sed -u -E "s/ \*+$//; s/^/   ${C_DIM}/; s/$/${C_OFF}/" || true
  wait "$pid" || rc=$?
  return "$rc"
}

# extract_failures <log>: each fatal/failed/ERROR block with the task it came
# from, up to 25 lines, minus failures Ansible ignored (failed_when: false,
# ignore_errors) which it marks with "...ignoring".
extract_failures() {
  awk '
    function flush() { if (n && !ignored) { print "-- " task; for (i = 1; i <= n; i++) print buf[i]; print "" } n = 0; ignored = 0; capture = 0 }
    /^TASK \[/ { flush(); task = $0; sub(/ \*+$/, "", task); next }
    /^(PLAY|RUNNING HANDLER) / { flush(); next }
    /^(fatal|failed): \[/ || /^ERROR!/ || /^\[ERROR\]/ { flush(); capture = 1 }
    /^\.\.\.ignoring/ { ignored = 1; capture = 0; next }
    capture && n < 25 && NF { buf[++n] = $0 }
    END { flush() }
  ' "$1"
}

# recap_failed_hosts <log>: hosts the PLAY RECAP shows as failed or unreachable.
recap_failed_hosts() {
  awk '/^PLAY RECAP/ { r = 1; next }
       r && /:/ { if ($0 ~ /failed=[1-9]/ || $0 ~ /unreachable=[1-9]/) print $1 }' "$1"
}

# task_messages <log> <task name>: "host: line" for each line of the msg the
# named debug task printed. Reads both result formats: yaml (ansible.cfg's
# result_format) and JSON (what ansible-core before 2.13 prints, as it
# ignores that setting).
task_messages() {
  awk -v want="TASK [$2]" -v q="'" '
    function unjson(x) { sub(/^ +"/, "", x); sub(/",?$/, "", x); gsub(/\\"/, "\"", x); gsub(/\\\\/, "\\", x); return x }
    /^TASK \[/ { t = $0; sub(/ \*+$/, "", t); inside = (t == want); next }
    /^(PLAY|RUNNING HANDLER) / { inside = 0; next }
    !inside { next }
    /^(ok|changed|skipping): \[/ { h = $0; sub(/^[a-z]+: \[/, "", h); sub(/\].*/, "", h); next }
    # JSON: "msg": "text" | "msg": [ then one "line", per line (nested lists flattened)
    /^ *"msg": "/ { s = $0; sub(/^ *"msg": /, "", s); print h ": " unjson(s); next }
    /^ *"msg": \[/ { next }
    /^ +"/ { print h ": " unjson($0); next }
    /^ *[]{}[],?$/ { next }
    /^ *msg:/ { s = $0; sub(/^ *msg: */, "", s); if (s != "") print h ": " unquote(s); next }
    /^ *- / { s = $0; sub(/^ *- /, "", s); print h ": " unquote(s); next }
    /^    +[^ -]/ { s = $0; sub(/^ +/, "", s); print h ": ... " unquote(s) }
    function unquote(x) { if ((substr(x, 1, 1) == q && substr(x, length(x)) == q) || x ~ /^".*"$/) x = substr(x, 2, length(x) - 2); return x }
  ' "$1"
}

# status_warnings <log>: the "WARNING: ..." messages cluster_status.yml's
# "Warn about ..." tasks printed, each folded back into one line, once each.
status_warnings() {
  awk '
    /^TASK \[/ { if (w != "") print w; w = ""; next }
    /^ *"msg": "WARNING:/ { s = $0; sub(/^ *"msg": "/, "", s); sub(/"$/, "", s); gsub(/\\"/, "\"", s); print s; next }
    /^ *msg: .?WARNING:/ { if (w != "") print w; w = $0; sub(/^ *msg: .?/, "", w); next }
    w != "" && /^    +[^ ]/ { s = $0; sub(/^ +/, " ", s); w = w s; next }
    w != "" { print w; w = "" }
    END { if (w != "") print w }
  ' "$1" | sed -E "s/'\$//; s/''/'/g" | awk '!seen[$0]++'
}

# held_updates <report line>: the packages on a "held with updates:" line,
# without the fixed hint after them (which names containerd.io and kube*).
held_updates() {
  sed -E 's/^.*held with updates: //; s/\(containerd\.io:.*$//; s/ +$//' <<<"$1"
}

# hint <failure text>: the runbook's fix for the failures it knows.
hint() {
  local text="$1"
  if grep -q "isn't healthy before patching" <<<"$text"; then
    info "Fix what it names first (ansible-playbook -i $INVENTORY playbooks/cluster_status.yml)."
    info "In a security rush where that pod is unrelated: re-run with -- -e patch_allow_unhealthy=true"
  fi
  if grep -qi 'drain' <<<"$text"; then
    info "Drain failed (usually a PodDisruptionBudget or a pod with no controller). The node was uncordoned."
    info "What's left on it: kubectl get pods -A -o wide --field-selector spec.nodeName=<node>"
    info "Then: scripts/monthly_patch.sh -- -e patch_nodes=<node>"
  fi
  if grep -qiE 'Wait for the node to come back|timed out waiting|Ready, uncordon' <<<"$text"; then
    info "The node didn't come back in time. Check it over Tailscale or break-glass (docs/K8S_SITE.md);"
    info "a Pi that won't boot a new kernel needs hands at the site. It stays drained."
  fi
  if grep -qE 'UNREACHABLE|unreachable=[1-9]' <<<"$text"; then
    info "A node was unreachable: tailscale status, then ssh to it. The probe picks Tailscale or the LAN."
  fi
  if grep -q 'CreateContainerError' <<<"$text"; then
    info "CreateContainerError after a Pi boot: see 'reserved for <id>' in docs/K8S_PATCHING.md troubleshooting. Don't reboot."
  fi
}

summary() {
  stage "Summary"
  local s
  for s in "${STAGE_RESULTS[@]}"; do info "$s"; done
  if [[ ${#WARNINGS[@]} -gt 0 ]]; then
    printf '\n%s   Warnings:%s\n' "$C_WARN" "$C_OFF"
    for s in "${WARNINGS[@]}"; do info "- $s"; done
  fi
  info ""
  info "Logs: $LOG_DIR"
}

# mark_done: record this month's round in the patch-status ConfigMap, which
# homelab-cluster's patch-reminder reads (it stops posting for the month).
mark_done() {
  local month
  month="$(date +%Y-%m)"
  kubectl -n flux-system create configmap patch-status \
    --from-literal=done="$month" --from-literal=at="$(date -Is)" \
    --dry-run=client -o yaml \
    | kubectl apply -f - >"$LOG_DIR/05-mark-done.log" 2>&1 \
    || { warn "Couldn't record $month as done: $(tail -n 2 "$LOG_DIR/05-mark-done.log"). Re-run with --mark-done."; return 1; }
  ok "Recorded $month as done (patch-reminder stops until next month)"
}

# Sourced (to test the parsers on a saved log): stop at the helpers.
# shellcheck disable=SC2317
[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0

mkdir -p "$LOG_DIR"
cd "$REPO"

if $MARK_ONLY; then
  command -v kubectl >/dev/null || die "Mark done" "kubectl isn't installed. Run playbooks/controller.yml (docs/K8S_BOOTSTRAP.md)."
  mark_done || exit 2
  exit 0
fi

# ---------------------------------------------------------------- 0. pre-checks

stage "0. Pre-checks"

for cmd in ansible-playbook kubectl flux git; do
  command -v "$cmd" >/dev/null || die "Pre-checks" "$cmd isn't installed. Run playbooks/controller.yml (docs/K8S_BOOTSTRAP.md)."
done

if $DO_PULL; then
  branch="$(git rev-parse --abbrev-ref HEAD)"
  [[ "$branch" == "main" ]] || die "Pre-checks" "The checkout is on $branch, not main: the runbooks run from main. git switch main, or --no-pull to run this branch."
  if ! git diff --quiet || ! git diff --cached --quiet; then
    die "Pre-checks" "The checkout has uncommitted changes (git status). Commit or stash them, or --no-pull."
  fi
  git pull --ff-only --quiet >"$LOG_DIR/00-git.log" 2>&1 \
    || die "Pre-checks" "git pull --ff-only failed: $(tail -n 3 "$LOG_DIR/00-git.log")"
  info "main at $(git log -1 --format='%h %s')"
fi

if [[ -z "${ANSIBLE_VAULT_PASSWORD_FILE:-}" ]]; then
  warn "ANSIBLE_VAULT_PASSWORD_FILE isn't set (CLAUDE.md "Secrets"); a play that reads the vault will fail."
elif [[ ! -r "$ANSIBLE_VAULT_PASSWORD_FILE" ]]; then
  die "Pre-checks" "ANSIBLE_VAULT_PASSWORD_FILE ($ANSIBLE_VAULT_PASSWORD_FILE) isn't readable."
fi

kubectl get nodes --request-timeout=10s >"$LOG_DIR/00-nodes.log" 2>&1 \
  || die "Pre-checks" "kubectl can't reach the API: $(tail -n 2 "$LOG_DIR/00-nodes.log"). Over Tailscale? (docs/REMOTE_ACCESS.md)"
not_ready="$(awk 'NR > 1 && $2 != "Ready" { print $1 " is " $2 }' "$LOG_DIR/00-nodes.log")"
[[ -z "$not_ready" ]] || warn "Not Ready before patching: ${not_ready//$'\n'/, } (the pre-flight check will stop on this)."

ok "Tools, checkout and API"
STAGE_RESULTS+=("✅ Pre-checks")

# ---------------------------------------------------------------- 1. report

stage "1. Pending updates"

rc=0
run_playbook 01-report playbooks/patch_nodes.yml --tags report || rc=$?
if [[ $rc -ne 0 ]]; then
  failures="$(extract_failures "$LOG_DIR/01-report.log")"
  printf '%s\n' "$failures" | indent
  hint "$failures$(recap_failed_hosts "$LOG_DIR/01-report.log")"
  die "Report" "The report failed (exit $rc) on: $(recap_failed_hosts "$LOG_DIR/01-report.log" | paste -sd' ')"
fi

report="$(task_messages "$LOG_DIR/01-report.log" "Patch | Report")"
nodes=()
while read -r h; do nodes+=("$h"); done < <(cut -d: -f1 <<<"$report" | awk '!seen[$0]++')

total_upgradable=0
held_needs=""
# Held kube* packages with an update, per node. apt counts them as
# upgradable, but patching never moves them (k8s_upgrade.yml does), so they
# don't count as pending here or as left over after the patch.
declare -A KUBE_HELD=()
for h in "${nodes[@]}"; do
  n="$(grep -E "^$h: upgradable: " <<<"$report" | grep -oE '[0-9]+$' || echo 0)"
  kernel="$(grep -E "^$h: kernel: " <<<"$report" | sed "s/^$h: kernel: //")"
  held_line="$(grep -E "^$h: held with updates: " <<<"$report" || true)"
  held=""
  [[ -z "$held_line" ]] || held="$(held_updates "$held_line")"
  KUBE_HELD[$h]="$(tr ' ' '\n' <<<"$held" | grep -cE '^kube(adm|let|ctl)$' || true)"
  n=$((n - KUBE_HELD[$h]))
  total_upgradable=$((total_upgradable + n))
  line="$h: $n upgradable; $kernel"
  [[ -n "$held" ]] && line+="; held with updates: $held"
  info "$line"
  held_needs+=" $held"
done
[[ ${#nodes[@]} -gt 0 ]] || die "Report" "Couldn't read the report from the log; see $LOG_DIR/01-report.log."

PATCH_ARGS=()
if grep -qw 'containerd.io' <<<"$held_needs"; then
  PATCH_ARGS+=(-e patch_held=true)
  info "containerd.io has an update within containerd_version: adding -e patch_held=true (those nodes reboot)."
fi
if grep -qE '\bkube(adm|let|ctl)\b' <<<"$held_needs"; then
  warn "A Kubernetes patch is out (held kube* packages). Patching leaves it; upgrade with playbooks/k8s_upgrade.yml once its Renovate PR merges."
fi

nothing_to_do=false
if [[ $total_upgradable -eq 0 && ${#PATCH_ARGS[@]} -eq 0 ]]; then
  nothing_to_do=true
  ok "Nothing to patch on ${#nodes[@]} nodes"
else
  ok "$total_upgradable updates pending across ${#nodes[@]} nodes"
fi
STAGE_RESULTS+=("✅ Report: $total_upgradable pending${PATCH_ARGS[*]:+ (${PATCH_ARGS[*]})}")

if $REPORT_ONLY; then
  summary
  [[ ${#WARNINGS[@]} -eq 0 ]] && exit 0 || exit 1
fi

# ---------------------------------------------------------------- 2. patch

stage "2. Patch"

if $nothing_to_do && [[ ${#EXTRA_ARGS[@]} -eq 0 ]]; then
  info "Skipped: nothing pending."
  STAGE_RESULTS+=("⏭️  Patch: nothing pending")
else
  if ! $ASSUME_YES; then
    info "Patches one node at a time: workers, then rpi-03 (Postgres, Authentik, Grafana, cloudflared"
    info "down a few minutes if it reboots), then laptop-01 (no API for a few minutes). ~20-30 min."
    read -r -p "   Patch now? [y/N] " answer </dev/tty || answer=""
    [[ "$answer" =~ ^[Yy]$ ]] || { STAGE_RESULTS+=("⏭️  Patch: declined"); summary; exit 1; }
  fi

  rc=0
  run_playbook 02-patch playbooks/patch_nodes.yml "${PATCH_ARGS[@]}" "${EXTRA_ARGS[@]}" || rc=$?
  log="$LOG_DIR/02-patch.log"
  patched="$(task_messages "$log" "Patch | Upgrade result" | cut -d: -f1 | awk '!seen[$0]++' | paste -sd' ')"

  if [[ $rc -ne 0 ]]; then
    failed_hosts="$(recap_failed_hosts "$log" | paste -sd' ')"
    failures="$(extract_failures "$log")"
    printf '%s\n' "$failures" | indent
    hint "$failures"
    untouched=""
    for h in "${nodes[@]}"; do
      [[ " $patched $failed_hosts " == *" $h "* ]] || untouched+=" $h"
    done
    info ""
    info "Patched: ${patched:-none}. Failed: ${failed_hosts:-?}. Not touched:${untouched:- none}."
    info "After fixing it, re-run; finished nodes have nothing left to do and are quick."
    die "Patch" "Patching stopped (exit $rc)."
  fi

  # Summary play: "kernel ..., up since ..., N still upgradable", "rebooted: True".
  after="$(task_messages "$log" "Patch | Summary")"
  rebooted="$(grep -E ': rebooted: True' <<<"$after" | cut -d: -f1 | paste -sd' ')"
  while read -r l; do
    [[ -n "$l" ]] || continue
    h="${l%%:*}"
    left="$(grep -oE '[0-9]+ still upgradable' <<<"$l" | grep -oE '^[0-9]+')"
    left=$(( ${left:-0} - ${KUBE_HELD[$h]:-0} ))
    [[ $left -le 0 ]] || warn "$h still has $left upgradable packages after patching, held kube* aside (apt list --upgradable on it; a phased update is normal)."
  done < <(grep -E 'still upgradable' <<<"$after")

  # Unhealthy pods: stage 4 checks them (it always runs).
  ok "Patched: ${patched:-none}; rebooted: ${rebooted:-none}"
  STAGE_RESULTS+=("✅ Patch: rebooted ${rebooted:-none}")
fi

# ---------------------------------------------------------------- 3. health

stage "3. Cluster health"

if ! $DO_STATUS; then
  info "Skipped (--no-status)."
  STAGE_RESULTS+=("⏭️  Health: skipped")
else
  rc=0
  run_playbook 03-status playbooks/cluster_status.yml || rc=$?
  log="$LOG_DIR/03-status.log"
  while read -r w; do
    [[ -n "$w" ]] && warn "$w"
  done < <(status_warnings "$log")

  if [[ $rc -ne 0 ]]; then
    failures="$(extract_failures "$log")"
    printf '%s\n' "$failures" | indent
    hint "$failures"
    die "Health" "cluster_status.yml failed (exit $rc). The nodes are patched; this is the cluster's state now."
  fi
  ok "cluster_status.yml passed"
  STAGE_RESULTS+=("✅ Health")
fi

# ---------------------------------------------------------------- 4. flux and pods

stage "4. Flux and pods"

flux_bad="$(kubectl get kustomizations.kustomize.toolkit.fluxcd.io,helmreleases.helm.toolkit.fluxcd.io -A \
  -o jsonpath='{range .items[*]}{.kind}/{.metadata.namespace}/{.metadata.name}{"\t"}{.spec.suspend}{"\t"}{.status.conditions[?(@.type=="Ready")].status}{"\t"}{.status.conditions[?(@.type=="Ready")].message}{"\n"}{end}' \
  2>"$LOG_DIR/04-flux.err" | tee "$LOG_DIR/04-flux.log" \
  | awk -F'\t' '$2 == "true" { print "SUSPENDED " $1; next } $3 != "True" { print $1 " not Ready: " $4 }')" \
  || die "Flux" "Couldn't list Flux objects: $(cat "$LOG_DIR/04-flux.err")"

pods_bad="$(kubectl get pods -A --no-headers 2>/dev/null | tee "$LOG_DIR/04-pods.log" | awk '
  $1 ~ /^cilium-test/ { next }
  $4 != "Running" && $4 != "Completed" && $4 != "Succeeded" { print $1 "/" $2 " " $4; next }
  $4 == "Running" { split($3, r, "/"); if (r[1] != r[2]) print $1 "/" $2 " running but " $3 " ready" }')"

if grep -q 'not Ready' <<<"$flux_bad"; then
  printf '%s\n' "$flux_bad" | indent
  info "flux get kustomizations -A / flux get helmreleases -A; flux reconcile kustomization <name> --with-source"
  die "Flux" "Flux objects not Ready."
fi
[[ -z "$flux_bad" ]] || warn "Suspended: $(paste -sd',' <<<"${flux_bad//SUSPENDED /}" | sed 's/,/, /g')"
[[ -z "$pods_bad" ]] || warn "Pods not healthy: $(paste -sd',' <<<"$pods_bad" | sed 's/,/, /g')"

[[ -n "$flux_bad$pods_bad" ]] || ok "Every kustomization and HelmRelease Ready; every pod Running or Completed"
STAGE_RESULTS+=("$([[ -z "$pods_bad" ]] && echo ✅ || echo ⚠️ ) Flux and pods")

# ---------------------------------------------------------------- 5. done?

kube_pending=0
for h in "${!KUBE_HELD[@]}"; do kube_pending=$((kube_pending + KUBE_HELD[$h])); done

if [[ $kube_pending -gt 0 ]]; then
  info "Not recording $(date +%Y-%m) as done: a Kubernetes patch is pending. Run k8s_upgrade.yml, then --mark-done."
  STAGE_RESULTS+=("⏭️  Done: not yet (Kubernetes patch pending)")
elif ! $DO_STATUS; then
  info "Not recording $(date +%Y-%m) as done: cluster_status.yml was skipped. Re-run without --no-status, or --mark-done."
  STAGE_RESULTS+=("⏭️  Done: not yet (--no-status)")
elif [[ ${#EXTRA_ARGS[@]} -gt 0 ]]; then
  info "Not recording $(date +%Y-%m) as done: args after -- may have limited the run. --mark-done once every node is patched."
  STAGE_RESULTS+=("⏭️  Done: not yet (limited run)")
elif mark_done; then
  STAGE_RESULTS+=("✅ Done: $(date +%Y-%m)")
else
  STAGE_RESULTS+=("⚠️  Done: couldn't record it")
fi

# ---------------------------------------------------------------- 6. summary

summary
[[ ${#WARNINGS[@]} -eq 0 ]] && exit 0 || exit 1
