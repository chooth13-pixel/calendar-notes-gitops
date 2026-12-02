#!/usr/bin/env bash
#
# Runs one command inside a fresh, throwaway test stack.
#
#   PIPELINE_KUBECONFIG=<key-file> ./scripts/test-stack.sh <command> <arguments>
#
# 1. Wipes any test stack left over from an earlier run that was killed.
# 2. Creates the test stack and waits for every app in it to be up.
# 3. Runs the command.
# 4. Wipes the test stack, always: pass, fail or Ctrl-C.
# It ends with the command's own result, so the caller sees whether the command passed.
# When the test stack cannot be wiped or created, it ends with 3 instead, so the caller can tell that apart from a failing command.
#
# It uses the pipelines' own login, which can only reach the test namespace (set up by calendar-notes-infra).
# The test namespace itself stays; only the stack inside it (test/) is created and wiped.

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the repo folder, one up from the folder this script lives in, so "test" always means this repo's test/ folder.
cd "$(dirname "$0")/.."

# The kubectl to use. KUBECTL can name another one, such as a copy that is not on the PATH.
readonly kubectl="${KUBECTL:-kubectl}"

# The pipelines' key file, made by calendar-notes-infra. There is no fallback to the default login,
# because that login can change the real stack.
if [ -z "${PIPELINE_KUBECONFIG:-}" ]; then
  echo "PIPELINE_KUBECONFIG is not set. Name the pipelines' key file in it (made by calendar-notes-infra; see README, Pipeline)." >&2
  exit 2
fi
readonly kubeconfig="$PIPELINE_KUBECONFIG"

# Always this project's cluster, as named in the key file.
readonly context="kind-calendar-notes"

# The test stack's address on this machine. Node port 30081 is mapped to it by the cluster that calendar-notes-infra builds.
readonly test_address="http://localhost:8081"

# kube: runs kubectl with the pipelines' key file and this project's cluster.
kube() {
  "$kubectl" --kubeconfig "$kubeconfig" --context "$context" "$@"
}

# check_address: succeeds when the test address answers with 200 (OK).
check_address() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$test_address")" = 200 ]
}

# wait_for_address: tries the test address once a second, for up to 30 seconds.
# The cluster says the apps are up a few seconds before the address reaches them, so a command started straight away would fail.
wait_for_address() {
  local try
  for try in $(seq 1 30); do
    check_address && return 0
    sleep 1
  done
  echo "No answer at $test_address after 30 seconds."
  return 1
}

# create_stack: creates the test stack, waits up to 2 minutes for every deployment in the test namespace to be up, whichever apps it holds, then waits for its address to answer.
create_stack() {
  kube apply -k test || return 1
  kube -n calendar-notes-test wait --for=condition=Available deployment --all --timeout=2m || return 1
  wait_for_address
}

# wipe_stack: removes the test stack, and waits until it is gone. The test namespace stays.
# "--ignore-not-found" makes it succeed quietly when there is nothing to wipe.
wipe_stack() {
  echo "--- Wipe the test stack"
  kube delete -k test --ignore-not-found --wait
}

# run_in_stack: creates the test stack, then runs the command in it.
# "$@" is the command and its arguments, each kept as one word.
# Use it as: run_in_stack <command> <arguments>
run_in_stack() {
  echo "--- Create the test stack"
  create_stack || return 3
  # $* is $@ in one string
  echo "--- Run: $*"
  "$@"
}

# "$#" is the number of arguments the script was given. With none, there is no command to run,
# and running nothing would count as a pass, so the script stops here instead.
if [ $# -eq 0 ]; then
  echo "Use it as: PIPELINE_KUBECONFIG=<key-file> $0 <command> <arguments>" >&2
  exit 2
fi

wipe_stack || exit 3
# "trap ... EXIT" runs the wipe whenever this script ends, however it ends.
# The script then ends with the command's own result.
trap wipe_stack EXIT
# "trap ... INT" ends the script on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C, even when that command catches Ctrl-C and exits on its own. The wipe still runs, because the script ends through EXIT.
trap 'exit 130' INT
run_in_stack "$@"
