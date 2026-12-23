#!/usr/bin/env bash
# Keeps a copy of a finished scan report for the security dashboard. Sourced by the scan scripts.
# Active only when the workflow set DD_REPORT_DIR (pull requests, unless the variable DD_REPORTS is "off").
# Call it only after the tool ran correctly: a report that is missing means "not scanned", never "nothing found".
# It never changes the scan result: every error is ignored.
dd_keep() { # source-file report-name
  [ -n "${DD_REPORT_DIR:-}" ] || return 0
  { mkdir -p "$DD_REPORT_DIR/raw" && cp "$1" "$DD_REPORT_DIR/raw/$2"; } 2>/dev/null || true
  return 0
}
