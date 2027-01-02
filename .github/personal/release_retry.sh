#!/usr/bin/env bash
# Re-runs a TestFlight release whose job was never picked up by a GitHub-hosted runner.
#
# GitHub cancels such a job after about 15 minutes without running any step, so the release
# workflow can't notify about it. Real build or test failures are left alone.
#
# Environment: GH_TOKEN, GH_REPO, RUN_ID, and optionally MAX_RETRIES, RETRY_DELAY, POLL_INTERVAL (seconds).
# Writes `exhausted=true` to GITHUB_OUTPUT when every retry ended without a runner.

set -euo pipefail

MAX_RETRIES=${MAX_RETRIES:-3}
RETRY_DELAY=${RETRY_DELAY:-1800}
POLL_INTERVAL=${POLL_INTERVAL:-60}
WORKFLOW=personal-release.yml
JOB=release

# prints "<status> <conclusion> <step count> <job id>" of the release job in the given attempt
release_job() {
  gh api "repos/$GH_REPO/actions/runs/$RUN_ID/attempts/$1/jobs" \
    -q ".jobs[] | select(.name == \"$JOB\") | \"\(.status) \(.conclusion) \(.steps | length) \(.id)\""
}

# succeeds if the given job was given up on because no runner acquired it
is_unacquired() {
  local messages
  messages=$(gh api "repos/$GH_REPO/check-runs/$1/annotations" -q '.[].message')
  [[ "$messages" == *"not acquired by Runner"* ]]
}

# succeeds if no newer release run exists, so a retry can't ship an outdated build
is_latest_run() {
  local latest
  latest=$(gh api "repos/$GH_REPO/actions/workflows/$WORKFLOW/runs?branch=main&per_page=1" -q '.workflow_runs[0].id')
  [ "$latest" = "$RUN_ID" ]
}

# waits until the release job of the given attempt got a runner (returns 0) or was given up on (returns 1)
wait_for_runner() {
  local job status conclusion steps id
  while true; do
    # the attempt may not be listed right after the re-run, and single requests may fail
    job=$(release_job "$1" || true)
    if [ -n "$job" ]; then
      read -r status conclusion steps id <<< "$job"
      if [ "$steps" -gt 0 ] || [ "$status" = in_progress ]; then
        return 0
      fi
      if [ "$status" = completed ]; then
        if is_unacquired "$id"; then
          return 1
        fi
        echo "Release job ended as $conclusion for another reason, not retrying"
        exit 0
      fi
    fi
    sleep "$POLL_INTERVAL"
  done
}

attempt=$(gh api "repos/$GH_REPO/actions/runs/$RUN_ID" -q .run_attempt)
if wait_for_runner "$attempt"; then
  echo "Release job had a runner, nothing to retry"
  exit 0
fi

for ((retry = 1; retry <= MAX_RETRIES; retry++)); do
  echo "No runner picked up attempt $attempt, retry $retry/$MAX_RETRIES in $((RETRY_DELAY / 60)) minutes"
  sleep "$RETRY_DELAY"
  if ! is_latest_run; then
    echo "A newer release run exists, leaving the release to it"
    exit 0
  fi
  gh run rerun "$RUN_ID"
  attempt=$((attempt + 1))
  if wait_for_runner "$attempt"; then
    echo "Attempt $attempt got a runner"
    exit 0
  fi
done

echo "::error::No runner available after $MAX_RETRIES retries"
echo "exhausted=true" >> "$GITHUB_OUTPUT"
