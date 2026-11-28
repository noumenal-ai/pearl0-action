#!/usr/bin/env bash
# The one pre-flight gate every CI integration runs (GitHub Action, GitLab, Argo CD PreSync hook,
# Spinnaker Run Job). Configured by environment; writes pearl0-report.md, pearl0-report.json and
# pearl0.sarif into PEARL0_OUT (default .); exits 0 pass, 3 fail, 1 error, 4 license.
#
#   PEARL0_GRAPH        the graph production runs today (from pearl0 watch, import or reduce)   required
#                       a file, or a directory holding the ConfigMaps pearl0-cluster.sh publish-graph writes
#   PEARL0_CANDIDATE    a candidate graph, if the change already produced one
#   PEARL0_BEFORE/AFTER Kubernetes manifests before and after the change (pearl0 change builds the candidate)
#   PEARL0_BEFORE_B64/AFTER_B64   the same manifests, base64-encoded (for example a Spinnaker baked artifact)
#   PEARL0_LIVE_NAMESPACE   with no PEARL0_BEFORE: read the workloads running now in this namespace as the
#                       "before" (pearl0-cluster.sh live-manifests; the job's service account needs read access)
#   PEARL0_BEFORE_DIR/AFTER_DIR   the repository before and after the change (checkouts): pearl0 change renders
#                       both with its readers (Helm charts and values, Kustomize overlays, Argo CD Applications, plain
#                       manifests, Terraform, docker-compose as a fallback, hostnames in source and config files)
#   PEARL0_BASE_REF     with no manifests given: the commit or branch the change is measured against; the repository
#                       in PEARL0_REPO (default .) is the after, PEARL0_BASE_REF checked out from it the before.
#                       Detected from GITHUB_BASE_REF and CI_MERGE_REQUEST_DIFF_BASE_SHA when unset.
#   PEARL0_ENV          the environment to render (values-<env> files, overlays whose path names it)
#   PEARL0_INPUTS       input types to read (manifests,helm,kustomize,argocd,terraform,compose,source,config | all);
#                       default auto: every type, compose only when no Kubernetes input renders
#   PEARL0_ALLOW_FETCH  1 or true: let helm and kustomize fetch chart dependencies and remote sources the repository lacks
#   PEARL0_TF_PLAN      terraform show -json of the change's plan (prior state = before, planned values = after)
#   PEARL0_ADD_EDGES / PEARL0_REMOVE_EDGES   CSV of caller,callee the change adds or removes
#   PEARL0_ADD_EDGES_CSV    the added dependencies as inline CSV text (for example a pipeline parameter)
#   PEARL0_EXCLUDE      comma-separated workloads the map leaves out on purpose (a load generator, the telemetry
#                       pipeline): no component and no dependency to the gate. The list pearl0 discover recorded in
#                       the map is read from PEARL0_GRAPH without this; set it for a map that carries none.
#   PEARL0_POLICY       pearl0-policy.yaml (limits, protected services and operations, owners, severities)
#   PEARL0_TOPOLOGY     topology.json from pearl0 topology
#   PEARL0_MECHANISMS   EXPERIMENTAL mechanisms file; setting it enables experimental features for this gate (pearl0-core must run)
#   PEARL0_ENGINE       auto | core | envelope (default auto)
#   PEARL0_BIN          path to pearl0 (default: pearl0 on PATH)
set -uo pipefail
BIN=${PEARL0_BIN:-pearl0}
OUT=${PEARL0_OUT:-.}
mkdir -p "$OUT"
[ -w "${TMPDIR:-/tmp}" ] || export TMPDIR="$OUT"   # read-only root filesystems (Argo CD, Spinnaker jobs)
: "${PEARL0_GRAPH:?PEARL0_GRAPH is required}"
HERE=$(cd "$(dirname "$0")" && pwd)
CLUSTER=${PEARL0_CLUSTER_SH:-$HERE/pearl0-cluster.sh}
if [ -d "$PEARL0_GRAPH" ]; then   # the graph ConfigMaps published from the in-cluster watch
  "$CLUSTER" assemble-graph "$PEARL0_GRAPH" "$OUT/pearl0-graph.p0" || exit 1
  PEARL0_GRAPH="$OUT/pearl0-graph.p0"
fi
if [ -n "${PEARL0_BEFORE_B64:-}" ]; then printf '%s' "$PEARL0_BEFORE_B64" | base64 -d > "$OUT/pearl0-before.yaml" || exit 1; PEARL0_BEFORE="$OUT/pearl0-before.yaml"; fi
if [ -n "${PEARL0_AFTER_B64:-}" ]; then printf '%s' "$PEARL0_AFTER_B64" | base64 -d > "$OUT/pearl0-after.yaml" || exit 1; PEARL0_AFTER="$OUT/pearl0-after.yaml"; fi
if [ -z "${PEARL0_BEFORE:-}" ] && [ -n "${PEARL0_LIVE_NAMESPACE:-}" ] && [ -n "${PEARL0_AFTER:-}" ]; then
  "$CLUSTER" live-manifests "$PEARL0_LIVE_NAMESPACE" "$OUT/pearl0-live.json" || exit 1
  PEARL0_BEFORE="$OUT/pearl0-live.json"
