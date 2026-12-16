#!/usr/bin/env bash
#
# Checks that this folder can take a test version: it has a main branch, and no uncommitted changes, because pin.sh writes each test version in this folder. It changes nothing.
# pin.sh runs it before each pin, and refuses the pin with this script's reason when it fails. pin.sh --check runs only this script, so an app's pipeline can ask before it builds anything.
#
# Use it as: ./scripts/main-check.sh
# Its script conventions are in SCRIPTS.md.

set -uo pipefail

# Reason: moving to the repo folder, one up from the folder this script lives in, makes it work from any folder, such as an app's pipeline.
cd "$(dirname "$0")/.." || exit 1

# has_main: fails when this repo has no main branch.
has_main() {
  git rev-parse --verify --quiet refs/heads/main > /dev/null && return 0
  echo "calendar-notes-gitops has no main branch."
  return 1
}

# is_clean: fails when this folder has uncommitted changes, because the test version is written in it.
is_clean() {
  [ -z "$(git status --porcelain)" ] && return 0
  echo "calendar-notes-gitops has uncommitted changes. Commit or remove them first."
  return 1
}

has_main && is_clean
