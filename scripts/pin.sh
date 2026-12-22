#!/usr/bin/env bash
# Use it as: ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
# Or as:     ./scripts/pin.sh --check

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

# Reason: a setting may be written with a leading ~, which "--type=path" turns into the home folder.
readonly kustomize="${KUSTOMIZE:-$(git config --type=path --get pipeline.kustomize || echo kustomize)}"

readonly app_image_prefix="localhost:5001/calendar-notes-"

check_app() {
  local app=$1
  [[ "$app" =~ ^[a-z][a-z0-9-]*$ ]] && return 0
  echo "\"$app\" is not an app name (lowercase letters, digits and dashes, starting with a letter)."
  return 1
}

check_fingerprint() {
  local fingerprint=$1
  [[ "$fingerprint" =~ ^sha256:[0-9a-f]{64}$ ]] && return 0
  echo "\"$fingerprint\" is not a full registry fingerprint (sha256: and 64 hex characters)."
  return 1
}

check_args() {
  local app=$1 version=$2 fingerprint=$3 note=$4
  [ -n "$version" ] && [ -n "$note" ] && check_app "$app" && check_fingerprint "$fingerprint" && return 0
  echo "Use it as: ./scripts/pin.sh <app> <version> <fingerprint> \"<image lines>\""
  return 1
}

branch_free() {
  local test_branch=$1
  ! git rev-parse --verify --quiet "refs/heads/$test_branch" > /dev/null && return 0
  echo "This repo already has a branch named $test_branch."
  return 1
}

pin_image() {
  local app=$1 version=$2 fingerprint=$3
  # Reason: the edit command works on the folder it runs in, and the "cd" inside "( )" leaves this script's folder unchanged.
  (cd base && "$kustomize" edit set image "$app_image_prefix$app:$version@$fingerprint")
}

commit_pin() {
  local app=$1 version=$2 note=$3
  git diff --quiet && echo "main already pins $app version $version with this fingerprint." && return 1
  git -c core.hooksPath=/dev/null commit --quiet --all --message "chore: pin $app version $version" --message "$note"
}

write_pin() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5
  git switch --quiet -c "$test_branch" main && pin_image "$app" "$version" "$fingerprint" && commit_pin "$app" "$version" "$note"
}

undo_pin() {
  local test_branch=$1
  # Reason: "--force" throws away the half-written pin, which would otherwise follow the folder back to its earlier branch.
  [ "$(git branch --show-current)" != "$test_branch" ] || git checkout --quiet --force -
  git branch --quiet -D "$test_branch" 2> /dev/null
  echo "The test version was not pinned, and $test_branch was removed."
  return 1
}

start_run() {
  local test_branch=$1 log result failed_line
  log=$(mktemp) || return 3
  # Reason: PIPESTATUS holds the run's own result, not tee's.
  ./.githooks/start-pipeline 2>&1 | tee "$log"
  result=${PIPESTATUS[0]}
  failed_line=$(grep '^FAILED: ' "$log" | tail -n 1)
  rm -f "$log"
  [ "$result" -eq 0 ] && return 0
  drop_failed_branch "$test_branch"
  echo "WARNING: calendar-notes-gitops's pipeline failed: ${failed_line:-it was stopped before a FAILED line.}"
  # Reason: 3 tells the app's pipeline that the gitops pipeline failed, where 1 means no pin was made.
  return 3
}

drop_failed_branch() {
  local test_branch=$1
  git switch --quiet main && git branch --quiet -D "$test_branch" && echo "This folder is back on main, and $test_branch is deleted, so the version can be pinned again." && return 0
  echo "WARNING: this folder could not switch back to main or delete $test_branch. Switch it to main and delete $test_branch before pinning this version again."
}

pin_app() {
  local app=$1 version=$2 fingerprint=$3 note=$4 test_branch="test/$1-$2"
  check_args "$app" "$version" "$fingerprint" "$note" && branch_free "$test_branch" && ./scripts/main-check.sh || return 1
  write_pin "$test_branch" "$app" "$version" "$fingerprint" "$note" || undo_pin "$test_branch" || return 1
  echo "Pinned: branch $test_branch, $app version $version at $fingerprint."
  start_run "$test_branch"
}

# Reason: without "trap ... INT", a command that catches Ctrl-C and exits on its own would let the script carry on.
trap 'exit 130' INT
if [ "${1:-}" = "--check" ]; then
  ./scripts/main-check.sh
else
  pin_app "${1:-}" "${2:-}" "${3:-}" "${4:-}"
fi
