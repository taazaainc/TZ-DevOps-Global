#!/usr/bin/env bash
# Tests for scripts/scan-coverage-check.sh (DataService#4647). Needs bash, jq. No network: curl is replaced by a stub
# that serves files from a fixture directory.  Run: bash tests/scan-coverage-check/run.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../../scripts/scan-coverage-check.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'STUB'
#!/usr/bin/env bash
url="${@: -1}"; key="${url#https://api.github.com/}"; key="$(printf '%s' "$key" | tr -c 'A-Za-z0-9\n' '_')"
f="$FIX/$key"; [ -f "$f" ] || { echo "stub curl: no fixture $key" >&2; exit 22; }
cat "$f"
STUB
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH" GH_TOKEN=x REPO=o/r PR_NUMBER=7 HEAD_SHA=abc API_URL=https://api.github.com

VARS='{"tp":{"changeset_path":"taxpayer-service/**"},"pay":{"changeset_path":"payment-service/**, shared/lib"},"all":{"changeset_path":"."}}'
VARS_ONLY_TP='{"tp":{"changeset_path":"taxpayer-service/**"},"pay":{"changeset_path":"payment-service/**, shared/lib"}}'
PASS=0; FAIL=0
key() { printf '%s' "$1" | tr -c 'A-Za-z0-9\n' '_'; }
prs()  { local n="$1"; shift; local out="[" s=""; for f in "$@"; do out="$out$s{\"filename\":\"$f\"}"; s=","; done; printf '%s]' "$out" > "$FIX/$(key "repos/o/r/pulls/7/files?per_page=100&page=$n")"; }
cmp_() { local before="$1"; shift; local out="{\"files\":[" s=""; for f in "$@"; do out="$out$s{\"filename\":\"$f\"}"; s=","; done; printf '%s]}' "$out" > "$FIX/$(key "repos/o/r/compare/$before...abc?per_page=100&page=1")"; }
vars() { printf '%s' "$1" > "$FIX/$(key "repos/o/r/contents/.github/workflows/variables.json?ref=abc")"; }

# t <name> <expect: 0|1> <expected-text-in-output> -- env assignments are taken from the caller's exported vars
t() {
  local name="$1" want="$2" text="$3" out rc
  out="$(bash "$SCRIPT" 2>&1)"; rc=$?
  if [ "$rc" = "$want" ] && printf '%s' "$out" | grep -qF -- "$text"; then PASS=$((PASS+1)); echo "ok   $name"
  else FAIL=$((FAIL+1)); echo "FAIL $name (rc=$rc want=$want, text='$text')"; printf '%s\n' "$out" | sed 's/^/     | /'; fi
}
fresh() { FIX="$TMP/fix.$RANDOM"; mkdir -p "$FIX"; export FIX; EVENT_NAME=pull_request ACTION=opened BEFORE="" SERVICES='[]'; export EVENT_NAME ACTION BEFORE SERVICES; }

fresh; SERVICES=''                           ; t "empty input (change check skipped/cancelled/failed)" 1 "did not complete"
fresh; SERVICES='null'                       ; t "input is not an array" 1 "not a JSON array"
fresh; SERVICES='{"a":1}'                    ; t "input is an object" 1 "not a JSON array"
fresh; SERVICES='[{"name":"tp"}]'            ; t "services scanned: nothing to cross-check" 0 "no coverage check needed"
fresh; EVENT_NAME=push                       ; t "[] on a push event" 0 "nothing to cross-check"
fresh; prs 1 README.md docs/a.md; vars "$VARS_ONLY_TP" ; t "PR without service files" 0 "touch no service"
fresh; prs 1 README.md taxpayer-service/src/A.java; vars "$VARS_ONLY_TP" ; t "PR changes taxpayer-service but list is []" 1 "tp (taxpayer-service/src/A.java)"
fresh; prs 1 payment-service/x/y.java; vars "$VARS_ONLY_TP" ; t "second changeset_path with spaces/commas" 1 "pay (payment-service/x/y.java)"
fresh; prs 1 shared/lib/util.java; vars "$VARS_ONLY_TP" ; t "plain directory pathspec matches below it" 1 "pay (shared/lib/util.java)"
fresh; prs 1 shared/libs/util.java; vars "$VARS_ONLY_TP" ; t "sibling dir with same prefix does not match" 0 "touch no service"
fresh; prs 1 README.md; vars "$VARS" ; t "changeset_path '.' matches any file" 1 "all (README.md)"
fresh; prs 1; vars "$VARS_ONLY_TP" ; t "PR with no files" 0 "no changed files"
fresh; ACTION=synchronize BEFORE=b1; cmp_ b1 docs/a.md; prs 1 taxpayer-service/A.java; vars "$VARS_ONLY_TP" ; t "synchronize: docs-only push stays green even if PR has service files" 0 "this push"
fresh; ACTION=synchronize BEFORE=b1; cmp_ b1 taxpayer-service/B.java; vars "$VARS_ONLY_TP" ; t "synchronize: push touches a service but list is []" 1 "tp (taxpayer-service/B.java)"
fresh; ACTION=synchronize BEFORE=b1; prs 1 taxpayer-service/A.java; vars "$VARS_ONLY_TP" ; t "synchronize: push range unreadable -> whole PR" 1 "using every file in the PR"
fresh; ACTION=synchronize BEFORE=0000000000000000000000000000000000000000; prs 1 taxpayer-service/A.java; vars "$VARS_ONLY_TP" ; t "synchronize with zero BEFORE -> whole PR" 1 "every file in PR #7"
fresh; vars "$VARS_ONLY_TP"                  ; t "PR file list unreadable (API error)" 1 "Cannot list the files"
fresh; prs 1 taxpayer-service/A.java         ; t "variables.json unreadable" 1 "Cannot read .github/workflows/variables.json"
fresh; prs 1 taxpayer-service/A.java; vars 'not json'; t "variables.json not JSON" 1 "not a JSON object"
fresh; PR_NUMBER=; export PR_NUMBER; t "PR number missing" 1 "is missing"; PR_NUMBER=7; export PR_NUMBER
fresh; files=(); for i in $(seq 1 100); do files+=("docs/f$i.md"); done; prs 1 "${files[@]}"; prs 2 taxpayer-service/Z.java; vars "$VARS_ONLY_TP" ; t "second page of PR files is read" 1 "tp (taxpayer-service/Z.java)"

echo; echo "passed=$PASS failed=$FAIL"; [ "$FAIL" = 0 ]
