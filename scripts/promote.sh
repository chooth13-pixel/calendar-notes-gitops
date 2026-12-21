#!/usr/bin/env bash
#
# Promotes a release set: it becomes the desired state that the sync agent follows, and so what runs in the real stack. Steps run in order, and a failing step stops the promotion.
#
#   Release set:   the release set named as the argument, such as release/1.0.3. Sets below release/0.2.21 are retired, and a set that holds a web version marked rejected by a rejected/<web version> tag is refused. Run it from main, so the newest copy of this script, with all its checks, promotes any release set. The folder never moves.
#   What's live:   the commit the real stack last applied, named by its release set, and the newest recorded promotion of another set, the set to roll back to. The local "live" git tag should be on the live commit. A set whose web major is below the live set's is refused, as a web major is one-way.
#   Confirm:       shows the release set running now and the one to promote, with their versions, and asks y/N. For a new web major, it first warns that older-major images will be removed and that no rollback can go past it.
#   Sign and push: moves the local "live" git tag to the release set as a signed tag, and pushes only that tag to GitHub, where the sync agent follows it.
#   Sync:          tells the sync agent to fetch and apply now, waits until it has applied this commit and the app is up, then records the promotion as a local promoted/<n> tag. When a Sync step fails, it names the set that was live before and the command to promote it again.
#   Older images:  after a new web major, removes every web image and web test image of an older major from the local registry, then frees their disk space.
#   Rollback:      after promoting a set older than the live one, asks y/N whether to pin its web version on main through pin.sh, so later changes are tested with it.
#
# It needs:
# - git with a signing key
# - flux
# - kubectl with an admin login to the real cluster
# - yq
# - curl and Docker too, when it removes older-major images
# It starts no pipeline run, unless the rollback pin is answered with y.
# Its script conventions are in SCRIPTS.md.

#########################
### Promotion definitions
#########################

set -uo pipefail

# Reason: moving to the repo folder, one up from the folder this script lives in, makes it work from any folder.
cd "$(dirname "$0")/.." || exit 1

# The registry's address and helpers, shared with pipeline.sh.
source scripts/lib/registry.sh

# The flux, kubectl and yq to use. FLUX, KUBECTL and YQ can name other ones, such as copies that are not on the PATH.
readonly flux="${FLUX:-flux}"
readonly kubectl="${KUBECTL:-kubectl}"
readonly yq="${YQ:-yq}"

# The real cluster's admin login, as kind names it.
readonly context="kind-calendar-notes"

# The GitHub remote that the sync agent reads the live tag from (see the sync agent's source in calendar-notes-infra).
readonly remote="origin"

# The sync agent's source and apply objects in the cluster, set up by calendar-notes-infra.
readonly flux_source="calendar-notes-gitops"
readonly flux_apply="calendar-notes-prod"

# Reason: the sync agent's own health check waits up to 2 minutes.
readonly flux_apply_wait_time="3m"

# The signed git tag that records what is live, and that the sync agent follows.
readonly live_tag="live"

# The release set to promote, named as the argument.
# Use it as: ./scripts/promote.sh release/<version>
readonly release="${1:-}"

# The commit the release set is on, or nothing when it is not a release set tag.
release_commit="$(git rev-parse --verify --quiet "refs/tags/$release^{commit}")"
readonly release_commit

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

# run_stage: runs one stage, which gets its own name to pass to each step, and any arguments after the stage function.
# Use it as: run_stage "<name>" <stage function> [<arguments>]
run_stage() {
  local stage_name=$1 stage_function=$2
  printf '\n%s\n' "=== $stage_name"
  "$stage_function" "$stage_name" "${@:3}"
}

## Web versions

# get_web_version: prints the web version a release set names, from its tag's message, or nothing when it names none.
# Use it as: get_web_version "<release set>"
get_web_version() {
  local release_version=$1
  [ -n "$release_version" ] || return 0
  git tag --list "$release_version" --format='%(contents)' | awk -v key="${app_prefix}web:" '$1 == key { print $2; exit }'
}

# web_major: prints a version's major, such as 1 for 1.0.3.
# Use it as: web_major "<version>"
web_major() {
  local version=$1
  echo "${version%%.*}"
}

