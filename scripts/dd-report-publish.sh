#!/usr/bin/env bash
# Prepares the scan reports of one job for the security dashboard. Called by .github/actions/dd-report.
#
# The scan scripts copy each report that ran correctly into $DD_REPORT_DIR/raw (see dd-lib.sh). This script
# cleans those copies, writes manifest.json and leaves everything in $DD_REPORT_DIR/out, which the action
# uploads as a short-lived artifact of the run. A collector next to the dashboard fetches the artifact through
# the GitHub API and imports it: no dashboard address or key is ever needed in GitHub.
#
# Cleaning:
#   - image report: the per-job scan tag becomes "ci" everywhere; image id, digests, tags, layer ids and image
#     config are removed (they change on every build and are not needed); a report that still holds the job tag
#     is not published
#   - vulnerability reports keep MEDIUM and above (the same floor as the cluster scans); LOW and UNKNOWN are
#     dropped, which keeps the artifact small
#   - dependency and configuration reports: file paths become relative to the repository root
#   - Gitleaks: the report is already redacted; commit, author, e-mail, date, message, link and fingerprint
#     are removed, only rule, file, lines and the redacted match are kept
# A report that is missing was not scanned (or the tool failed): the collector then leaves its findings as they
# are. Configuration reports are HIGH and above already (that is what the scan runs).
#
# Never fails the job: every problem is a warning, and the caller step has continue-on-error.
# Env in: DD_REPORT_DIR IMAGE (scanned image with its job tag) SERVICE_JSON (service object from variables.json)
#         SCAN_PATH JOB_INDEX ARTIFACT  + the standard GITHUB_* variables
set -uo pipefail

warn() { echo "::warning::security dashboard reports: $1"; }
[ -n "${DD_REPORT_DIR:-}" ] || { echo "DD_REPORT_DIR not set: nothing to publish"; exit 0; }
RAW="$DD_REPORT_DIR/raw"; OUT="$DD_REPORT_DIR/out"
rm -rf "$OUT"; mkdir -p "$OUT" || { warn "cannot create the output folder"; exit 0; }
count=0
[ -n "${GITHUB_OUTPUT:-}" ] && echo "dir=$OUT" >> "$GITHUB_OUTPUT"
finish() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "count=$count" >> "$GITHUB_OUTPUT"; exit 0; }
[ -d "$RAW" ] || { echo "No reports were kept by the scans: nothing to publish"; finish; }

SVC="${SERVICE_JSON:-}"; jq -e 'type=="object"' <<<"$SVC" >/dev/null 2>&1 || SVC='{}'
# folder relative to the repository root, without "./" and trailing "/"; "." for the root
REL="$(printf '%s' "${SCAN_PATH:-.}" | sed -E 's#^(\./)+##; s#/+$##')"; [ -n "$REL" ] || REL="."
IMG_FULL="${IMAGE:-}"; IMG_BASE="$IMG_FULL"
case "${IMG_FULL##*/}" in *:*) IMG_BASE="${IMG_FULL%:*}" ;; esac
IMG_CI="${IMG_BASE:+$IMG_BASE:ci}"

valid() { jq -e '.' "$1" >/dev/null 2>&1; }
VULN_FLOOR='["MEDIUM","HIGH","CRITICAL"]'
# keeps only vulnerabilities at or above the floor
FLOOR='.Results |= ((. // []) | map(if .Vulnerabilities then .Vulnerabilities |= map(select(.Severity as $s | $floor | index($s))) else . end))'

