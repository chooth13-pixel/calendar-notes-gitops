#!/usr/bin/env bash
#
# Runs one command inside a fresh, throwaway test stack.
#
#   ./test-stack.sh <command> <arguments>
#
# 1. Wipes any test area left over from an earlier run that was killed.
# 2. Creates the test area and waits for the web app to be up.
# 3. Runs the command.
# 4. Wipes the test area, always: pass, fail or Ctrl-C.
# It ends with the command's own result, so the caller sees whether the command passed.
#
# It only ever touches the test area (test/), never the real stack (prod/).

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the folder this script lives in, so "test" always means this repo's test/ folder.
cd "$(dirname "$0")"

# The kubectl to use. KUBECTL can name another one, such as a copy that is not on the PATH.
readonly kubectl="${KUBECTL:-kubectl}"

# Always this project's cluster, even when the default kubectl context points at another one.
readonly context="kind-reminder"

# The test area's address on this machine. Node port 30081 is mapped to it in cluster/kind-config.yaml.
readonly test_address="http://localhost:8081"

# check_address: succeeds when the test address answers with 200 (OK).
check_address() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$test_address")" = 200 ]
}

# wait_for_address: tries the test address once a second, for up to 30 seconds.
# The cluster says the web app is up a few seconds before the address reaches it, so a command started straight away would fail.
wait_for_address() {
  local try
  for try in $(seq 1 30); do
    check_address && return 0
    sleep 1
  done
  echo "No answer at $test_address after 30 seconds."
  return 1
}

# create_stack: creates the test area, waits up to 2 minutes for the web app to be up, then waits for its address to answer.
create_stack() {
  "$kubectl" --context "$context" apply -k test || return 1
  "$kubectl" --context "$context" -n reminder-test rollout status deployment/reminder-web --timeout=2m || return 1
  wait_for_address
}

# wipe_stack: removes the test area and everything in it, and waits until it is gone.
# "--ignore-not-found" makes it succeed quietly when there is nothing to wipe.
wipe_stack() {
  echo "--- Wipe the test area"
  "$kubectl" --context "$context" delete -k test --ignore-not-found --wait
}

# run_in_stack: creates the test area, then runs the command in it.
# "$@" is the command and its arguments, each kept as one word.
# Use it as: run_in_stack <command> <arguments>
run_in_stack() {
  echo "--- Create the test area"
  create_stack || return 1
  # $* is $@ in one string
  echo "--- Run: $*"
  "$@"
}

# "$#" is the number of arguments the script was given. With none, there is no command to run,
# and running nothing would count as a pass, so the script stops here instead.
if [ $# -eq 0 ]; then
  echo "Use it as: $0 <command> <arguments>" >&2
  exit 2
fi

wipe_stack || exit 1
# "trap ... EXIT" runs the wipe whenever this script ends, however it ends.
# The script then ends with the command's own result.
trap wipe_stack EXIT
run_in_stack "$@"
