#!/bin/bash
# Starts the jobs of a run again when GitHub had no computer for them:
#   release/keep-going.sh RUN
# GitHub gives such a job up after 15 minutes. A job that had a computer and
# failed ends this, and so does a run that somebody or a newer push cancelled.
# It needs gh, and GITHUB_REPOSITORY as OWNER/NAME.
set -euo pipefail
run=repos/${GITHUB_REPOSITORY:?}/actions/runs/${1:?which run?}
pause=${PAUSE:-30}

while :; do
  state=$(gh api "$run" --jq '"\(.status) \(.conclusion) \(.run_attempt)"') || state=
  case "$state" in
    "completed success "*) echo "the run is through"; exit 0 ;;
    "completed cancelled "*) echo "the run was cancelled"; exit 0 ;;
    "completed "*)
      attempt=${state##* }
      jobs=$(gh api "$run/jobs?per_page=100" --jq \
        '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped")
          | "\(if .conclusion == "cancelled" and (.runner_name // "") == "" then "waited" else "failed" end) \(.name)"') || jobs=
      if [ -n "$jobs" ]; then
        ! grep '^failed' <<< "$jobs" || { echo "::error::A job failed on its computer."; exit 1; }
        [ "$attempt" -lt 60 ] || { echo "::error::No computer in $attempt attempts."; exit 1; }
        echo "$(date -u +%H:%M) no computer, attempt $attempt: $jobs"
        gh api -X POST "$run/rerun-failed-jobs" > /dev/null || :
      fi
      ;;
  esac
  sleep "$pause"
done
