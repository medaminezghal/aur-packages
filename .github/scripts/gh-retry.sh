#!/usr/bin/env bash
# Run gh, trying again until it works when the error is GitHub's or the network's
# (HTTP 5xx, rate limit, timeout...). There is no limit but the job's own timeout.
# An error that trying again can't fix (not found, no permission...) is returned at once,
# and one that is not known is tried 5 times.
#
# Usage: gh-retry.sh <gh arguments>...
set -uo pipefail

temporary='HTTP (408|429|5[0-9][0-9])|rate limit|abuse detection|[Tt]ime(d )?-?out|deadline exceeded|[Cc]onnection (reset|refused|closed)|broken pipe|EOF|TLS|dial tcp|no such host|network is unreachable|error connecting|stream error|GOAWAY|[Ss]omething went wrong|(server|internal) error|Bad Gateway|Service Unavailable'
permanent='HTTP (400|401|403|404|410)|not found|no assets|no (valid )?artifact'

out=$(mktemp)
err=$(mktemp)
trap 'rm -f "$out" "$err"' EXIT

delay=5
unknown=0
while true; do
  # Keep the output until gh succeeds, so a failed try prints none of it.
  gh "$@" > "$out" 2> "$err"
  status=$?
  cat "$err" >&2
  if (( status == 0 )); then
    cat "$out"
    exit 0
  fi
  if ! grep -qE "$temporary" "$err"; then
    unknown=$((unknown + 1))
    if grep -qE "$permanent" "$err" || (( unknown == 5 )); then
      exit "$status"
    fi
  fi
  echo "gh ${*:1:2} failed, trying again in $delay seconds..." >&2
  sleep "$delay"
  delay=$((delay < 30 ? delay * 2 : 60))
done
