#!/usr/bin/env bash
#
# Pins a new version of an app as a test version. An app's pipeline calls it after it pushes its images, so only this repo writes its own desired state. It serves every app: the app's name gives its image, test branch and commit. Steps run in order, and a failing step stops the pin.
#
#   Ready:   this repo has no test/<app>-<version> branch yet, and main-check.sh says this folder can take a test version: a main branch, and no uncommitted changes. Otherwise no pin is made, so an app's run is refused while this folder holds unfinished work.
#   Branch:  makes test/<app>-<version> from main in this folder, and switches the folder to it.
#   Pin:     sets the app's image, calendar-notes-<app>, in base/kustomization.yaml to the version and its registry fingerprint, with "kustomize edit set image", so every stack runs exactly that build. Other apps' images stay as they are.
#   Commit:  commits it as "chore: pin <app> version <version>", with the image lines in the message, which image cleanup reads. Git hooks are off for this commit, because this script starts the pipeline itself.
#   Run:     it starts this repo's pipeline on the test branch, the same way the git hooks do, and waits for it. After a failed run, however it failed, the folder goes back to main and the test branch is deleted with its pin, so the same version can be pinned again, and the run's log keeps what failed.
#   Undo:    when the branch, pin or commit step fails, the folder goes back to the branch it was on, and the test branch is deleted, so nothing is left behind.
#
# With --check, it only says whether this folder can take a test version now, through main-check.sh, and changes nothing, so an app's pipeline can stop before it builds anything.
# It ends with:
# - 0 when the pin is made and its pipeline passed
# - 1 when no pin is made
# - 3 when its pipeline failed in any way, such as in the app's end-to-end tests or on a stopped cluster, with a warning naming where
# The pipeline's image cleanup then frees the version. With --check, it ends with 0 when the folder can take a test version, and 1 with the reason when not.
# Use it as: ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
# Or as:     ./scripts/pin.sh --check
# It needs git and kustomize v5 or later. KUSTOMIZE, or pipeline.kustomize in this copy's git config, can name a copy that is not on the PATH.
# Its script conventions are in SCRIPTS.md.

######################
### Pin definitions
######################

set -uo pipefail

# Reason: moving to the repo folder, one up from the folder this script lives in, makes it work from any folder.
cd "$(dirname "$0")/.." || exit 1

# The kustomize to use: KUSTOMIZE when set, else pipeline.kustomize from this copy's own git config, as the pipeline's tools come from it (see README.md, Pipeline), else the one on the PATH.
# Reason: a setting may be written with a leading ~, which "--type=path" turns into the home folder.
readonly kustomize="${KUSTOMIZE:-$(git config --type=path --get pipeline.kustomize || echo kustomize)}"

# Where every app's image lives, as base/kustomization.yaml names it: the app's name goes after this, such as localhost:5001/calendar-notes-web.
readonly app_image_prefix="localhost:5001/calendar-notes-"

## Arguments

# check_app: fails unless the app's name is lowercase letters, digits and dashes, starting with a letter, such as web, so the image, branch and commit built from it are valid.
# Use it as: check_app "<app>"
check_app() {
  local app=$1
  [[ "$app" =~ ^[a-z][a-z0-9-]*$ ]] && return 0
  echo "\"$app\" is not an app name (lowercase letters, digits and dashes, starting with a letter)."
  return 1
}

# check_fingerprint: fails unless the fingerprint is a full registry fingerprint, sha256: and 64 hex characters.
# Use it as: check_fingerprint "<fingerprint>"
check_fingerprint() {
  local fingerprint=$1
  [[ "$fingerprint" =~ ^sha256:[0-9a-f]{64}$ ]] && return 0
  echo "\"$fingerprint\" is not a full registry fingerprint (sha256: and 64 hex characters)."
  return 1
}

# check_args: fails unless the app, the version, the fingerprint and the image lines are all given.
# Use it as: check_args "<app>" "<version>" "<fingerprint>" "<image lines>"
check_args() {
  local app=$1 version=$2 fingerprint=$3 note=$4
  [ -n "$version" ] && [ -n "$note" ] && check_app "$app" && check_fingerprint "$fingerprint" && return 0
  echo "Use it as: ./scripts/pin.sh <app> <version> <fingerprint> \"<image lines>\""
  return 1
}

## Ready

# branch_free: fails when the test branch already exists.
# Use it as: branch_free "<test branch>"
branch_free() {
  local test_branch=$1
  ! git rev-parse --verify --quiet "refs/heads/$test_branch" > /dev/null && return 0
  echo "This repo already has a branch named $test_branch."
  return 1
}

## Pin

