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
if [ -n "${PEARL0_ADD_EDGES_CSV:-}" ]; then printf '%s\n' "$PEARL0_ADD_EDGES_CSV" > "$OUT/pearl0-added-edges.csv"; PEARL0_ADD_EDGES="$OUT/pearl0-added-edges.csv"; fi
cand=${PEARL0_CANDIDATE:-}
if [ -z "$cand" ]; then
  cand="$OUT/pearl0-candidate.p0"
  args=(change --graph "$PEARL0_GRAPH" --out "$cand")
  [ -n "${PEARL0_BEFORE:-}" ] && args+=(--before "$PEARL0_BEFORE" --after "${PEARL0_AFTER:?PEARL0_AFTER is required with PEARL0_BEFORE}")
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
if [ -s "$OUT/pearl0-change.txt" ]; then
  { echo; echo "<details><summary>What the change does to the dependency graph</summary>"; echo; echo '```'; cat "$OUT/pearl0-change.txt"; echo '```'; echo "</details>"; } >> "$OUT/pearl0-report.md"
fi
cat "$OUT/pearl0-report.md"
exit $code
