#!/usr/bin/env bash
#
# Promotes a release set: it becomes the desired state that the sync agent follows, and so what runs in the real stack. Steps run in order, and a failing step stops the promotion.
#
#   Release set:   the release set named as the argument, such as release/0.2.1, from 0.2 on. Sets from before 0.2 are retired, and a set marked rejected by a rejected/<version> tag is refused.
#                  Run it from main, so the newest copy of this script, with all its checks, promotes any release set. The folder never moves.
#   What's live:   the commit the real stack last applied, named by its release set. The local "promoted" git tag should be on the same commit.
#   Confirm:       shows the release set running now and the one to promote, with their versions, and asks y/N.
#   Sign and push: moves the local "promoted" git tag to the release set as a signed tag, and pushes only that tag to GitHub, where the sync agent follows it.
#   Sync:          tells the sync agent to fetch and apply now, and waits until it has applied this commit and the app is up.
#
# It needs git with a signing key, flux, and kubectl with an admin login to the real cluster. It starts no pipeline run.
# Its script conventions are in SCRIPTS.md.

#########################
### Promotion definitions
#########################

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the repo folder, one up from the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")/.."

# The flux and kubectl to use. FLUX and KUBECTL can name other ones, such as copies that are not on the PATH.
readonly flux="${FLUX:-flux}"
readonly kubectl="${KUBECTL:-kubectl}"

# The real cluster's admin login, as kind names it.
readonly context="kind-calendar-notes"

# The GitHub remote that the sync agent reads the promoted tag from (see the sync agent's source in calendar-notes-infra).
readonly remote="origin"

# The sync agent's source and apply objects in the cluster, set up by calendar-notes-infra.
readonly flux_source="calendar-notes-gitops"
readonly flux_apply="calendar-notes-prod"

# How long to wait for the sync agent to apply the commit and see the app up. Its own health check waits up to 2 minutes.
readonly wait_time="3m"

# The signed git tag that records what is live, and that the sync agent follows.
readonly live_tag="promoted"

# The release set to promote, named as the argument.
# Use it as: ./scripts/promote.sh release/<version>
readonly release="${1:-}"

# The commit the release set is on, or nothing when it is not a release set tag.
readonly release_commit="$(git rev-parse --verify --quiet "refs/tags/$release^{commit}")"

## Steps

# fail_promotion: prints which step failed, and ends the promotion.
# Use it as: fail_promotion "<stage name>" "<step name>"
fail_promotion() {
  local stage_name=$1 step_name=$2
  printf '\n%s\n' "FAILED: $stage_name, at \"$step_name\". The promotion stops here."
  exit 1
}

# step: runs one step of a stage, after printing its name. A failing step ends the promotion.
# Use it as: step "<stage name>" "<step name>" <command> <arguments>
step() {
  local stage_name=$1 step_name=$2
  shift 2
  printf '\n%s\n' "--- $step_name"
  "$@" || fail_promotion "$stage_name" "$step_name"
}

# run_stage: runs one stage, which gets its own name to pass to each step.
# Use it as: run_stage "<name>" <stage function>
run_stage() {
  local stage_name=$1 stage_function=$2
  printf '\n%s\n' "=== $stage_name"
  "$stage_function" "$stage_name"
}

## Release set

