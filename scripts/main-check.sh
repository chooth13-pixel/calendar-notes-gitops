#!/usr/bin/env bash
# Use it as: ./scripts/main-check.sh

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

has_main() {
  git rev-parse --verify --quiet refs/heads/main > /dev/null && return 0
  echo "calendar-notes-gitops has no main branch."
  return 1
}

is_clean() {
  [ -z "$(git status --porcelain)" ] && return 0
  echo "calendar-notes-gitops has uncommitted changes. Commit or remove them first."
  return 1
}

has_main && is_clean
