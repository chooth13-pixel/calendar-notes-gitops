#!/usr/bin/env bash
#
# Pins a new web version as a test version. The calendar-notes-web pipeline calls it after it pushes an image, so only this repo writes its own desired state. Steps run in order, and a failing step stops the pin.
#
#   Ready:   this folder has a main branch, no uncommitted changes, and no test/web-<version> branch yet.
#   Branch:  makes test/web-<version> from main, and switches this folder to it.
#   Pin:     sets the web image in base/kustomization.yaml to the version and its registry fingerprint, with "kustomize edit set image", so every stack runs exactly that build.
#   Commit:  commits it as "Pin web version <version>", with the image line in the message, which image cleanup reads. The commit starts this repo's pipeline through its git hooks, and waits for it. The pipeline's result does not change this script's result.
#   Undo:    when the branch, pin or commit step fails, the folder goes back to the branch it was on, and the test branch is deleted, so nothing is left behind.
#
# Use it as: ./pin-web.sh <version> <fingerprint> "<image line>"
# It needs git and kustomize v5 or later. KUSTOMIZE, or pipeline.kustomize in this copy's git config, can name a copy that is not on the PATH.
# Its script conventions are in SCRIPTS.md.

######################
### Pin definitions
######################

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")" || exit 1

# The kustomize to use: KUSTOMIZE when set, else pipeline.kustomize from this copy's own git config, as the pipeline's tools come from it (see README.md, Pipeline), else the one on the PATH. "--type=path" turns a leading ~ into the home folder.
readonly kustomize="${KUSTOMIZE:-$(git config --type=path --get pipeline.kustomize || echo kustomize)}"

# The web image, as base/kustomization.yaml names it.
readonly web_image="localhost:5001/calendar-notes-web"

## Arguments

# check_fingerprint: fails unless the fingerprint is a full registry fingerprint, sha256: and 64 hex characters.
# Use it as: check_fingerprint "<fingerprint>"
check_fingerprint() {
  local fingerprint=$1
  [[ "$fingerprint" =~ ^sha256:[0-9a-f]{64}$ ]] && return 0
  echo "\"$fingerprint\" is not a full registry fingerprint (sha256: and 64 hex characters)."
  return 1
}

# check_args: fails unless the version, the fingerprint and the image line are all given.
# Use it as: check_args "<version>" "<fingerprint>" "<image line>"
check_args() {
  local version=$1 fingerprint=$2 note=$3
  [ -n "$version" ] && [ -n "$note" ] && check_fingerprint "$fingerprint" && return 0
  echo "Use it as: ./pin-web.sh <version> <fingerprint> \"<image line>\""
  return 1
}

## Ready

# has_main: fails when this repo has no main branch.
has_main() {
  git rev-parse --verify --quiet refs/heads/main > /dev/null && return 0
  echo "This repo has no main branch."
  return 1
}

# is_clean: fails when this folder has uncommitted changes, because the test version is written in it.
is_clean() {
  [ -z "$(git status --porcelain)" ] && return 0
  echo "This folder has uncommitted changes. Commit or remove them first."
  return 1
}

# branch_free: fails when the test branch already exists.
# Use it as: branch_free "<test branch>"
branch_free() {
  local test_branch=$1
  ! git rev-parse --verify --quiet "refs/heads/$test_branch" > /dev/null && return 0
  echo "This repo already has a branch named $test_branch."
  return 1
}

# ready: succeeds when this folder can take the test branch.
# Use it as: ready "<test branch>"
ready() {
  local test_branch=$1
  has_main && is_clean && branch_free "$test_branch"
}

## Pin

# pin_image: sets the web image to the version and its fingerprint, with Kustomize's own edit command, which writes the "newTag:" and "digest:" lines of the image's entry. The cluster then runs the image as <name>:<version>@<fingerprint>.
# "( ... )" runs in a separate copy of the shell, so the "cd" there leaves this script's folder unchanged. The edit command works on the kustomization.yaml of the folder it runs in.
# Use it as: pin_image "<version>" "<fingerprint>"
pin_image() {
  local version=$1 fingerprint=$2
  (cd base && "$kustomize" edit set image "$web_image:$version@$fingerprint")
}

# commit_pin: commits the pin, with the image line as the message's body. The commit starts this repo's pipeline through its git hooks.
# "git diff --quiet" succeeds when nothing changed, which means main already pins this version and fingerprint.
# Use it as: commit_pin "<version>" "<image line>"
commit_pin() {
  local version=$1 note=$2
  git diff --quiet && echo "main already pins web version $version with this fingerprint." && return 1
  git commit --quiet --all --message "Pin web version $version" --message "$note"
}

# write_pin: makes the test branch from main, pins the version on it, and commits it.
# Use it as: write_pin "<test branch>" "<version>" "<fingerprint>" "<image line>"
write_pin() {
  local test_branch=$1 version=$2 fingerprint=$3 note=$4
  git switch --quiet -c "$test_branch" main && pin_image "$version" "$fingerprint" && commit_pin "$version" "$note"
}

# undo_pin: leaves nothing behind after a failed pin: the folder goes back to the branch it was on, and the test branch is deleted. It always fails, because the version was not pinned.
# "git checkout --force -" goes back to the branch the folder was on before, and throws away the half-written change. It runs only when the folder reached the test branch.
# Use it as: undo_pin "<test branch>"
undo_pin() {
  local test_branch=$1
  [ "$(git branch --show-current)" != "$test_branch" ] || git checkout --quiet --force -
  git branch --quiet -D "$test_branch" 2> /dev/null
  echo "The test version was not pinned, and $test_branch was removed."
  return 1
}

# pin_web: pins the version on its own test branch, or undoes the attempt when it fails.
# Use it as: pin_web "<version>" "<fingerprint>" "<image line>"
pin_web() {
  local version=$1 fingerprint=$2 note=$3 test_branch="test/web-$1"
  check_args "$version" "$fingerprint" "$note" && ready "$test_branch" || return 1
  write_pin "$test_branch" "$version" "$fingerprint" "$note" || undo_pin "$test_branch" || return 1
  echo "Pinned: branch $test_branch, web version $version at $fingerprint."
}

#################
### Pin execution
#################

pin_web "${1:-}" "${2:-}" "${3:-}"
