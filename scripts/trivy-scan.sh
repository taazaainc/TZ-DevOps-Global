#!/usr/bin/env bash
# Trivy scan of a built image and the repo dependency files. Called by .github/actions/trivy-scan. Fails closed.
#
# WHAT BLOCKS: fixable vulnerabilities at GATE_SEVERITY (default CRITICAL,HIGH) in the image, and in the
# repo dependency files when FS_SCAN=block, plus a tool or database failure (fails closed). Everything else is
# report-only unless explicitly switched to "block".
#
#  1. Vulnerability database: downloaded explicitly (retries); the job FAILS if it cannot be updated or
#     is older than MAX_DB_AGE_HOURS. Fresh per-job cache (Trivy locks a shared cache, and a shared
#     cache could carry state from another repo's job).
#  2. Vulnerabilities, ONE merged list: the built image (OS + app packages) and the repo dependency files
#     (FS_SCAN off|report|block, default report; dev dependencies included, because build stages download
#     and run them). A finding in both is listed once (same CVE + package + installed version). Gate =
#     fixable findings at GATE_SEVERITY. Unfixed findings are counted but do not block. When the Docker
#     build failed (IMAGE_BUILT=false) only the dependency files are scanned.
#  3. Image secrets: IMAGE_SECRETS off|report|block (default OFF; Gitleaks is the secret scanner).
#  4. Repo configuration (Dockerfile, Helm, Kubernetes): MISCONFIG off|report (default report).
# The ignore list comes from THIS central repo (policy/trivy). Trivy runs from a neutral folder so it
# never reads trivy.yaml, .trivyignore or trivy-secret.yaml from the scanned repo.
#
# The job log has the full detail (plain tables). The job summary gets a short card for developers
# (see card-lib.sh): one status line, then the worst findings and where they come from.
#
# Env in: IMAGE SERVICE REPO MODE(block|warn) GATE_SEVERITY IMAGE_SECRETS FS_SCAN MISCONFIG SCAN_PATH
#         MAX_DB_AGE_HOURS POLICY_DIR WORKSPACE  [DB_REPOSITORY] [IMAGE_BUILT(true|false, default true)]
#         [DD_REPORT_DIR] (set by the workflow on pull requests: a copy of each report that ran correctly is
#         kept there for the security dashboard, see dd-report-publish.sh; it never changes the result)
set -uo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/card-lib.sh"
. "$(dirname "${BASH_SOURCE[0]}")/dd-lib.sh"

MODE="${MODE:-block}"; GATE="${GATE_SEVERITY:-CRITICAL,HIGH}"; SERVICE="${SERVICE:-service}"
IMAGE_SECRETS="${IMAGE_SECRETS:-off}"; FS_SCAN="${FS_SCAN:-report}"; MISCONFIG="${MISCONFIG:-report}"
SCAN_PATH="${SCAN_PATH:-.}"; MAX_AGE="${MAX_DB_AGE_HOURS:-48}"; WORKSPACE="${WORKSPACE:-$PWD}"
IMAGE_BUILT="${IMAGE_BUILT:-true}"
# warn mode: bad() only warns, so nothing blocks. FS_SCAN keeps its value so the card still counts
# dependency-file findings as "to fix" (shown yellow) instead of hiding them as report-only.
[ "$MODE" = "warn" ] && { [ "$IMAGE_SECRETS" = block ] && IMAGE_SECRETS=report; }

WORK="$(mktemp -d "${RUNNER_TEMP:-/tmp}/trivy.XXXXXX")"; trap 'rm -rf "$WORK"' EXIT
export TRIVY_CACHE_DIR="$WORK/cache"; export TRIVY_NO_PROGRESS=true TRIVY_SKIP_VERSION_CHECK=true
cd "$WORK"                                                   # neutral working folder (see header)

