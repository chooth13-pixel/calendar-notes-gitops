#!/usr/bin/env bash
#
# Pins a new version of an app as a test version. An app's pipeline calls it after it pushes its images, so only this repo writes its own desired state. It serves every app: the app's name gives its image, test branch and commit. Steps run in order, and a failing step stops the pin.
#
#   Ready:   this repo has no test/<app>-<version> branch yet. main-check.sh then says whether this folder can run the pipeline: a main branch, and no uncommitted changes.
#   Branch:  makes test/<app>-<version> from main. When this folder is clean, the branch is made here, and the folder switches to it. When it has uncommitted changes, the branch is made in a temporary worktree outside it instead, so this folder's files and branch stay as they are.
#   Pin:     sets the app's image, calendar-notes-<app>, in base/kustomization.yaml to the version and its registry fingerprint, with "kustomize edit set image", so every stack runs exactly that build. Other apps' images stay as they are.
#   Commit:  commits it as "chore: pin <app> version <version>", with the image lines in the message, which image cleanup reads. Git hooks are off for this commit, because this script starts the pipeline itself.
#   Run:     in a clean folder, it starts this repo's pipeline on the test branch, the same way the git hooks do, and waits for it. After a failed run, the folder goes back to main, so the next pin can start its run. When the end-to-end tests failed, the test branch is deleted with its pin, so the same version can be pinned again, and the run's log keeps what failed; after any other failure it is kept, to start again by hand. In a folder with uncommitted changes, it starts no run: the pin is made, but its pipeline is blocked until the folder is clean, and it ends with 2.
#   Undo:    when the branch, pin or commit step fails, the folder goes back to the branch it was on, the worktree is removed, and the test branch is deleted, so nothing is left behind.
#
# It ends with 0 when the pin is made and its pipeline passed, 1 when no pin is made, 2 when the pin is made but its pipeline is blocked, 3 when its pipeline ran and the app's end-to-end tests failed, and 4 when its pipeline failed in any other way, such as a stopped cluster, with a warning naming where.
# Use it as: ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
# It needs git and kustomize v5 or later. KUSTOMIZE, or pipeline.kustomize in this copy's git config, can name a copy that is not on the PATH.
# Its script conventions are in SCRIPTS.md.

######################
### Pin definitions
######################

set -uo pipefail

# Move to the repo folder, one up from the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")/.." || exit 1

# The kustomize to use: KUSTOMIZE when set, else pipeline.kustomize from this copy's own git config, as the pipeline's tools come from it (see README.md, Pipeline), else the one on the PATH. "--type=path" turns a leading ~ into the home folder.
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
# "( ... )" runs in a separate copy of the shell, so the "cd" there leaves this script's folder unchanged. The edit command works on the kustomization.yaml of the folder it runs in.
# Use it as: pin_image "<app>" "<version>" "<fingerprint>"
pin_image() {
  local app=$1 version=$2 fingerprint=$3
  (cd base && "$kustomize" edit set image "$app_image_prefix$app:$version@$fingerprint")
}

# commit_pin: commits the pin, with the image lines as the message's body. Git hooks are off for it ("-c core.hooksPath=/dev/null"), because this script starts the pipeline itself, or leaves it blocked.
# "git diff --quiet" succeeds when nothing changed, which means main already pins this version and fingerprint.
# Use it as: commit_pin "<app>" "<version>" "<image lines>"
commit_pin() {
  local app=$1 version=$2 note=$3
  git diff --quiet && echo "main already pins $app version $version with this fingerprint." && return 1
  git -c core.hooksPath=/dev/null commit --quiet --all --message "chore: pin $app version $version" --message "$note"
}

# pin_files: pins the version in the folder it runs in, and commits it.
# Use it as: pin_files "<app>" "<version>" "<fingerprint>" "<image lines>"
pin_files() {
  local app=$1 version=$2 fingerprint=$3 note=$4
  pin_image "$app" "$version" "$fingerprint" && commit_pin "$app" "$version" "$note"
}

# write_pin: makes the test branch from main in this folder, switches to it, then pins and commits on it.
# Use it as: write_pin "<test branch>" "<app>" "<version>" "<fingerprint>" "<image lines>"
write_pin() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5
  git switch --quiet -c "$test_branch" main && pin_files "$app" "$version" "$fingerprint" "$note"
}

# write_aside: makes the test branch from main in a temporary worktree outside this folder, pins and commits there, then removes the worktree. This folder's files and branch stay as they are.
# "( ... )" runs in a separate copy of the shell, so the "cd" into the worktree leaves this script's folder unchanged.
# Use it as: write_aside "<test branch>" "<app>" "<version>" "<fingerprint>" "<image lines>"
write_aside() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5 dir result
  dir=$(mktemp -d) && git worktree add --quiet -b "$test_branch" "$dir" main || return 1
  (cd "$dir" && pin_files "$app" "$version" "$fingerprint" "$note") && result=0 || result=1
  git worktree remove --force "$dir"
  return "$result"
}

