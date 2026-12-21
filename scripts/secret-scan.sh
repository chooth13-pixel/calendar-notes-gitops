#!/usr/bin/env bash
# Scans every commit in the current branch's history for keys, tokens and passwords with gitleaks, so a secret deleted in a later commit is still found. It fails when a commit holds one, and shows these for each finding, with the secret itself hidden:
# - the commit
# - the file
# - the line
# - the rule
# When gitleaks is missing, it skips with a warning and passes, unless REQUIRE_GITLEAKS is 1, as every pipeline sets it: then it fails.
# Use it as: ./scripts/secret-scan.sh
# In a pipeline, use it as: REQUIRE_GITLEAKS=1 ./scripts/secret-scan.sh
# Name gitleaks in GITLEAKS when it is not on the PATH.

cd "$(dirname "$0")/.." || exit 1

trap 'exit 130' INT

readonly gitleaks="${GITLEAKS:-gitleaks}"

if ! command -v "$gitleaks" > /dev/null; then
  echo "gitleaks was not found at \"$gitleaks\". Install it, or name it in GITLEAKS (see README.md, Pipeline)." >&2
  [ "${REQUIRE_GITLEAKS:-}" != 1 ] || exit 1
  echo "WARNING: the secret scan was skipped. Install gitleaks to turn it on." >&2
  exit 0
fi

exec "$gitleaks" git --no-banner --redact --verbose --log-opts=HEAD .