IGN="$POLICY_DIR/${REPO//\//__}.trivyignore.yaml"; [ -f "$IGN" ] || IGN="$POLICY_DIR/_default.trivyignore.yaml"
[ -f "$IGN" ] || { echo "::error::central Trivy ignore list missing"; card_row trivy "🔴" "Scan could not run (central ignore list missing)"; exit 1; }
case "$SCAN_PATH" in *..*) echo "::error::scan-path must stay inside the workspace"; card_row trivy "🔴" "Scan could not run (bad scan path)"; exit 1 ;; esac
RC=0
FAILICON="🔴"; [ "$MODE" = "block" ] || FAILICON="🟡"
bad() { if [ "$MODE" = "block" ]; then echo "::error::$1"; RC=1; else echo "::warning::$1 (mode=warn, not blocking)"; fi; }
SEV="$(printf '%s' "$GATE" | jq -Rc 'split(",")')"
# aligned text table: first TSV line is the header
table() { awk -F'\t' '{for(i=1;i<=NF;i++){if(length($i)>w[i])w[i]=length($i);c[NR,i]=$i} n=NR; if(NF>m)m=NF}
  END{for(r=1;r<=n;r++){l="";for(i=1;i<=m;i++)l=l sprintf("%-*s  ",w[i],c[r,i]); print "  " l;
      if(r==1){s="";for(i=1;i<=m;i++){t="";for(k=0;k<w[i];k++)t=t"-";s=s t "  "} print "  " s}}}' ; }

command -v trivy >/dev/null || { echo "::error::trivy is not installed"; card_row trivy "🔴" "Scan could not run (trivy missing)"; exit 1; }
echo "Trivy $(trivy --version | head -n1 | sed 's/Version: //') | service $SERVICE | blocks on: fixable $GATE vulnerabilities (image$([ "$FS_SCAN" = block ] && echo ' + dependency files')) | mode: $MODE"
echo "Ignore list: $(basename "$IGN") | image secrets: $IMAGE_SECRETS | dependency files: $FS_SCAN | configuration: $MISCONFIG | image built: $IMAGE_BUILT"

# ---- 1) database: must succeed and be fresh
echo "::group::Vulnerability database"
ok=0
for i in 1 2 3; do
  trivy image --download-db-only --no-progress ${DB_REPOSITORY:+--db-repository "$DB_REPOSITORY"} 2>&1 | grep -v -E '^[[:space:]]*$|[[:space:]]INFO[[:space:]]'
  [ "${PIPESTATUS[0]}" = 0 ] && { ok=1; break; }      # Trivy's own exit code (grep exits 1 when it filters every line)
  echo "DB download attempt $i failed"; sleep $((i*10))
done
[ "$ok" = 1 ] || { echo "::endgroup::"; echo "::error::Trivy vulnerability database could not be downloaded; failing closed"; card_row trivy "🔴" "Scan could not run (vulnerability database not available)"; exit 1; }
META="$TRIVY_CACHE_DIR/db/metadata.json"
[ -f "$META" ] || { echo "::endgroup::"; echo "::error::Trivy DB metadata missing; failing closed"; card_row trivy "🔴" "Scan could not run (vulnerability database problem)"; exit 1; }
UPDATED="$(jq -r '.UpdatedAt' "$META")"
AGE_H="$(jq -r '((now - (.UpdatedAt | sub("\\.[0-9]+";"") | fromdateiso8601)) / 3600 | floor)' "$META")" \
  || { echo "::endgroup::"; echo "::error::cannot read DB age; failing closed"; card_row trivy "🔴" "Scan could not run (vulnerability database problem)"; exit 1; }
echo "Database updated $UPDATED (${AGE_H}h ago, limit ${MAX_AGE}h)"
echo "::endgroup::"
[ "$AGE_H" -le "$MAX_AGE" ] || { echo "::error::Trivy DB is ${AGE_H}h old (limit ${MAX_AGE}h); failing closed"; card_row trivy "🔴" "Scan could not run (vulnerability database too old)"; exit 1; }

# ---- 2) vulnerabilities: built image + repo dependency files, merged into ONE list (each CVE once)
# The image scan sees what is in the final image (OS packages + app packages that keep their metadata:
# .NET deps.json, Java jars, Python site-packages, Go binaries, node_modules). The dependency-file scan sees what
# the build stages download (npm/yarn/pnpm incl. dev dependencies, NuGet lock files, pom.xml, Gradle lock,
# Python lock files, go.mod), which matters most for SPA frontends: their final image only holds bundled
# JS that Trivy cannot read. Same finding = same CVE + package + installed version; it is listed once with
# "Found in: both". The dependency-file scan needs no image, so it still runs when the Docker build failed.
ALLSEV="UNKNOWN,LOW,MEDIUM,HIGH,CRITICAL"
TARGET="$WORKSPACE/$SCAN_PATH"
EMPTY="$WORK/empty.json"; echo '{"SchemaVersion":2,"Results":[]}' > "$EMPTY"
IMG_JSON="$EMPTY"; FS_JSON="$EMPTY"; SCANNED=""; NOTE=""
FSB=false; [ "$FS_SCAN" = block ] && FSB=true
echo "::group::Vulnerabilities (image + dependency files)"
if [ "$IMAGE_BUILT" = true ]; then
  echo "Image: $IMAGE"
  trivy image --image-src docker --scanners vuln --pkg-types os,library --severity "$ALLSEV" \
    --ignorefile "$IGN" --skip-db-update --timeout 15m --format json --output "$WORK/vuln.json" "$IMAGE" 2>&1 | grep -v -E '^[[:space:]]*$|[[:space:]]INFO[[:space:]]'
  R="${PIPESTATUS[0]}"
  if [ "$R" -ne 0 ] || ! jq -e '.SchemaVersion' "$WORK/vuln.json" >/dev/null 2>&1; then
    bad "Trivy image scan failed to run (exit $R); failing closed"; NOTE="image scan could not run"
  else
    IMG_JSON="$WORK/vuln.json"; SCANNED="image"; dd_keep "$IMG_JSON" trivy-image.json
  fi
else
  echo "::warning::The Docker build failed, so the image was not scanned. Only the repo dependency files are scanned."
  NOTE="image not scanned (Docker build failed)"
fi
if [ "$FS_SCAN" != off ] && [ -d "$TARGET" ]; then
  echo "Dependency files under: $SCAN_PATH (dev dependencies included, mode: $FS_SCAN)"
  trivy fs --scanners vuln --pkg-types library --include-dev-deps --severity "$ALLSEV" --ignorefile "$IGN" \
    --skip-db-update --timeout 15m --format json --output "$WORK/fs.json" "$TARGET" 2>&1 | grep -v -E '^[[:space:]]*$|[[:space:]]INFO[[:space:]]'
  R="${PIPESTATUS[0]}"
  if [ "$R" -ne 0 ] || ! jq -e '.SchemaVersion' "$WORK/fs.json" >/dev/null 2>&1; then
    if [ "$FS_SCAN" = block ]; then bad "Trivy dependency-file scan failed to run (exit $R); failing closed"
    else echo "::warning::Trivy dependency-file scan failed to run (report only)"; fi
    NOTE="${NOTE:+$NOTE; }dependency-file scan could not run"
  else
    FS_JSON="$WORK/fs.json"; SCANNED="${SCANNED:+$SCANNED + }dependency files"; dd_keep "$FS_JSON" trivy-dependencies.json
    LOCKS="$(jq -r '[.Results[]? | select(.Class=="lang-pkgs") | .Target] | unique | join(", ")' "$FS_JSON")"
    echo "Dependency files found: ${LOCKS:-none}"
  fi
fi

if [ -z "$SCANNED" ]; then
  echo "::endgroup::"
  [ "$IMAGE_BUILT" = true ] || bad "Nothing could be scanned: the Docker build failed and no dependency-file scan ran"
  card_row trivy "$FAILICON" "Scan could not run (${NOTE:-see the log})"
else
  # one row per finding: same CVE + package + installed version from both scans = one row, Found in "both"
  jq -n --slurpfile i "$IMG_JSON" --slurpfile f "$FS_JSON" '
    def rows($d; $src): [$d.Results[]? | .Target as $t | (.Class // "") as $c | .Vulnerabilities[]? |
      {sev: .Severity, id: .VulnerabilityID, pkg: .PkgName, ver: .InstalledVersion, fix: (.FixedVersion // ""),
       src: $src, cls: $c, tgt: $t}];
    (rows($i[0]; "image") + rows($f[0]; "dependency file"))
    | group_by([.id, .pkg, .ver])
    | map(.[0] + {src: (map(.src) | unique | if length > 1 then "both" else .[0] end),
                  cls: (if any(.[]; .cls == "os-pkgs") then "os-pkgs" else "lang-pkgs" end),
                  tgt: (map(.tgt) | unique | join(", "))})' > "$WORK/all.json" \
    || { echo "::endgroup::"; echo "::error::could not merge the Trivy results; failing closed"; card_row trivy "🔴" "Scan could not run (see the log)"; exit 1; }

  # BLOCKS: fixable, at gate severity; dependency-file-only findings block only when FS_SCAN=block
  FIXSEV='select(.fix != "") | select(.sev as $x | $s | index($x))'
  BLOCKS="$FIXSEV | select(.src != \"dependency file\" or \$fsb)"
  REPORTED="$FIXSEV | select(.src == \"dependency file\" and (\$fsb | not))"
  J() { jq -r --argjson s "$SEV" --argjson fsb "$FSB" "$@"; }
  CRIT_ALL="$(J '[.[] | select(.sev=="CRITICAL")] | length' "$WORK/all.json")"
  HIGH_ALL="$(J '[.[] | select(.sev=="HIGH")] | length' "$WORK/all.json")"
  GATED="$(J "[.[] | $BLOCKS] | length" "$WORK/all.json")"
  CF="$(J "[.[] | $BLOCKS | select(.sev==\"CRITICAL\")] | length" "$WORK/all.json")"
  HF="$(J "[.[] | $BLOCKS | select(.sev==\"HIGH\")] | length" "$WORK/all.json")"
  NREP="$(J "[.[] | $REPORTED] | length" "$WORK/all.json")"
  echo; echo "Scanned: $SCANNED. Counts by severity (each CVE once, from both scans):"
  { printf 'SEVERITY\tTOTAL\tFIX AVAILABLE\tIN IMAGE\tDEPENDENCY FILES ONLY\tBLOCKS?\n'
    for s in CRITICAL HIGH MEDIUM LOW UNKNOWN; do
      J --arg v "$s" '[.[] | select(.sev==$v)] as $r | [$v, ($r|length), ([$r[]|select(.fix!="")]|length),
        ([$r[]|select(.src!="dependency file")]|length), ([$r[]|select(.src=="dependency file")]|length),
        (if ($s|index($v)) then "yes (if fixable)" else "no" end)] | @tsv' "$WORK/all.json"
    done; } | table
  if [ "$GATED" -gt 0 ]; then
    echo; echo "Blocking findings (fixable $GATE):"
    J "[\"SEVERITY\",\"CVE\",\"PACKAGE\",\"INSTALLED\",\"FIXED IN\",\"FOUND IN\",\"WHERE\"], (.[] | $BLOCKS | [.sev, .id, (.pkg|.[0:34]), (.ver|.[0:22]), (.fix|.[0:30]), .src, (.tgt|.[0:50])]) | @tsv" "$WORK/all.json" | { IFS= read -r h; { echo "$h"; sort -u; } | table; }
  else
    echo; echo "No fixable $GATE vulnerabilities that block."
  fi
  if [ "$NREP" -gt 0 ]; then
    echo; echo "Report only (fixable $GATE, only in dependency files, fs-scan=$FS_SCAN):"
    J "[\"SEVERITY\",\"CVE\",\"PACKAGE\",\"INSTALLED\",\"FIXED IN\",\"WHERE\"], (.[] | $REPORTED | [.sev, .id, (.pkg|.[0:34]), (.ver|.[0:22]), (.fix|.[0:30]), (.tgt|.[0:50])]) | @tsv" "$WORK/all.json" | { IFS= read -r h; { echo "$h"; sort -u | head -30; } | table; }
  fi
  echo "::endgroup::"
  [ -n "${GITHUB_OUTPUT:-}" ] && { echo "critical_count=$CRIT_ALL" >> "$GITHUB_OUTPUT"; echo "high_count=$HIGH_ALL" >> "$GITHUB_OUTPUT"; }

  # ---- developer card: what to fix, worst first, and where it comes from
  if [ "$GATED" -gt 0 ]; then
    OSN="$(J "[.[] | $BLOCKS | select(.cls==\"os-pkgs\")] | length" "$WORK/all.json")"
    LOCKN="$(J "[.[] | $BLOCKS | select(.src==\"dependency file\")] | length" "$WORK/all.json")"
    APPN=$((GATED - OSN - LOCKN))
    EOSL="$(jq -r '.Metadata.OS // {} | if .EOSL then "\(.Family) \(.Name)" else empty end' "$IMG_JSON")"
    # card table: the first TOP rows are shown; the rest (up to MAXROWS, to stay far below GitHub's 1 MiB
    # summary limit) sit in a collapsed "and N more" section right under it, same columns.
    TOP=15; MAXROWS=500
    RUN_URL=""; [ -n "${GITHUB_RUN_ID:-}" ] && RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-$REPO}/actions/runs/${GITHUB_RUN_ID}/attempts/${GITHUB_RUN_ATTEMPT:-1}"
    LOGREF="the job log"; [ -n "$RUN_URL" ] && LOGREF="[the job log]($RUN_URL)"
    THEAD='| | CVE | Package | Installed | Fixed in | Found in |
|---|---|---|---|---|---|'
    ROWS() { # from to: card rows, worst first
      J --argjson a "$1" --argjson b "$2" "[.[] | $BLOCKS] | sort_by(if .sev==\"CRITICAL\" then 0 else 1 end, .pkg) | .[\$a:\$b][] | \"| \" + (if .sev==\"CRITICAL\" or .sev==\"HIGH\" then \"🔴 \" else \"🟡 \" end) + .sev + \" | \" + .id + \" | \" + .pkg + \" | \" + .ver + \" | \" + .fix + \" | \" + (if .src==\"dependency file\" then \"dependency file (\" + .tgt + \")\" else .src end) + \" |\"" "$WORK/all.json"
    }
    {
      echo "<details open><summary>What to fix ($GATED), worst first</summary>"; echo
      echo "$THEAD"; ROWS 0 "$TOP"
      if [ "$GATED" -gt "$TOP" ]; then
        echo; echo "<details><summary><b>▶ and $((GATED - TOP)) more: click to show</b></summary>"; echo
        echo "$THEAD"; ROWS "$TOP" "$MAXROWS"
        [ "$GATED" -gt "$MAXROWS" ] && { echo; echo "_Only the first $MAXROWS are listed here; all $GATED are in $LOGREF._"; }
        echo; echo "</details>"
      fi
      echo; echo "**Where they come from:** $OSN in operating-system packages of the base image, $APPN in app packages in the image, $LOCKN only in dependency files (packages the build downloads, for example build tools, that are not in the final image)."
      [ -n "$EOSL" ] && echo "The base image OS ($EOSL) is no longer supported: upgrade the base image, that fixes most of the OS packages."
      echo "App and dependency-file packages need a version update in the project's dependency file."
      [ "$NREP" -gt 0 ] && echo "Also $NREP fixable finding(s) only in dependency files, report only: see $LOGREF."
      [ -n "$NOTE" ] && echo "Note: $NOTE."
      echo "Full detail (every finding, all severities, and where each comes from): $LOGREF, step *Trivy Security Scan*."
      echo "</details>"
    } | card_detail trivy
    ICON="🔴"; [ "$MODE" = "block" ] || ICON="🟡"
    card_row trivy "$ICON" "$GATED to fix: $CF critical, $HF high${NOTE:+; $NOTE}"
    bad "Trivy found $GATED fixable $GATE vulnerabilities for $SERVICE ($SCANNED)"
  elif [ -n "$NOTE" ]; then
    card_row trivy "$FAILICON" "No fixable critical or high vulnerabilities in what was scanned ($SCANNED), but $NOTE"
  else
    EXTRA=""; [ "$NREP" -gt 0 ] && EXTRA=", $NREP report-only in dependency files (see the log)"
    card_row trivy "🟢" "No fixable critical or high vulnerabilities ($SCANNED)$EXTRA"
  fi
fi

# ---- 3) secrets baked into the image (off by default; Gitleaks is the secret scanner)
if [ "$IMAGE_SECRETS" != off ] && [ "$IMAGE_BUILT" = true ]; then
  echo "::group::Secrets inside the image"
  trivy image --image-src docker --scanners secret --secret-config "" --ignorefile "$IGN" \
    --timeout 15m --format json --output "$WORK/sec.json" "$IMAGE" >/dev/null 2>&1
  R=$?
  if [ "$R" -ne 0 ] || ! jq -e '.SchemaVersion' "$WORK/sec.json" >/dev/null 2>&1; then
    echo "::endgroup::"; bad "Trivy image secret scan failed to run (exit $R); failing closed"
    card_row trivy-secrets "$FAILICON" "Scan could not run (see the log)"
  else
    NS="$(jq '[.Results[]?.Secrets[]?] | length' "$WORK/sec.json")"; echo "Secrets found in the image: $NS"
    [ "$NS" -gt 0 ] && jq -r '["SEVERITY","RULE","FILE"], (.Results[]? | .Target as $t | .Secrets[]? | [.Severity, .RuleID, "\($t):\(.StartLine)"]) | @tsv' "$WORK/sec.json" | { IFS= read -r h; { echo "$h"; sort -u | head -30; } | table; }
    echo "::endgroup::"
    if [ "$NS" -gt 0 ]; then
      ICON="🔴"; [ "$IMAGE_SECRETS" = block ] || ICON="🟡"
      card_row trivy-secrets "$ICON" "$NS secret(s) inside the image. Rotate them and rebuild without them"
      if [ "$IMAGE_SECRETS" = block ]; then bad "Trivy found $NS secret(s) baked into the image; rotate them and rebuild without them"
      else echo "::warning::Trivy found $NS secret(s) in the image (report only)"; fi
    else
      card_row trivy-secrets "🟢" "No secrets inside the image"
    fi
  fi
fi

# ---- 4) configuration (report only, log only), grouped by rule so it stays short
if [ "$MISCONFIG" != off ] && [ -d "$TARGET" ]; then
  echo "::group::Configuration issues (HIGH/CRITICAL, report only)"
  trivy fs --scanners misconfig --severity HIGH,CRITICAL --ignorefile "$IGN" --timeout 10m \
    --format json --output "$WORK/mis.json" "$TARGET" >/dev/null 2>&1
  if [ "$?" -eq 0 ] && jq -e '.SchemaVersion' "$WORK/mis.json" >/dev/null 2>&1; then
    dd_keep "$WORK/mis.json" trivy-config.json
    NM="$(jq '[.Results[]?.Misconfigurations[]?] | length' "$WORK/mis.json")"
    echo "Configuration issues: $NM (grouped by rule)"
    [ "$NM" -gt 0 ] && jq -r '["SEVERITY","RULE","FILES","WHAT"], ([.Results[]? | .Target as $t | .Misconfigurations[]? | {id:.ID,sev:.Severity,t:$t,title:.Title}] | group_by(.id)[] | [.[0].sev, .[0].id, (length|tostring), (.[0].title|.[0:60])]) | @tsv' "$WORK/mis.json" | { IFS= read -r h; { echo "$h"; sort -t$'\t' -k1,1 -k3,3nr | head -15; } | table; }
  else
    echo "Trivy configuration scan did not run (report only)"
  fi
  echo "::endgroup::"
fi

# scan details for the security dashboard (newest database wins when two jobs scan the same thing)
if [ -n "${DD_REPORT_DIR:-}" ]; then
  jq -n --arg v "$(trivy --version 2>/dev/null | head -n1 | sed 's/Version: //')" --arg db "$UPDATED" --arg p "$SCAN_PATH" \
    --arg built "$IMAGE_BUILT" --arg fs "$FS_SCAN" --arg mis "$MISCONFIG" --arg ign "$(basename "$IGN")" \
    '{tool:"trivy", version:$v, db_updated:$db, scan_path:$p, image_built:($built=="true"), fs_scan:$fs, misconfig:$mis, ignore_list:$ign}' \
    > "$WORK/trivy-meta.json" 2>/dev/null && dd_keep "$WORK/trivy-meta.json" trivy-meta.json
fi

[ "$RC" -eq 0 ] && echo "Trivy: gate passed" || echo "Trivy: gate FAILED"
exit "$RC"
