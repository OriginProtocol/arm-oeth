#!/usr/bin/env bash
# Usage: parallel.sh NAME COMMAND [NAME COMMAND ...]
#
# Runs every COMMAND at the same time (each with `bash -eo pipefail -c`), with its output in its own log file so the
# outputs never mix. Then, in the order given, prints each log in its own group with its exit code and time, and an
# ::error:: for each command that failed. Exits 1 if any command failed.
#
# Environment variables set in a COMMAND (`FOUNDRY_PROFILE=lite forge test ...`) apply to that command only.
# If the step is cancelled or times out (SIGINT/SIGTERM), the output so far of every command is printed first; the
# runner then stops the commands.
set -uo pipefail

if [ $# -eq 0 ] || [ $(( $# % 2 )) -ne 0 ]; then
  echo "usage: parallel.sh NAME COMMAND [NAME COMMAND ...]" >&2
  exit 2
fi

logs=$(mktemp -d "${RUNNER_TEMP:-/tmp}/parallel.XXXXXX") || exit 2
names=()
pids=()
printed=0
# On a stop, print what the commands not reported yet have written so far.
on_stop() {
  for (( j = printed; j < ${#names[@]}; j++ )); do
    echo "::group::${names[$j]} (stopped)"
    cat "$logs/$j.log" 2>/dev/null
    echo "::endgroup::"
  done
  exit 1
}
trap on_stop INT TERM

while [ $# -gt 0 ]; do
  i=${#names[@]}
  names+=("$1")
  # The subshell records how long its command took; `wait` below gives its exit code.
  (
    SECONDS=0
    bash -eo pipefail -c "$2" > "$logs/$i.log" 2>&1 < /dev/null
    code=$?
    echo "$SECONDS" > "$logs/$i.time"
    exit "$code"
  ) &
  pids+=("$!")
  shift 2
done

failed=0
for i in "${!names[@]}"; do
  code=0
  wait "${pids[$i]}" || code=$?
  time=$(cat "$logs/$i.time" 2>/dev/null || echo '?')
  echo "::group::${names[$i]} (exit code $code, ${time}s)"
  cat "$logs/$i.log"
  echo "::endgroup::"
  if [ "$code" -ne 0 ]; then
    echo "::error::${names[$i]} failed (exit code $code)"
    failed=1
  fi
  printed=$(( i + 1 ))
done
exit "$failed"
