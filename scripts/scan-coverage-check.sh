#!/usr/bin/env bash
# Scan Summary guard (DataService#4647).
#
# `Scan Summary` used to go green whenever no service was scanned. That is right for a PR that touches no
# service, and wrong when the change check did not run, did not finish, or measured the wrong range (for
# example a PR that merged before check-for-changes ran, so merge-base..HEAD was empty).
#
# This script decides whether "nothing was scanned" is believable. It fails when:
#   1. changed_services is not a JSON array (the change check did not produce a result), or
#   2. changed_services is [] on a pull_request, but the PR changed files under a service's changeset_path.
#
# The changed files are read from the GitHub API for the same range check-for-changes diffs:
#   pull_request / synchronize  -> compare BEFORE...HEAD (the commits in this push)
#   otherwise (opened, reopened, force-push) -> every file in the PR
# so a docs-only follow-up push to a PR that already had service changes stays green, as it does today.
#
# Environment:
#   SERVICES      changed_services input (JSON)
#   VARS_PATH     variables.json path in the caller repo (default .github/workflows/variables.json)
#   GH_TOKEN      token for api.github.com
#   REPO          owner/name of the caller repo
#   EVENT_NAME    github.event_name
#   ACTION        github.event.action (pull_request only)
#   PR_NUMBER     github.event.pull_request.number (pull_request only)
#   BEFORE        github.event.before (synchronize only; may be empty)
#   HEAD_SHA      github.event.pull_request.head.sha
#   API_URL       default https://api.github.com
# Exit 0: nothing is missing. Exit 1: Scan Summary must be red.
set -euo pipefail

SERVICES="${SERVICES:-}"
VARS_PATH="${VARS_PATH:-.github/workflows/variables.json}"
API_URL="${API_URL:-https://api.github.com}"
ZERO_SHA="0000000000000000000000000000000000000000"

fail() { echo "::error title=Scan Summary::$*"; exit 1; }

# 1. The change check must have produced an array. '' means it was skipped, cancelled or failed.
if ! printf '%s' "$SERVICES" | jq -e 'type == "array"' >/dev/null 2>&1; then
  fail "changed_services is empty or not a JSON array, so the change check did not complete. Nothing was scanned; re-run the workflow."
fi

# 2. Services were passed: the scan jobs and the summary decide the result.
if printf '%s' "$SERVICES" | jq -e 'length > 0' >/dev/null; then
  echo "Services were scanned; no coverage check needed."
  exit 0
fi

# 3. [] is only believable if the PR really touches no service. Only pull requests can be checked.
if [ "$EVENT_NAME" != "pull_request" ]; then
  echo "Event is '$EVENT_NAME', not a pull request: nothing to cross-check."
  exit 0
fi
[ -n "${PR_NUMBER:-}" ] && [ -n "${REPO:-}" ] && [ -n "${HEAD_SHA:-}" ] \
  || fail "Cannot cross-check the empty scan list: REPO, PR_NUMBER or HEAD_SHA is missing."

api() { # api <path-and-query> ; raw body on stdout; retried; fails on HTTP errors
  curl -fsS --retry 3 --retry-delay 2 -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: ${ACCEPT:-application/vnd.github+json}" "$API_URL/$1"
}

changed_files() { # prints one path per line; returns non-zero when the list cannot be read
  local page=1 n body url="$1" sep="?"
  case "$url" in *\?*) sep="&" ;; esac
  while :; do
    body=$(api "${url}${sep}per_page=100&page=$page") || return 1
    if [ "$url" != "${url#repos/*/compare/}" ]; then
      printf '%s' "$body" | jq -r '.files[]?.filename'
      n=$(printf '%s' "$body" | jq '.files | length')
    else
      printf '%s' "$body" | jq -r '.[].filename'
      n=$(printf '%s' "$body" | jq 'length')
    fi
    [ "$n" -lt 100 ] && break
    page=$((page + 1))
    [ "$page" -gt 40 ] && return 1   # 4000 files: more than the API will list; do not guess
  done
}

FILES=""
if [ "${ACTION:-}" = "synchronize" ] && [ -n "${BEFORE:-}" ] && [ "$BEFORE" != "$ZERO_SHA" ]; then
  if FILES=$(changed_files "repos/$REPO/compare/$BEFORE...$HEAD_SHA"); then
    echo "Range: $BEFORE...$HEAD_SHA (this push)"
  else
    FILES=""
    echo "Push range not readable (force push?); using every file in the PR."
    FILES=$(changed_files "repos/$REPO/pulls/$PR_NUMBER/files") \
      || fail "Cannot list the files of PR #$PR_NUMBER, so an empty scan list cannot be verified. Re-run the workflow."
  fi
else
  echo "Range: every file in PR #$PR_NUMBER"
  FILES=$(changed_files "repos/$REPO/pulls/$PR_NUMBER/files") \
    || fail "Cannot list the files of PR #$PR_NUMBER, so an empty scan list cannot be verified. Re-run the workflow."
fi

if [ -z "$FILES" ]; then
  echo "The range has no changed files: nothing to scan."
  exit 0
fi

VARS=$(ACCEPT="application/vnd.github.raw" api "repos/$REPO/contents/$VARS_PATH?ref=$HEAD_SHA") \
  || fail "Cannot read $VARS_PATH at $HEAD_SHA, so an empty scan list cannot be verified."
printf '%s' "$VARS" | jq -e 'type == "object"' >/dev/null 2>&1 \
  || fail "$VARS_PATH is not a JSON object, so an empty scan list cannot be verified."

# Same matching as `git diff -- <pathspec>` in check-for-changes: `*` crosses `/`, a plain directory matches
# everything under it, `.` matches everything.
matches() { # matches <file> <comma-separated pathspecs>
  local f="$1" p IFS=','
  for p in $2; do
    p=$(printf '%s' "$p" | xargs)
    [ -z "$p" ] && continue
    [ "$p" = "." ] && return 0
    # shellcheck disable=SC2053
    if [[ "$f" == $p || "$f" == "${p%/}"/* ]]; then return 0; fi
  done
  return 1
}

MISSED=""
while IFS= read -r svc; do
  [ -z "$svc" ] && continue
  paths=$(printf '%s' "$VARS" | jq -r --arg s "$svc" '.[$s].changeset_path // ""')
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    if matches "$f" "$paths"; then MISSED="${MISSED}${svc} (${f})"$'\n'; break; fi
  done <<< "$FILES"
done < <(printf '%s' "$VARS" | jq -r 'keys[]')

if [ -n "$MISSED" ]; then
  echo "Changed files match these services, but no scan was queued for them:"
  printf '%s' "$MISSED" | sed 's/^/  - /'
  fail "The change check reported no changed services, but this PR changes files under a service's changeset_path. Nothing was scanned. Re-run the workflow."
fi

echo "The changed files touch no service's changeset_path: nothing to scan."
