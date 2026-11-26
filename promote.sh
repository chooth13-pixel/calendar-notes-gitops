#!/usr/bin/env bash
#
# Promotes a release set: it becomes the desired state that the sync agent follows, and so what runs in the real stack. Steps run in order, and a failing step stops the promotion.
#
#   Release set:  the release set named as the argument, such as release/0.2.1, from 0.2 on. Sets from before 0.2 are retired, and a set marked rejected by a rejected/<version> tag is refused.
#                 Run it from main, so the newest copy of this script, with all its checks, promotes any release set. The folder never moves.
#   What's live:  the promoted package's label names the release set running now. The local "promoted" git tag should name the same one.
#   Confirm:      shows the release set running now and the one to promote, with their versions, and asks y/N.
#   Push:         checks the release set out in a temporary git worktree, and pushes it as the promoted package. Uncommitted changes never get in.
#   Record:       only after the push worked, moves the local "promoted" git tag to the release set, so git records what is live.
#   Sync:         tells the sync agent to fetch and apply now, and waits until it has applied this package and the app is up.
#
# It needs git, curl and flux, and kubectl with an admin login to the real cluster. It starts no pipeline run.
# Its script conventions are in SCRIPTS.md.

#########################
### Promotion definitions
#########################

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")"

# The flux and kubectl to use. FLUX and KUBECTL can name other ones, such as copies that are not on the PATH.
readonly flux="${FLUX:-flux}"
readonly kubectl="${KUBECTL:-kubectl}"

# The real cluster's admin login, as kind names it.
readonly context="kind-calendar-notes"

# The local image registry, and the promoted package in it, which the sync agent follows (see sync/source.yaml).
readonly registry="localhost:5001"
readonly package="calendar-notes-gitops"
readonly package_tag="promoted"

# The sync agent's source and apply objects in the cluster (see sync/).
readonly flux_source="calendar-notes-gitops"
readonly flux_apply="calendar-notes-prod"

# How long to wait for the sync agent to apply the package and see the app up. Its own health check waits up to 2 minutes.
readonly wait_time="3m"

# The temporary worktree the package is pushed from, in the system's temp folder, outside the repos.
readonly worktree_dir="${TMPDIR:-/tmp}/calendar-notes-promote"

# The local git tag that records what is live.
readonly live_tag="promoted"

# The release set to promote, named as the argument.
# Use it as: ./promote.sh release/<version>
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
  [ -n "$name" ] || { echo "Name the release set to promote, as in ./promote.sh release/<version>. git tag --list 'release/*' lists them."; return 1; }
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

# set_versions: prints the manifest and web versions a release set names, from its tag's message.
# Use it as: set_versions "<release set>"
set_versions() {
  local name=$1 found
  found=$(git tag --list "$name" --format='%(contents)' | grep -E '^calendar-notes-(manifest|gitops|web): ' | paste -sd ',' - | sed 's/,/, /')
  echo "${found:-versions not recorded}"
}

## What's live

# check_registry: fails when the local registry does not answer, so a missing package is never mistaken for an unreachable registry.
check_registry() {
  curl -sf "http://$registry/v2/" > /dev/null && { echo "The local registry answers."; return 0; }
  echo "The local registry at $registry does not answer. Start it, then promote again."
  return 1
}

# live_label: prints the promoted package's label, such as release/0.2.1@sha1:<commit>, or nothing when there is no package yet.
# It reads the package's description straight from the registry, so it needs only curl.
live_label() {
  curl -sf -H 'Accept: application/vnd.oci.image.manifest.v1+json' "http://$registry/v2/$package/manifests/$package_tag" \
    | grep -o '"org.opencontainers.image.revision": *"[^"]*"' | sed 's/.*"\([^"]*\)"$/\1/'
}

# label_commit: prints the commit a label names: the part after "sha1:", or the whole label when it has none, such as an older label of a short commit.
# Use it as: label_commit "<label>"
label_commit() {
  local label=$1
  echo "${label##*sha1:}"
}

# check_live_tag: warns when the local "promoted" tag is not on the commit the live package names. It only warns, because the package is what the sync agent follows.
# Use it as: check_live_tag "<label>"
check_live_tag() {
  local label=$1 tagged
  tagged=$(git rev-parse --verify --quiet "refs/tags/$live_tag^{commit}")
  [[ -n "$tagged" && "$tagged" == "$(label_commit "$label")"* ]] && return 0
  echo "WARNING: the local \"$live_tag\" tag (${tagged:-missing}) does not match the live package. This promotion moves the tag, which puts them back in step."
}