fi
# no manifests given: the repository itself, before and after (its layout is detected by pearl0 change)
if [ -z "${PEARL0_CANDIDATE:-}" ] && [ -z "${PEARL0_BEFORE:-}" ] && [ -z "${PEARL0_AFTER:-}" ] && [ -z "${PEARL0_BEFORE_DIR:-}" ]; then
  base=${PEARL0_BASE_REF:-}
  [ -z "$base" ] && [ -n "${GITHUB_BASE_REF:-}" ] && base="origin/$GITHUB_BASE_REF"
  [ -z "$base" ] && [ -n "${CI_MERGE_REQUEST_DIFF_BASE_SHA:-}" ] && base=$CI_MERGE_REQUEST_DIFF_BASE_SHA
  repo=${PEARL0_REPO:-.}
  if [ -n "$base" ]; then
    git -C "$repo" rev-parse -q --verify "$base^{commit}" >/dev/null 2>&1 \
      || git -C "$repo" fetch -q --no-tags --depth=1 origin "${base#origin/}" 2>/dev/null \
      || { echo "pearl0-gate: base $base is not in the checkout and could not be fetched" >&2; exit 1; }
    git -C "$repo" rev-parse -q --verify "$base^{commit}" >/dev/null 2>&1 || base=FETCH_HEAD
    rm -rf "$OUT/pearl0-base"; mkdir -p "$OUT/pearl0-base"
    git -C "$repo" archive --format=tar "$base" | tar -x -C "$OUT/pearl0-base" || { echo "pearl0-gate: could not check out $base" >&2; exit 1; }
    PEARL0_BEFORE_DIR="$OUT/pearl0-base"; PEARL0_AFTER_DIR=$repo
    export PEARL0_REPO_URL=${PEARL0_REPO_URL:-$(git -C "$repo" config --get remote.origin.url 2>/dev/null)}
  fi
fi
if [ -n "${PEARL0_ADD_EDGES_CSV:-}" ]; then printf '%s\n' "$PEARL0_ADD_EDGES_CSV" > "$OUT/pearl0-added-edges.csv"; PEARL0_ADD_EDGES="$OUT/pearl0-added-edges.csv"; fi
cand=${PEARL0_CANDIDATE:-}
if [ -z "$cand" ]; then
  cand="$OUT/pearl0-candidate.p0"
  args=(change --graph "$PEARL0_GRAPH" --out "$cand")
  [ -n "${PEARL0_BEFORE:-}" ] && args+=(--before "$PEARL0_BEFORE" --after "${PEARL0_AFTER:?PEARL0_AFTER is required with PEARL0_BEFORE}")
  if [ -n "${PEARL0_BEFORE_DIR:-}" ]; then
    args+=(--before-dir "$PEARL0_BEFORE_DIR" --after-dir "${PEARL0_AFTER_DIR:?PEARL0_AFTER_DIR is required with PEARL0_BEFORE_DIR}" --render-report "$OUT/pearl0-render.json")
    [ -n "${PEARL0_ENV:-}" ] && args+=(--env "$PEARL0_ENV")
    [ -n "${PEARL0_INPUTS:-}" ] && args+=(--inputs "$PEARL0_INPUTS")
    case "${PEARL0_ALLOW_FETCH:-0}" in 1|true) args+=(--allow-fetch) ;; esac
  fi
  [ -n "${PEARL0_TF_PLAN:-}" ] && args+=(--tf-plan "$PEARL0_TF_PLAN")
  [ -n "${PEARL0_ADD_EDGES:-}" ] && args+=(--add-edges "$PEARL0_ADD_EDGES")
  [ -n "${PEARL0_REMOVE_EDGES:-}" ] && args+=(--remove-edges "$PEARL0_REMOVE_EDGES")
  [ -n "${PEARL0_EXCLUDE:-}" ] && args+=(--exclude "$PEARL0_EXCLUDE")
  "$BIN" "${args[@]}" > "$OUT/pearl0-change.txt" || exit 1
fi
common=(check --graph "$cand" --baseline "$PEARL0_GRAPH" --engine "${PEARL0_ENGINE:-auto}")
[ -n "${PEARL0_POLICY:-}" ] && common+=(--policy "$PEARL0_POLICY")
[ -n "${PEARL0_TOPOLOGY:-}" ] && common+=(--topology "$PEARL0_TOPOLOGY")
[ -n "${PEARL0_MECHANISMS:-}" ] && common+=(--experimental --mechanisms "$PEARL0_MECHANISMS")
if "$BIN" check -h 2>&1 | grep -q -- "-report"; then
  # one evaluation writes all three reports (markdown for the pull request, JSON, SARIF for code scanning)
  "$BIN" "${common[@]}" --format markdown --out "$OUT/pearl0-report.md" --report json="$OUT/pearl0-report.json" --report sarif="$OUT/pearl0.sarif" > /dev/null; code=$?
else # pearl0 0.4.0 has no --report: one run per report
  "$BIN" "${common[@]}" --format markdown --out "$OUT/pearl0-report.md" > /dev/null; code=$?
  "$BIN" "${common[@]}" --format json --out "$OUT/pearl0-report.json" > /dev/null 2>&1
  "$BIN" "${common[@]}" --format sarif --out "$OUT/pearl0.sarif" > /dev/null 2>&1
fi
if grep -q '^inputs the gate could not read' "$OUT/pearl0-change.txt" 2>/dev/null; then
  # what the gate could not render is said in the report itself, not only in the details below
  { echo; echo "**Inputs the gate could not read** (a dependency they add is not in this check):"; echo; echo '```'
    sed -n '/^inputs the gate could not read/,/^next:/p' "$OUT/pearl0-change.txt" | sed '1d;$d'; echo '```'; } >> "$OUT/pearl0-report.md"
fi
if [ -s "$OUT/pearl0-change.txt" ]; then
  { echo; echo "<details><summary>What the change does to the dependency graph</summary>"; echo; echo '```'; cat "$OUT/pearl0-change.txt"; echo '```'; echo "</details>"; } >> "$OUT/pearl0-report.md"
fi
cat "$OUT/pearl0-report.md"
exit $code