if [ -f "$RAW/trivy-image.json" ] && valid "$RAW/trivy-image.json" && [ -n "$IMG_BASE" ]; then
  jq --arg full "$IMG_FULL" --arg ci "$IMG_CI" --argjson floor "$VULN_FLOOR" "
    del(.Metadata.ImageID, .Metadata.DiffIDs, .Metadata.RepoTags, .Metadata.RepoDigests, .Metadata.ImageConfig,
        .Metadata.Layers, .Metadata.Size)
    | .Results |= ((. // []) | map(
        if .Vulnerabilities then .Vulnerabilities |= map(del(.Layer)) else . end
        | if .Packages then .Packages |= map(del(.Layer)) else . end))
    | $FLOOR
    | walk(if type==\"string\" and contains(\$full) then (split(\$full) | join(\$ci)) else . end)" \
    "$RAW/trivy-image.json" > "$OUT/trivy-image.json" 2>/dev/null || { warn "image report could not be cleaned"; rm -f "$OUT/trivy-image.json"; }
  # check: the job tag must be gone everywhere, else the report is not published
  if [ -f "$OUT/trivy-image.json" ] && grep -qF -- "$IMG_FULL" "$OUT/trivy-image.json"; then
    warn "image report still holds the job tag; it is not published"; rm -f "$OUT/trivy-image.json"
  fi
fi

for r in trivy-dependencies trivy-config; do
  [ -f "$RAW/$r.json" ] && valid "$RAW/$r.json" || continue
  jq --arg rel "$REL" --argjson floor "$VULN_FLOOR" "
    def under: if \$rel == \".\" then . else \$rel + \"/\" + . end;
    .ArtifactName = \$rel
    | .Results |= ((. // []) | map(.Target |= (if type==\"string\" and . != \"\" then under else . end)))
    | $FLOOR" \
    "$RAW/$r.json" > "$OUT/$r.json" 2>/dev/null || { warn "$r report could not be cleaned"; rm -f "$OUT/$r.json"; }
done

if [ -f "$RAW/gitleaks.json" ] && valid "$RAW/gitleaks.json"; then
  jq '[(. // [])[] | {RuleID, Description, File, StartLine, EndLine, StartColumn, EndColumn, Match, Secret, Entropy, Tags}
       | .Secret = "REDACTED"]' \
    "$RAW/gitleaks.json" > "$OUT/gitleaks.json" 2>/dev/null || { warn "gitleaks report could not be cleaned"; rm -f "$OUT/gitleaks.json"; }
  # check: every match must be redacted, else the report is not published at all
  if [ -f "$OUT/gitleaks.json" ] && ! jq -e 'all(.[]; (.Match // "REDACTED") | contains("REDACTED"))' "$OUT/gitleaks.json" >/dev/null 2>&1; then
    warn "gitleaks report is not fully redacted; it is not published"; rm -f "$OUT/gitleaks.json"
  fi
fi

# one entry per report: what it is, how many findings, checksum
REPORTS='[]'
add() { # file tool scope kind findings-filter
  local f="$OUT/$1.json" n sum
  [ -f "$f" ] || return 0
  n="$(jq "$5" "$f" 2>/dev/null || echo null)"
  sum="$(sha256sum "$f" | cut -d' ' -f1)"
  REPORTS="$(jq -c --arg file "$1.json" --arg tool "$2" --arg scope "$3" --arg kind "$4" --argjson n "${n:-null}" --arg sum "$sum" \
    '. + [{file:$file, tool:$tool, scope:$scope, kind:$kind, findings:$n, sha256:$sum}]' <<<"$REPORTS")"
  count=$((count+1))
}
add trivy-image        trivy    image        vulnerability '[.Results[]?.Vulnerabilities[]?] | length'
add trivy-dependencies trivy    dependencies vulnerability '[.Results[]?.Vulnerabilities[]?] | length'
add trivy-config       trivy    config       config        '[.Results[]?.Misconfigurations[]?] | length'
add gitleaks           gitleaks secrets      secret        'length'
[ "$count" -gt 0 ] || { echo "No usable reports: nothing to publish"; rm -rf "$OUT"; mkdir -p "$OUT"; finish; }

meta() { [ -f "$RAW/$1" ] && valid "$RAW/$1" && cat "$RAW/$1" || echo null; }
EV="${GITHUB_EVENT_PATH:-/dev/null}"; [ -f "$EV" ] || EV=/dev/null
jq -n --slurpfile ev <(cat "$EV" 2>/dev/null || true) \
  --argjson svc "$SVC" --argjson reports "$REPORTS" \
  --argjson trivy "$(meta trivy-meta.json)" --argjson gitleaks "$(meta gitleaks-meta.json)" \
  --arg repo "${GITHUB_REPOSITORY:-}" --arg repo_id "${GITHUB_REPOSITORY_ID:-}" \
  --arg run_id "${GITHUB_RUN_ID:-}" --arg attempt "${GITHUB_RUN_ATTEMPT:-}" --arg job "${JOB_INDEX:-}" \
  --arg artifact "${ARTIFACT:-}" --arg event "${GITHUB_EVENT_NAME:-}" --arg sha "${GITHUB_SHA:-}" \
  --arg base_ref "${GITHUB_BASE_REF:-}" --arg head_ref "${GITHUB_HEAD_REF:-}" \
  --arg image "$IMG_CI" --arg rel "$REL" '
  ($ev[0] // {}) as $e |
  { schema: 1,
    created_at: (now | todate),
    repository: $repo, repository_id: $repo_id,
    run_id: $run_id, run_attempt: $attempt, job_index: $job, artifact: $artifact,
    event: $event,
    pull_request: { number: ($e.pull_request.number // null), base_ref: $base_ref, head_ref: $head_ref,
                    base_sha: ($e.pull_request.base.sha // null), head_sha: ($e.pull_request.head.sha // null),
                    merge_sha: $sha },
    service: ($svc | {name, image_name, image_base, context_path, dockerfile, project_path}),
    scan_path: $rel, image: (if $image == "" then null else $image end),
    vulnerability_floor: "MEDIUM",
    reports: $reports,
    tools: { trivy: $trivy, gitleaks: $gitleaks } }' > "$OUT/manifest.json" 2>/dev/null \
  || { warn "manifest could not be written; nothing is published"; rm -rf "$OUT"; mkdir -p "$OUT"; count=0; finish; }

echo "Reports for the security dashboard (artifact ${ARTIFACT:-}, kept 2 days):"
jq -r '.reports[] | "  \(.file)  \(.kind)  findings: \(.findings)"' "$OUT/manifest.json"
finish