# check_release: fails unless the name is a release set tag, such as release/0.2.1.
# Use it as: check_release "<release set>" "<its commit>"
check_release() {
  local name=$1 target=$2
  [ -n "$name" ] || { echo "Name the release set to promote, as in ./scripts/promote.sh release/<version>. git tag --list 'release/*' lists them."; return 1; }
  [[ "$name" == release/* && -n "$target" ]] && { echo "Release set to promote: $name."; return 0; }
  echo "$name is not a release set. git tag --list 'release/*' lists them."
  return 1
}

# check_supported: fails for a release set from before 0.2, whose web image is no longer in the registry.
# Use it as: check_supported "<release set>"
check_supported() {
  local name=$1
  awk -F. -v v="${name#release/}" 'BEGIN { split(v, p, "."); exit !(p[1] > 0 || p[2] >= 2) }' && return 0
  echo "$name is from before 0.2. Those release sets are retired: their web images are gone from the registry."
  return 1
}

# check_not_rejected: fails for a release set marked rejected by a rejected/<version> tag, and prints the reason from that tag's message.
# Use it as: check_not_rejected "<release set>"
check_not_rejected() {
  local name=$1 mark="rejected/${1#release/}" reason
  git rev-parse --verify --quiet "refs/tags/$mark" > /dev/null || { echo "$name is not rejected."; return 0; }
  reason=$(git tag --list "$mark" --format='%(contents:subject)')
  echo "$name is rejected ($mark): ${reason:-no reason given}. A rejected release set is never promoted. git tag --list 'rejected/*' -n1 lists them."
  return 1
}

# set_versions: prints every version a release set names, from its tag's message: this repo's (or the manifest's, in older sets) and each app's, one "calendar-notes-<name>: <version>" line each.
# Use it as: set_versions "<release set>"
set_versions() {
  local name=$1 found
  found=$(git tag --list "$name" --format='%(contents)' | grep -E '^calendar-notes-[a-z0-9-]+: ' | paste -sd ',' - | sed 's/,/, /g')
  echo "${found:-versions not recorded}"
}

## What's live

# applied_commit: prints the commit the sync agent last applied to the real stack, or nothing when it has applied nothing yet.
# The cluster names it as promoted@sha1:<commit>, and "${revision##*sha1:}" keeps the part after "sha1:".
applied_commit() {
  local revision
  revision=$("$kubectl" --context "$context" -n flux-system get kustomization "$flux_apply" -o jsonpath='{.status.lastAppliedRevision}')
  [[ "$revision" == *sha1:* ]] && echo "${revision##*sha1:}"
}

# release_on: prints the newest release set tag on a commit, or nothing when it has none.
# Use it as: release_on "<commit>"
release_on() {
  local target=$1
  git tag --points-at "$target" --list 'release/*' --sort=-version:refname | head -n 1
}

# check_live_tag: warns when the local "promoted" tag is not on the commit the sync agent applied. It only warns, because what the sync agent applied is what runs.
# Use it as: check_live_tag "<commit>"
check_live_tag() {
  local applied=$1 tagged
  tagged=$(git rev-parse --verify --quiet "refs/tags/$live_tag^{commit}")
  [[ -n "$tagged" && "$tagged" == "$applied" ]] && return 0
  echo "WARNING: the local \"$live_tag\" tag (${tagged:-missing}) does not match what the sync agent applied. This promotion moves the tag, which puts them back in step."
}

# show_live: prints the release set running now with its versions, and checks the local tag against it.
show_live() {
  local applied name
  applied=$(applied_commit)
  [ -n "$applied" ] || { echo "Nothing applied yet."; return 0; }
  name=$(release_on "$applied")
  if [ -n "$name" ]; then
    echo "Live now: $name ($(set_versions "$name"))."
  else
    echo "Live now: commit ${applied:0:7}, no release set (versions not recorded)."
  fi
  check_live_tag "$applied"
}

## Confirm

# confirm: shows the release set to promote, and asks y/N. Anything but y, or no terminal to ask in, stops the promotion with nothing changed.
# Use it as: confirm "<release set>"
confirm() {
  local name=$1 answer=""
  echo "To promote: $name ($(set_versions "$name"))."
  read -r -p "Promote $name to the real stack? [y/N] " answer || true
  [[ "$answer" == [yY] ]] && return 0
  echo "Not promoted. Nothing changed."; exit 0
}

## Sign and push

# check_signing_key: fails unless git has a signing key set, which the promoted tag is signed with.
check_signing_key() {
  git config --get user.signingkey > /dev/null && { echo "A signing key is set."; return 0; }
  echo "No signing key is set. Set user.signingkey (and gpg.format ssh) in this repo, then promote again."
  return 1
}

# sign_tag: moves the local "promoted" tag to the commit, as a signed tag. "-f" moves it in one step, so there is never a moment with no tag. "-s" signs it with the repo's git signing settings, whatever tag.gpgSign says.
# Use it as: sign_tag "<release set>" "<commit>"
sign_tag() {
  local name=$1 target=$2
  git tag -s -f "$live_tag" "$target" -m "Promote $name" > /dev/null || { echo "The signed \"$live_tag\" tag could not be made. Check the signing key, then promote again."; return 1; }
  echo "The signed \"$live_tag\" tag is on $name."
}

# push_tag: pushes only the "promoted" tag to GitHub, forced because it moves. Pushing the tag also uploads its commit if GitHub does not have it. The release/* and rejected/* tags stay local.
# Use it as: push_tag "<release set>"
push_tag() {
  local name=$1
  git push -f "$remote" "refs/tags/$live_tag" || { echo "The local \"$live_tag\" tag moved, but the push failed. Run git push -f $remote refs/tags/$live_tag by hand."; return 1; }
  echo "The \"$live_tag\" tag on $remote is on $name."
}

## Sync

# fetch_now: tells the sync agent to fetch the promoted tag now, instead of at its next check.
fetch_now() {
  "$flux" --context "$context" reconcile source git "$flux_source"
}

# apply_now: tells the sync agent to apply the commit now, and waits until it has and the app is up, or the wait time runs out.
apply_now() {
  "$flux" --context "$context" reconcile kustomization "$flux_apply" --timeout="$wait_time"
}

# check_applied: fails unless what the sync agent applied last is the commit just promoted.
# Use it as: check_applied "<release set>" "<commit>"
check_applied() {
  local name=$1 target=$2 applied
  applied=$(applied_commit)
  [[ "$applied" == "$target" ]] && { echo "$name is live."; return 0; }
  echo "The sync agent last applied ${applied:-nothing}, not $name."; return 1
}

## Stages

# Use it as: run_stage "<name>" release_set_check
release_set_check() {
  local stage_name=$1
  step "$stage_name" "Find the release set" check_release "$release" "$release_commit"
  step "$stage_name" "Check it is not retired" check_supported "$release"
  step "$stage_name" "Check it is not rejected" check_not_rejected "$release"
}

# Use it as: run_stage "<name>" whats_live
whats_live() {
  local stage_name=$1
  step "$stage_name" "Read what the cluster applied" show_live
}

# Use it as: run_stage "<name>" confirm_stage
confirm_stage() {
  local stage_name=$1
  step "$stage_name" "Ask to promote" confirm "$release"
}

# Use it as: run_stage "<name>" sign_and_push_stage
sign_and_push_stage() {
  local stage_name=$1
  step "$stage_name" "Check the signing key" check_signing_key
  step "$stage_name" "Sign the promoted tag" sign_tag "$release" "$release_commit"
  step "$stage_name" "Push the promoted tag" push_tag "$release"
}

# Use it as: run_stage "<name>" sync_stage
sync_stage() {
  local stage_name=$1
  step "$stage_name" "Fetch the promoted tag" fetch_now
  step "$stage_name" "Apply it and wait for the app" apply_now
  step "$stage_name" "Check this release set was applied" check_applied "$release" "$release_commit"
}

#######################
### Promotion execution
#######################

# "trap ... INT" ends the script on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C, even when that command catches Ctrl-C and exits on its own.
trap 'exit 130' INT
run_stage "Release set" release_set_check
run_stage "What's live" whats_live
run_stage "Confirm" confirm_stage
run_stage "Sign and push" sign_and_push_stage
run_stage "Sync" sync_stage

printf '\n%s\n' "Promotion passed: $release is live."
