#!/usr/bin/env bash
# Use it as: ./scripts/secret-scan.sh
# In a pipeline, use it as: REQUIRE_GITLEAKS=1 ./scripts/secret-scan.sh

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