# is_major_move: succeeds when the release set's web major moves the given way from the live set's: up, same or down. With either web version unknown, such as when nothing is live yet, it never succeeds.
# Use it as: is_major_move "<release set>" "<up|same|down>"
is_major_move() {
  local release_version=$1 direction=$2 live_major target_major
  live_major=$(web_major "$(get_web_version "$live_version")")
  target_major=$(web_major "$(get_web_version "$release_version")")
  [[ -n "$live_major" && -n "$target_major" ]] || return 1
  case $direction in up) ((target_major > live_major)) ;; down) ((target_major < live_major)) ;; *) ((target_major == live_major)) ;; esac
}

# is_new_major: succeeds when the release set's web major is above the live set's.
# Use it as: is_new_major "<release set>"
is_new_major() {
  local release_version=$1
  is_major_move "$release_version" up
}

# is_older_set: succeeds when the release set was recorded before the live set. Release sets are tags on main, which only moves forward, so an older set's commit comes before the live one.
is_older_set() {
  [[ -n "$live_commit" && "$release_commit" != "$live_commit" ]] && git merge-base --is-ancestor "$release_commit" "$live_commit"
}

## Release set

# check_yq: fails, with a message, when the yq to use can't be found, so a promotion never stops partway through for it.
check_yq() {
  command -v "$yq" > /dev/null && return 0
  echo "yq was not found at \"$yq\". Install it, or name it in YQ (see README.md, Promotion)."
  return 1
}

