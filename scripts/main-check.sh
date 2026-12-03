#!/usr/bin/env bash
#
# Checks that this folder can take a test version: it has a main branch, and no uncommitted changes, because pin.sh writes each test version in this folder. It changes nothing.
# pin.sh runs it before each pin: in a clean folder it pins here and runs the pipeline, and otherwise it pins through a worktree and leaves the pipeline blocked, with this script's reason.
#
# Use it as: ./scripts/main-check.sh
# Its script conventions are in SCRIPTS.md.

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the repo folder, one up from the folder this script lives in, so it works from any folder, such as an app's pipeline.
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