# show_live: prints the release set running now with its versions, and checks the local tag against it.
# "${label%%@*}" remove the @sha1:xxx suffix from the input
show_live() {
  local label
  label=$(live_label)
  [ -n "$label" ] || { echo "No promoted package yet. Nothing is live."; return 0; }
  echo "Live now: $label ($(set_versions "${label%%@*}"))."
  check_live_tag "$label"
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

## Push

# remove_worktree: removes the temporary worktree, if any. It runs whenever the promotion ends: pass, fail or Ctrl-C.
remove_worktree() {
  git worktree remove --force "$worktree_dir" > /dev/null 2>&1
  git worktree prune
}

# make_worktree: checks the commit out in a fresh temporary worktree. A worktree left by a stopped promotion is removed first.
# Use it as: make_worktree "<commit>"
make_worktree() {
  local target=$1
  remove_worktree
  git worktree add --quiet --detach "$worktree_dir" "$target" || return 1
  echo "Checked out ${target:0:7} in $worktree_dir."
}

# push_package: pushes the worktree as the promoted package, labelled with the release set and its commit. .sourceignore in the worktree keeps the package to base/, prod/ and observability/.
# Use it as: push_package "<release set>" "<commit>"
push_package() {
  local name=$1 target=$2
  "$flux" push artifact "oci://$registry/$package:$package_tag" --path="$worktree_dir" --source="$package" --revision="$name@sha1:$target"
}

## Record

# move_live_tag: moves the local "promoted" tag to the commit. "-f" moves it in one step, so there is never a moment with no tag.
# Use it as: move_live_tag "<release set>" "<commit>"
move_live_tag() {
  local name=$1 target=$2
  git tag -f "$live_tag" "$target" > /dev/null || { echo "The package was pushed, but the \"$live_tag\" tag did not move. Run git tag -f $live_tag $name by hand."; return 1; }
  echo "The \"$live_tag\" tag is on $name."
}

## Sync

# package_digest: prints the promoted package's fingerprint in the registry, which the sync agent names in what it applied.
package_digest() {
  curl -sfI -H 'Accept: application/vnd.oci.image.manifest.v1+json' "http://$registry/v2/$package/manifests/$package_tag" \
    | tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" { print $2 }'
}

# fetch_now: tells the sync agent to fetch the promoted package now, instead of at its next check.
fetch_now() {
  "$flux" --context "$context" reconcile source oci "$flux_source"
}

# apply_now: tells the sync agent to apply the package now, and waits until it has and the app is up, or the wait time runs out.
apply_now() {
  "$flux" --context "$context" reconcile kustomization "$flux_apply" --timeout="$wait_time"
}

# check_applied: fails unless what the sync agent applied last is the package just pushed.
# Use it as: check_applied "<release set>"
check_applied() {
  local name=$1 applied
  applied=$("$kubectl" --context "$context" -n flux-system get kustomization "$flux_apply" -o jsonpath='{.status.lastAppliedRevision}')
  [[ "$applied" == *"$(package_digest)" ]] && { echo "$name is live."; return 0; }
  echo "The sync agent last applied $applied, not the package just pushed."; return 1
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
  step "$stage_name" "Reach the registry" check_registry
  step "$stage_name" "Read the promoted package" show_live
}

# Use it as: run_stage "<name>" confirm_stage
confirm_stage() {
  local stage_name=$1
  step "$stage_name" "Ask to promote" confirm "$release"
}

# Use it as: run_stage "<name>" push_stage
push_stage() {
  local stage_name=$1
  step "$stage_name" "Check out the release set" make_worktree "$release_commit"
  step "$stage_name" "Push the promoted package" push_package "$release" "$release_commit"
}

# Use it as: run_stage "<name>" record_stage
record_stage() {
  local stage_name=$1
  step "$stage_name" "Move the promoted tag" move_live_tag "$release" "$release_commit"
}

# Use it as: run_stage "<name>" sync_stage
sync_stage() {
  local stage_name=$1
  step "$stage_name" "Fetch the package" fetch_now
  step "$stage_name" "Apply it and wait for the app" apply_now
  step "$stage_name" "Check this package was applied" check_applied "$release"
}

#######################
### Promotion execution
#######################

# "trap ... EXIT" removes the temporary worktree whenever the promotion ends: pass, fail or Ctrl-C.
trap remove_worktree EXIT

run_stage "Release set" release_set_check
run_stage "What's live" whats_live
run_stage "Confirm" confirm_stage
run_stage "Push" push_stage
run_stage "Record" record_stage
run_stage "Sync" sync_stage

printf '\n%s\n' "Promotion passed: $release is live."
