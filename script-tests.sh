#!/usr/bin/env bash
# Runs the script tests in script-tests/ with bats, which comes as git submodules. It shows only a summary and the failed tests, each with why it failed. A copy without the submodules skips the tests with a warning, and passes.
# Use it as: ./script-tests.sh
# To see every test, pass bats' own options, such as: ./script-tests.sh --formatter tap

cd "$(dirname "$0")" || exit 1

bats="script-tests/bats/bin/bats"
helpers=(script-tests/test_helper/bats-support/load.bash script-tests/test_helper/bats-assert/load.bash)

# "-x" is true when bats is there and can run, and "-f" when a helper file is there.
if ! [ -x "$bats" ] || ! [ -f "${helpers[0]}" ] || ! [ -f "${helpers[1]}" ]; then
  echo "WARNING: the script tests were skipped, because bats is missing. Fetch it with \"git submodule update --init\" to turn them on." >&2
  exit 0
fi

# Options given by hand go straight to bats, with its full output.
[ $# -eq 0 ] || exec "$bats" "$@" script-tests

# Bats writes TAP: one "ok" or "not ok" line per test, and a failed test's reasons on the "#" lines after it.
output=$("$bats" --formatter tap script-tests 2>&1)
result=$?
passed=$(grep -c '^ok ' <<< "$output")
failed=$(grep -c '^not ok ' <<< "$output")

# A run that failed without any failed test, such as a broken test file, shows everything, so the cause isn't hidden.
if [ "$result" -ne 0 ] && [ "$failed" -eq 0 ]; then
  echo "$output"
else
  awk '/^not ok /{show=1; print; next} /^ok /{show=0; next} show && /^#/' <<< "$output"
fi

echo "Script tests: $passed passed, $failed failed."
exit "$result"
