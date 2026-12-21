#!/usr/bin/env bash
# Runs the script tests in scripts/tests/ with bats, which comes as git submodules. For each test file, it shows a summary line with its passed and failed counts, followed by its failed tests, each with why it failed; last comes the total. A copy without the submodules skips the tests with a warning, and passes, unless REQUIRE_BATS is 1, as every pipeline sets it: then it fails.
# Use it as: ./scripts/script-tests.sh
# In a pipeline, use it as: REQUIRE_BATS=1 ./scripts/script-tests.sh
# To see every test, pass bats' own options, such as: ./scripts/script-tests.sh --formatter tap

cd "$(dirname "$0")/.." || exit 1

# Reason: "trap ... INT" ends the run on Ctrl-C as soon as the command running then returns, with 130, even when bats catches Ctrl-C and exits on its own, which would otherwise go on to the next test file.
trap 'exit 130' INT

readonly tests="scripts/tests"
readonly bats="$tests/bats/bin/bats"
readonly helpers=("$tests/test_helper/bats-support/load.bash" "$tests/test_helper/bats-assert/load.bash")

if ! [ -x "$bats" ] || ! [ -f "${helpers[0]}" ] || ! [ -f "${helpers[1]}" ]; then
  # Reason: a pipeline that skipped them would pass with its own scripts untested.
  if [ "${REQUIRE_BATS:-}" = 1 ]; then
    echo "ERROR: the script tests can't run, because bats is missing. Fetch it with \"git submodule update --init\"." >&2
    exit 1
  fi
  echo "WARNING: the script tests were skipped, because bats is missing. Fetch it with \"git submodule update --init\" to turn them on." >&2
  exit 0
fi

[ $# -eq 0 ] || exec "$bats" "$@" "$tests"

result=0
total_passed=0
total_failed=0

# Bats writes TAP: one "ok" or "not ok" line per test, and a failed test's reasons on the "#" lines after it.
# Reason: each test file runs on its own, so it gets its own counts.
for file in "$tests"/*.bats; do
  output=$("$bats" --formatter tap "$file" 2>&1)
  file_result=$?
  # Reason: bats names a file by its full path in some errors, such as a broken test file, so the project folder is cut off to keep paths local.
  output=${output//"$PWD/"/}
  passed=$(grep -c '^ok ' <<< "$output")
  failed=$(grep -c '^not ok ' <<< "$output")
  printf '\n%s' "$file: $passed passed, $failed failed."
  total_passed=$((total_passed + passed))
  total_failed=$((total_failed + failed))

  # Reason: a failed file's failed tests follow its summary line, indented by one space, with a blank line before each.
  if [ "$file_result" -ne 0 ]; then
    echo
    result=1
    awk '/^not ok /{show=1; print ""; print " " $0; next} /^ok /{show=0; next} show && /^#/{print " " $0}' <<< "$output"
  fi
done

printf '\n\n%s\n' "Total tests: $total_passed passed, $total_failed failed."
exit "$result"
