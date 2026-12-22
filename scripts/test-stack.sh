#!/usr/bin/env bash
# Use it as: PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/test-stack.sh <command> <arguments>

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

readonly kubectl="${KUBECTL:-kubectl}"

# Reason: the default login can change the real stack, so there is no fallback to it.
if [ -z "${PIPELINE_KUBECONFIG:-}" ]; then
  echo "PIPELINE_KUBECONFIG is not set. Name the pipelines' key file in it (made by calendar-notes-infra; see README, Pipeline)." >&2
  exit 2
fi
readonly kubeconfig="$PIPELINE_KUBECONFIG"

# Reason: this machine's own trust store may not be one that curl reads, so the address check trusts the certificate itself.
if [ -z "${PIPELINE_CERTIFICATE:-}" ]; then
  echo "PIPELINE_CERTIFICATE is not set. Name the https certificate in it (calendar-notes.crt, never its key; see README, Pipeline)." >&2
  exit 2
fi
readonly certificate="$PIPELINE_CERTIFICATE"

readonly context="kind-calendar-notes"

readonly test_address="https://localhost:8081"

kube() {
  "$kubectl" --kubeconfig "$kubeconfig" --context "$context" "$@"
}

check_address() {
  [ "$(curl -s --cacert "$certificate" -o /dev/null -w '%{http_code}' "$test_address")" = 200 ]
}

# Reason: the cluster says the apps are up a few seconds before the address reaches them, so a command started straight away would fail.
wait_for_address() {
  for _ in $(seq 1 30); do
    check_address && return 0
    sleep 1
  done
  echo "No answer at $test_address after 30 seconds."
  return 1
}

create_stack() {
  kube apply -k test || return 1
  kube -n calendar-notes-test wait --for=condition=Available deployment --all --timeout=2m || return 1
  wait_for_address
}

wipe_stack() {
  echo "--- Wipe the test stack"
  kube delete -k test --ignore-not-found --wait
}

run_in_stack() {
  echo "--- Create the test stack"
  # Reason: 3 means the test stack could not be made, so pipeline.sh doesn't mark the version as failed.
  create_stack || return 3
  echo "--- Run: $*"
  "$@"
}

if [ $# -eq 0 ]; then
  echo "Use it as: PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt $0 <command> <arguments>" >&2
  exit 2
fi

# Reason: 3 means the test stack could not be wiped, which is not a failure of the command.
wipe_stack || exit 3
# Reason: the wipe runs on EXIT, so it runs however the script ends, and the script still ends with the command's own result.
trap wipe_stack EXIT
# Reason: without "trap ... INT", a command that catches Ctrl-C and exits on its own would let the script carry on.
trap 'exit 130' INT
run_in_stack "$@"