# pin_image: sets the app's image to the version and its fingerprint, with Kustomize's own edit command, which writes the "newTag:" and "digest:" lines of that image's entry and leaves the other entries alone. The cluster then runs the image as <name>:<version>@<fingerprint>.
# Reason: the edit command works on the kustomization.yaml of the folder it runs in, and "( ... )" runs in a separate copy of the shell, so the "cd" there leaves this script's folder unchanged.
# Use it as: pin_image "<app>" "<version>" "<fingerprint>"
pin_image() {
  local app=$1 version=$2 fingerprint=$3
  (cd base && "$kustomize" edit set image "$app_image_prefix$app:$version@$fingerprint")
}

# commit_pin: commits the pin, with the image lines as the message's body. Git hooks are off for it ("-c core.hooksPath=/dev/null"), because this script starts the pipeline itself.
# "git diff --quiet" succeeds when nothing changed, which means main already pins this version and fingerprint.
# Use it as: commit_pin "<app>" "<version>" "<image lines>"
commit_pin() {
  local app=$1 version=$2 note=$3
  git diff --quiet && echo "main already pins $app version $version with this fingerprint." && return 1
  git -c core.hooksPath=/dev/null commit --quiet --all --message "chore: pin $app version $version" --message "$note"
}

# write_pin: makes the test branch from main in this folder, switches to it, then pins and commits on it.
# Use it as: write_pin "<test branch>" "<app>" "<version>" "<fingerprint>" "<image lines>"
write_pin() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5
  git switch --quiet -c "$test_branch" main && pin_image "$app" "$version" "$fingerprint" && commit_pin "$app" "$version" "$note"
}

# undo_pin: leaves nothing behind after a failed pin: the folder goes back to the branch it was on when it had switched, and the test branch is deleted. It always fails, because the version was not pinned.
# "git checkout --force -" goes back to the branch the folder was on before, and throws away the half-written change. It runs only when the folder reached the test branch.
# Use it as: undo_pin "<test branch>"
undo_pin() {
  local test_branch=$1
  [ "$(git branch --show-current)" != "$test_branch" ] || git checkout --quiet --force -
  git branch --quiet -D "$test_branch" 2> /dev/null
  echo "The test version was not pinned, and $test_branch was removed."
  return 1
}

# start_run: starts this repo's pipeline on the test branch this folder is on, through the same script the git hooks use, which takes the pipeline's settings from this copy's git config, and waits for it. It ends with 0 when the run passed and 3 when it failed in any way. After a failed run, the folder goes back to main and the test branch is deleted.
# Reason: "tee" shows the run as it goes and keeps a copy, from which the warning takes the run's FAILED line. PIPESTATUS holds the run's own result, not tee's.
# Use it as: start_run "<test branch>"
start_run() {
  local test_branch=$1 log result failed_line
  log=$(mktemp) || return 3
  ./.githooks/start-pipeline 2>&1 | tee "$log"
  result=${PIPESTATUS[0]}
  failed_line=$(grep '^FAILED: ' "$log" | tail -n 1)
  rm -f "$log"
  [ "$result" -eq 0 ] && return 0
  drop_failed_branch "$test_branch"
  echo "WARNING: calendar-notes-gitops's pipeline failed: ${failed_line:-it was stopped before a FAILED line.}"
  return 3
}

# drop_failed_branch: switches this folder back to main after a failed run, and deletes the test branch with its pin, so the same version can be pinned again. It always succeeds, and warns when it can't.
# Use it as: drop_failed_branch "<test branch>"
drop_failed_branch() {
  local test_branch=$1
  git switch --quiet main && git branch --quiet -D "$test_branch" && echo "This folder is back on main, and $test_branch is deleted, so the version can be pinned again." && return 0
  echo "WARNING: this folder could not switch back to main or delete $test_branch. Switch it to main and delete $test_branch before pinning this version again."
}

# pin_app: pins the app's version on its own test branch in this folder, then runs its pipeline.
# Use it as: pin_app "<app>" "<version>" "<fingerprint>" "<image lines>"
pin_app() {
  local app=$1 version=$2 fingerprint=$3 note=$4 test_branch="test/$1-$2"
  check_args "$app" "$version" "$fingerprint" "$note" && branch_free "$test_branch" && ./scripts/main-check.sh || return 1
  write_pin "$test_branch" "$app" "$version" "$fingerprint" "$note" || undo_pin "$test_branch" || return 1
  echo "Pinned: branch $test_branch, $app version $version at $fingerprint."
  start_run "$test_branch"
}

#################
### Pin execution
#################

# Reason: "trap ... INT" ends the script on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C, even when that command catches Ctrl-C and exits on its own.
trap 'exit 130' INT
if [ "${1:-}" = "--check" ]; then
  ./scripts/main-check.sh
else
  pin_app "${1:-}" "${2:-}" "${3:-}" "${4:-}"
fi