# undo_pin: leaves nothing behind after a failed pin: the folder goes back to the branch it was on when it had switched, and the test branch is deleted. A worktree is already removed by write_aside. It always fails, because the version was not pinned.
# "git checkout --force -" goes back to the branch the folder was on before, and throws away the half-written change. It runs only when the folder reached the test branch.
# Use it as: undo_pin "<test branch>"
undo_pin() {
  local test_branch=$1
  [ "$(git branch --show-current)" != "$test_branch" ] || git checkout --quiet --force -
  git branch --quiet -D "$test_branch" 2> /dev/null
  echo "The test version was not pinned, and $test_branch was removed."
  return 1
}

# start_run: starts this repo's pipeline on the test branch this folder is on, through the same script the git hooks use, which takes the pipeline's settings from this copy's git config, and waits for it. It ends with 0 when the run passed, 3 when the end-to-end tests failed, and 4 for any other failure. After a failed run, the folder goes back to main; the test branch is deleted when the end-to-end tests failed, and kept otherwise.
# "tee" shows the run as it goes and keeps a copy, from which the warning takes the run's FAILED line. PIPESTATUS holds the run's own result, not tee's.
# Use it as: start_run "<test branch>"
start_run() {
  local test_branch=$1 log result failed_line
  log=$(mktemp) || return 4
  ./.githooks/start-pipeline 2>&1 | tee "$log"
  result=${PIPESTATUS[0]}
  failed_line=$(grep '^FAILED: ' "$log" | tail -n 1)
  rm -f "$log"
  [ "$result" -eq 0 ] && return 0
  [ "$result" -eq 3 ] && drop_failed_branch "$test_branch" && echo "The end-to-end tests failed in calendar-notes-gitops's pipeline." && return 3
  back_to_main "$test_branch"
  echo "WARNING: calendar-notes-gitops's pipeline failed, but not in the end-to-end tests: ${failed_line:-it was stopped before a FAILED line.}"
  return 4
}

# back_to_main: switches this folder back to main after a failed run, so the next pin can start its run, and keeps the test branch to look into.
# Use it as: back_to_main "<test branch>"
back_to_main() {
  local test_branch=$1
  git switch --quiet main && echo "This folder is back on main. $test_branch is kept, to look into; delete it once done." && return 0
  echo "WARNING: this folder could not switch back to main, so it is still on $test_branch. Switch it to main before the next pin."
}

# drop_failed_branch: switches this folder back to main after a run whose end-to-end tests failed, and deletes the test branch with its pin, so the same version can be pinned again. It always succeeds, and warns when it can't.
# Use it as: drop_failed_branch "<test branch>"
drop_failed_branch() {
  local test_branch=$1
  git switch --quiet main && git branch --quiet -D "$test_branch" && echo "This folder is back on main, and $test_branch is deleted, so the version can be pinned again." && return 0
  echo "WARNING: this folder could not switch back to main or delete $test_branch. Switch it to main and delete $test_branch before pinning this version again."
}

# pin_here: pins the version in this folder, which is clean, then starts the pipeline.
# Use it as: pin_here "<test branch>" "<app>" "<version>" "<fingerprint>" "<image lines>"
pin_here() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5
  write_pin "$test_branch" "$app" "$version" "$fingerprint" "$note" || undo_pin "$test_branch" || return 1
  echo "Pinned: branch $test_branch, $app version $version at $fingerprint."
  start_run "$test_branch"
}

# pin_aside: pins the version through a worktree, because this folder can't run the pipeline now, and starts no run. It ends with 2: the pin is made, but its pipeline is blocked.
# Use it as: pin_aside "<test branch>" "<app>" "<version>" "<fingerprint>" "<image lines>" "<reason>"
pin_aside() {
  local test_branch=$1 app=$2 version=$3 fingerprint=$4 note=$5 reason=$6
  write_aside "$test_branch" "$app" "$version" "$fingerprint" "$note" || undo_pin "$test_branch" || return 1
  echo "Pinned: branch $test_branch, $app version $version at $fingerprint. Its pipeline is blocked: $reason Once this folder is clean, start it with: git switch $test_branch && .githooks/start-pipeline"
  return 2
}

# pin_app: pins the app's version on its own test branch, then runs its pipeline when this folder is clean, or leaves it blocked when not.
# Use it as: pin_app "<app>" "<version>" "<fingerprint>" "<image lines>"
pin_app() {
  local app=$1 version=$2 fingerprint=$3 note=$4 test_branch="test/$1-$2" reason
  check_args "$app" "$version" "$fingerprint" "$note" && branch_free "$test_branch" || return 1
  reason=$(./scripts/main-check.sh) || { pin_aside "$test_branch" "$app" "$version" "$fingerprint" "$note" "$reason"; return; }
  pin_here "$test_branch" "$app" "$version" "$fingerprint" "$note"
}

#################
### Pin execution
#################

# "trap ... INT" ends the script on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C, even when that command catches Ctrl-C and exits on its own.
trap 'exit 130' INT
pin_app "${1:-}" "${2:-}" "${3:-}" "${4:-}"