# check_release: fails unless the name is a release set tag, such as release/1.0.3.
# Use it as: check_release "<release set>" "<its commit>"
check_release() {
  local release_version=$1 target=$2
  [ -n "$release_version" ] || {
    echo "Name the release set to promote, as in ./scripts/promote.sh release/<version>. git tag --list 'release/*' lists them."; return 1
  }
  [[ "$release_version" == release/* && -n "$target" ]] && {
    echo "Release set to promote: $release_version."; return 0
  }
  echo "$release_version is not a release set. git tag --list 'release/*' lists them."
  return 1
}

# check_supported: fails for a release set below release/0.2.21. Sets before 0.2 have no web image left in the registry, and sets from 0.2.0 to 0.2.20 carry rejected marks on the set itself, which this script no longer reads, as a mark now names a web version.
# "p[3] + 0" reads a name such as 1.0.3+config.2 as patch 3.
# Use it as: check_supported "<release set>"
check_supported() {
  local release_version=$1
  awk -v v="${release_version#release/}" 'BEGIN { split(v, p, "."); exit !(p[1] > 0 || p[2] > 2 || (p[2] == 2 && p[3] + 0 >= 21)) }' && return 0
  echo "$release_version is below release/0.2.21. Those release sets are retired."
  return 1
}

# check_not_rejected: fails for a release set that holds a web version marked rejected by a rejected/<web version> tag, and prints the reason from that tag's message.
# Use it as: check_not_rejected "<release set>"
check_not_rejected() {
  local release_version=$1 version mark reason
  version=$(get_web_version "$release_version")
  [ -n "$version" ] || {
    echo "$release_version names no web version, so no rejected mark applies."; return 0
  }
  mark="rejected/$version"
  git rev-parse --verify --quiet "refs/tags/$mark" > /dev/null || {
    echo "$release_version holds web $version, which is not rejected."; return 0
  }
  reason=$(git tag --list "$mark" --format='%(contents:subject)')
  echo "$release_version holds web $version, which is rejected ($mark): ${reason:-no reason given}. A release set that holds a rejected web version is never promoted. git tag --list 'rejected/*' -n1 lists the marks."
  return 1
}

# get_versions: prints every version a release set names, from its tag's message: each app's, and in older sets this repo's or the manifest's too, one "calendar-notes-<name>: <version>" line each.
# Use it as: get_versions "<release set>"
get_versions() {
  local release_version=$1 found
  found=$(git tag --list "$release_version" --format='%(contents)' | grep -E '^calendar-notes-[a-z0-9-]+: ' | paste -sd ',' - | sed 's/,/, /g')
  echo "${found:-versions not recorded}"
}

## What's live

# applied_commit: prints the commit the sync agent last applied to the real stack, or nothing when it has applied nothing yet.
# The cluster names it as live@sha1:<commit>.
applied_commit() {
  local revision
  revision=$("$kubectl" --context "$context" -n flux-system get kustomization "$flux_apply" -o jsonpath='{.status.lastAppliedRevision}')
  [[ "$revision" == *sha1:* ]] && echo "${revision##*sha1:}"
}

# release_on: prints the newest release set tag on a commit, the one recorded last, or nothing when it has none or no commit is given. A config count, such as release/1.0.3+config.2, is a semver build label, which version order ignores, so the order comes from when each tag was made.
# Use it as: release_on "<commit>"
release_on() {
  local target=$1
  [ -n "$target" ] || return 0
  git tag --points-at "$target" --list 'release/*' --sort=-creatordate | head -n 1
}

# check_live_tag: warns when the local "live" tag is not on the commit the sync agent applied. It only warns, because what the sync agent applied is what runs.
# Use it as: check_live_tag "<commit>"
check_live_tag() {
  local applied=$1 tagged
  tagged=$(git rev-parse --verify --quiet "refs/tags/$live_tag^{commit}")
  [[ -n "$tagged" && "$tagged" == "$applied" ]] && return 0
  echo "WARNING: the local \"$live_tag\" tag (${tagged:-missing}) does not match what the sync agent applied. This promotion moves the tag, which puts them back in step."
}

# show_live: prints the release set running now with its versions, and checks the local tag against it.
show_live() {
  [ -n "$live_commit" ] || {
    echo "Nothing applied yet."; return 0
  }
  [ -z "$live_version" ] || echo "Live now: $live_version ($(get_versions "$live_version"))."
  [ -n "$live_version" ] || echo "Live now: commit ${live_commit:0:7}, no release set (versions not recorded)."
  check_live_tag "$live_commit"
}

# promotion_tags: prints the promoted/<n> tags, newest first. Each records one promotion: it is on the promoted commit, with the release set's name as its message.
promotion_tags() {
  git tag --list 'promoted/*' | sort -t / -k 2 -n -r
}

# show_before: prints the newest recorded promotion of a commit other than the live one: the set to roll back to when the live one misbehaves. Records of the live commit are skipped, because promoting the live set again, such as to put it back after a failed sync, records it once more. Commits are compared, not names, as one commit can carry several release set names.
show_before() {
  local tag
  for tag in $(promotion_tags); do
    [ "$(git rev-parse "$tag^{commit}")" != "$live_commit" ] || continue
    echo "Live before: $(git tag --list "$tag" --format='%(contents:subject)') ($tag), the set to roll back to."
    return 0
  done
  echo "Live before: not recorded yet."
}

# check_major_wall: fails when the release set's web major is below the live set's. A web major is one-way: the browser refuses an older major, as its storage version is lower.
# Use it as: check_major_wall "<release set>"
check_major_wall() {
  local release_version=$1 live_web
  live_web=$(get_web_version "$live_version")
  is_major_move "$release_version" down || {
    echo "$release_version is not below the live web major (web ${live_web:-not known})."; return 0
  }
  echo "$release_version holds web $(get_web_version "$release_version"), below the live web major $(web_major "$live_web") (web $live_web). A web major is one-way, so it is never promoted back."
  return 1
}

## Confirm

# warn_new_major: warns, before the y/N question, when the release set brings a new web major.
# Use it as: warn_new_major "<release set>"
warn_new_major() {
  local release_version=$1
  is_new_major "$release_version" || return 0
  echo "WARNING: $release_version brings a new web major ($(get_web_version "$release_version")). Once it is live, every older-major web image and test image is removed from the local registry, and no rollback can go back past it."
}

# confirm: shows the release set to promote, and asks y/N. Anything but y, or no terminal to ask in, stops the promotion with nothing changed.
# Use it as: confirm "<release set>"
confirm() {
  local release_version=$1 answer=""
  echo "To promote: $release_version ($(get_versions "$release_version"))."
  warn_new_major "$release_version"
  read -r -p "Promote $release_version to the real stack? [y/N] " answer || true
  [[ "$answer" == [yY] ]] && return 0
  echo "Not promoted. Nothing changed."; exit 0
}

## Sign and push

# check_signing_key: fails unless git has a signing key set, which the live tag is signed with.
check_signing_key() {
  git config --get user.signingkey > /dev/null && {
    echo "A signing key is set."; return 0
  }
  echo "No signing key is set. Set user.signingkey (and gpg.format ssh) in this repo, then promote again."
  return 1
}

# sign_tag: moves the local "live" tag to the commit, as a signed tag. "-f" moves it in one step, so there is never a moment with no tag. "-s" signs it with the repo's git signing settings, whatever tag.gpgSign says.
# Use it as: sign_tag "<release set>" "<commit>"
sign_tag() {
  local release_version=$1 commit=$2
  git tag -s -f "$live_tag" "$commit" -m "Promote $release_version" > /dev/null || {
    echo "The signed \"$live_tag\" tag could not be made. Check the signing key, then promote again."; return 1
  }
  echo "The signed \"$live_tag\" tag is on $release_version."
}

# push_tag: pushes only the "live" tag to GitHub, forced because it moves. Pushing the tag also uploads its commit if GitHub does not have it. The release/*, rejected/* and promoted/<n> tags stay local.
# Use it as: push_tag "<release set>"
push_tag() {
  local release_version=$1
  git push -f "$remote" "refs/tags/$live_tag" || {
    echo "The local \"$live_tag\" tag moved, but the push failed. Run git push -f $remote refs/tags/$live_tag by hand."; return 1
  }
  echo "The \"$live_tag\" tag on $remote is on $release_version."
}

## Sync

# fetch_live_tag: tells the sync agent to fetch the live tag now, instead of at its next check.
fetch_live_tag() {
  "$flux" --context "$context" reconcile source git "$flux_source"
}

# or_put_back: runs a Sync step, and when it fails, says how to put back the set that was live before this promotion. The live tag on GitHub already names the new set, so the sync agent keeps trying it until another promotion moves the tag.
# Use it as: or_put_back <command> <arguments>
or_put_back() {
  "$@" && return 0
  [ -n "$live_version" ] || {
    echo "Nothing was live before this promotion as a release set, so there is no set to put back."; return 1
  }
  echo "$live_version was live before this promotion. To put it back, promote it again: ./scripts/promote.sh $live_version"
  return 1
}

# apply_now: tells the sync agent to apply the commit now, and waits until it has and the app is up, or the wait time runs out.
apply_now() {
  "$flux" --context "$context" reconcile kustomization "$flux_apply" --timeout="$flux_apply_wait_time"
}

# check_applied: fails unless what the sync agent applied last is the commit just promoted.
# Use it as: check_applied "<release set>" "<commit>"
check_applied() {
  local release_version=$1 target=$2 applied
  applied=$(applied_commit)
  [[ "$applied" == "$target" ]] && {
    echo "$release_version is live."; return 0
  }
  echo "The sync agent last applied ${applied:-nothing}, not $release_version."; return 1
}

# tag_promoted: adds a local promoted/<n> tag on the commit, one higher than the newest, with the release set's name as its message. The moving "live" tag keeps no history, so this record is what names the set that was live before.
# Use it as: tag_promoted "<release set>" "<commit>"
tag_promoted() {
  local version=$1 commit=$2 newest next
  newest=$(promotion_tags | head -n 1)
  next=$((${newest#promoted/} + 1))
  git tag -a "promoted/$next" -m "$version" "$commit" > /dev/null || {
    echo "The promotion could not be recorded as promoted/$next."; return 1
  }
  echo "Recorded as promoted/$next."
}

## Older images

# older_major_fingerprints: prints the fingerprint of each version of a repository with a major below the given one, once each, as several versions can share one image.
# Use it as: older_major_fingerprints "<repository>" "<major>"
older_major_fingerprints() {
  local repository=$1 major=$2 version
  while read -r version; do
    [[ "$version" =~ ^[0-9]+\. ]] || continue
    (($(web_major "$version") < major)) || continue
    registry_fingerprint "$repository" "$version"
  done < <(registry_versions "$repository") | sort -u
}

# remove_older_major: removes every web image and web test image with a major below the given one, then frees their disk space. None can run again, as a web major is one-way. It tries them all before it fails, so one that can't be removed doesn't keep the others.
# Use it as: remove_older_major "<major>"
remove_older_major() {
  local major=$1 repository digest removed="" result=0
  for repository in "${app_prefix}web" "${app_prefix}web-e2e"; do
    while read -r digest; do
      [ -n "$digest" ] || continue
      if registry_remove "$repository" "$digest"; then removed=yes; else result=1; fi
    done < <(older_major_fingerprints "$repository" "$major")
  done
  [ -n "$removed" ] || {
    echo "No web image below major $major is left in the registry."; return "$result"
  }
  registry_free_space || result=1
  return "$result"
}

## Rollback

# get_fingerprint: prints the web fingerprint a commit pins in base/kustomization.yaml.
# Use it as: get_fingerprint "<commit>"
get_fingerprint() {
  local target=$1
  git show "$target:base/kustomization.yaml" | "$yq" eval ".images[] | select(.name == \"$registry/${app_prefix}web\") | .digest // \"\"" -
}

# main_web_version: prints the web version main pins in base/kustomization.yaml.
main_web_version() {
  git show "main:base/kustomization.yaml" | "$yq" eval ".images[] | select(.name == \"$registry/${app_prefix}web\") | .newTag // \"\"" -
}

# offer_pin: after a rollback to an older set, asks y/N whether to pin its web version on main through pin.sh, so later changes aren't tested with the web version rolled back from. Anything but y, or no terminal to ask in, pins nothing.
# Use it as: offer_pin "<release set>"
offer_pin() {
  local release_version=$1 web_version fingerprint answer="" result
  web_version=$(get_web_version "$release_version")
  fingerprint=$(get_fingerprint "$release_commit")
  [[ -n "$web_version" && -n "$fingerprint" ]] || {
    echo "$release_version records no web version and fingerprint, so there is nothing to pin."; return 0
  }
  [ "$web_version" != "$(main_web_version)" ] || {
    echo "main already pins web $web_version."; return 0
  }
  echo "If web $(get_web_version "$live_version") was at fault, mark it rejected first (see README.md, Reject a web version)."
  read -r -p "Pin web $web_version on main through pin.sh, so later changes are tested with it? [y/N] " answer || true
  [[ "$answer" == [yY] ]] || {
    echo "Not pinned. main still pins web $(main_web_version)."; return 0
  }
  ./scripts/pin.sh web "$web_version" "$fingerprint" "$(printf 'Web image: Existing image reused (no cleanup needed)\nWeb e2e image: Existing image reused (no cleanup needed)')"
  result=$?
  [ "$result" -ne 1 ]
}

## Stages

# Use it as: run_stage "<name>" release_set_check
release_set_check() {
  local stage_name=$1
  step "$stage_name" "Check yq is there" check_yq
  step "$stage_name" "Find the release set" check_release "$release" "$release_commit"
  step "$stage_name" "Check it is not retired" check_supported "$release"
  step "$stage_name" "Check its web version is not rejected" check_not_rejected "$release"
}

# Use it as: run_stage "<name>" whats_live
whats_live() {
  local stage_name=$1
  step "$stage_name" "Read what the cluster applied" show_live
  step "$stage_name" "Read what was live before" show_before
  step "$stage_name" "Check it is not below the live web major" check_major_wall "$release"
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
  step "$stage_name" "Sign the live tag" sign_tag "$release" "$release_commit"
  step "$stage_name" "Push the live tag" push_tag "$release"
}

# Use it as: run_stage "<name>" sync_stage
sync_stage() {
  local stage_name=$1
  step "$stage_name" "Fetch the live tag" or_put_back fetch_live_tag
  step "$stage_name" "Apply it and wait for the app" or_put_back apply_now
  step "$stage_name" "Check this release set was applied" or_put_back check_applied "$release" "$release_commit"
  step "$stage_name" "Record the promotion" tag_promoted "$release" "$release_commit"
}

# Use it as: run_stage "<name>" older_images_stage "<major>"
older_images_stage() {
  local stage_name=$1 major=$2
  step "$stage_name" "Remove older-major web images" remove_older_major "$major"
}

# Use it as: run_stage "<name>" rollback_stage
rollback_stage() {
  local stage_name=$1
  step "$stage_name" "Offer to pin its web version on main" offer_pin "$release"
}

#######################
### Promotion execution
#######################

# Reason: "trap ... INT" ends the script on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C, even when that command catches Ctrl-C and exits on its own.
trap 'exit 130' INT

# The live release set and its commit, read from the cluster once, before the promotion, so every later step compares with the set this promotion replaces. Both are empty when nothing is applied yet.
live_commit="$(applied_commit)"
readonly live_commit
live_version="$(release_on "$live_commit")"
readonly live_version

run_stage "Release set" release_set_check
run_stage "What's live" whats_live
run_stage "Confirm" confirm_stage
run_stage "Sign and push" sign_and_push_stage
run_stage "Sync" sync_stage
if is_new_major "$release"; then
  run_stage "Older images" older_images_stage "$(web_major "$(get_web_version "$release")")"
fi
if is_older_set; then
  run_stage "Rollback" rollback_stage
fi

printf '\n%s\n' "Promotion passed: $release is live."
