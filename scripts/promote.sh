#!/usr/bin/env bash
# Use it as: ./scripts/promote.sh release/<version>

set -uo pipefail

cd "$(dirname "$0")/.." || exit 1

source scripts/lib/registry.sh

readonly flux="${FLUX:-flux}"
readonly kubectl="${KUBECTL:-kubectl}"
readonly yq="${YQ:-yq}"

readonly context="kind-calendar-notes"

readonly remote="origin"

readonly flux_source="calendar-notes-gitops"
readonly flux_apply="calendar-notes-prod"

# Reason: the sync agent's own health check waits up to 2 minutes.
readonly flux_apply_wait_time="3m"

readonly live_tag="live"

readonly release="${1:-}"

release_commit="$(git rev-parse --verify --quiet "refs/tags/$release^{commit}")"
readonly release_commit

fail_promotion() {
  local stage_name=$1 step_name=$2
  printf '\n%s\n' "FAILED: $stage_name, at \"$step_name\". The promotion stops here."
  exit 1
}

step() {
  local stage_name=$1 step_name=$2
  shift 2
  printf '\n%s\n' "--- $step_name"
  "$@" || fail_promotion "$stage_name" "$step_name"
}

run_stage() {
  local stage_name=$1 stage_function=$2
  printf '\n%s\n' "=== $stage_name"
  "$stage_function" "$stage_name" "${@:3}"
}

get_web_version() {
  local release_version=$1
  [ -n "$release_version" ] || return 0
  git tag --list "$release_version" --format='%(contents)' | awk -v key="${app_prefix}web:" '$1 == key { print $2; exit }'
}

web_major() {
  local version=$1
  echo "${version%%.*}"
}

is_major_move() {
  local release_version=$1 direction=$2 live_major target_major
  live_major=$(web_major "$(get_web_version "$live_version")")
  target_major=$(web_major "$(get_web_version "$release_version")")
  [[ -n "$live_major" && -n "$target_major" ]] || return 1
  case $direction in up) ((target_major > live_major)) ;; down) ((target_major < live_major)) ;; *) ((target_major == live_major)) ;; esac
}

is_new_major() {
  local release_version=$1
  is_major_move "$release_version" up
}

is_older_set() {
  [[ -n "$live_commit" && "$release_commit" != "$live_commit" ]] && git merge-base --is-ancestor "$release_commit" "$live_commit"
}

check_yq() {
  command -v "$yq" > /dev/null && return 0
  echo "yq was not found at \"$yq\". Install it, or name it in YQ (see README.md, Promotion)."
  return 1
}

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

check_supported() {
  local release_version=$1
  # Reason: "p[3] + 0" reads the patch of a name such as 1.0.3+config.2 as the number 3, where plain "p[3]" would compare as text.
  awk -v v="${release_version#release/}" 'BEGIN { split(v, p, "."); exit !(p[1] > 0 || p[2] > 2 || (p[2] == 2 && p[3] + 0 >= 21)) }' && return 0
  echo "$release_version is below release/0.2.21. Those release sets are retired."
  return 1
}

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

get_versions() {
  local release_version=$1 found
  found=$(git tag --list "$release_version" --format='%(contents)' | grep -E '^calendar-notes-[a-z0-9-]+: ' | paste -sd ',' - | sed 's/,/, /g')
  echo "${found:-versions not recorded}"
}

applied_commit() {
  local revision
  revision=$("$kubectl" --context "$context" -n flux-system get kustomization "$flux_apply" -o jsonpath='{.status.lastAppliedRevision}')
  [[ "$revision" == *sha1:* ]] && echo "${revision##*sha1:}"
}

newest_release_on() {
  local target=$1
  [ -n "$target" ] || return 0
  # Reason: version order ignores the "+config.N" build label, so the sets on one commit are ordered by when each was recorded.
  git tag --points-at "$target" --list 'release/*' --sort=-creatordate | head -n 1
}

check_live_tag() {
  local applied=$1 tagged
  tagged=$(git rev-parse --verify --quiet "refs/tags/$live_tag^{commit}")
  [[ -n "$tagged" && "$tagged" == "$applied" ]] && return 0
  echo "WARNING: the local \"$live_tag\" tag (${tagged:-missing}) does not match what the sync agent applied. This promotion moves the tag, which puts them back in step."
}

show_live() {
  [ -n "$live_commit" ] || {
    echo "Nothing applied yet."; return 0
  }
  [ -z "$live_version" ] || echo "Live now: $live_version ($(get_versions "$live_version"))."
  [ -n "$live_version" ] || echo "Live now: commit ${live_commit:0:7}, no release set (versions not recorded)."
  check_live_tag "$live_commit"
}

promotion_tags() {
  git tag --list 'promoted/*' | sort -t / -k 2 -n -r
}

show_live_before() {
  local tag
  # Reason: commits are compared, not release set names, as one commit can carry several.
  for tag in $(promotion_tags); do
    [ "$(git rev-parse "$tag^{commit}")" != "$live_commit" ] || continue
    echo "Live before: $(git tag --list "$tag" --format='%(contents:subject)') ($tag), the set to roll back to."
    return 0
  done
  echo "Live before: not recorded yet."
}

check_live_major() {
  local release_version=$1 live_web
  live_web=$(get_web_version "$live_version")
  is_major_move "$release_version" down || {
    echo "$release_version is not below the live web major (web ${live_web:-not known})."; return 0
  }
  echo "$release_version holds web $(get_web_version "$release_version"), below the live web major $(web_major "$live_web") (web $live_web). A web major is one-way, so it is never promoted back."
  return 1
}

warn_new_major() {
  local release_version=$1
  is_new_major "$release_version" || return 0
  echo "WARNING: $release_version brings a new web major ($(get_web_version "$release_version")). Once it is live, every older-major web image and test image is removed from the local registry, and no rollback can go back past it."
}

confirm() {
  local release_version=$1 answer=""
  echo "To promote: $release_version ($(get_versions "$release_version"))."
  warn_new_major "$release_version"
  read -r -p "Promote $release_version to the real stack? [y/N] " answer || true
  [[ "$answer" == [yY] ]] && return 0
  echo "Not promoted. Nothing changed."; exit 0
}

check_signing_key() {
  git config --get user.signingkey > /dev/null && {
    echo "A signing key is set."; return 0
  }
  echo "No signing key is set. Set user.signingkey (and gpg.format ssh) in this repo, then promote again."
  return 1
}

sign_tag() {
  local release_version=$1 commit=$2
  git tag -s -f "$live_tag" "$commit" -m "Promote $release_version" > /dev/null || {
    echo "The signed \"$live_tag\" tag could not be made. Check the signing key, then promote again."; return 1
  }
  echo "The signed \"$live_tag\" tag is on $release_version."
}

push_tag() {
  local release_version=$1
  git push -f "$remote" "refs/tags/$live_tag" || {
    echo "The local \"$live_tag\" tag moved, but the push failed. Run git push -f $remote refs/tags/$live_tag by hand."; return 1
  }
  echo "The \"$live_tag\" tag on $remote is on $release_version."
}

fetch_live_tag() {
  "$flux" --context "$context" reconcile source git "$flux_source"
}

run_or_show_put_back() {
  "$@" && return 0
  [ -n "$live_version" ] || {
    echo "Nothing was live before this promotion as a release set, so there is no set to put back."; return 1
  }
  echo "$live_version was live before this promotion. To put it back, promote it again: ./scripts/promote.sh $live_version"
  return 1
}

apply_now() {
  "$flux" --context "$context" reconcile kustomization "$flux_apply" --timeout="$flux_apply_wait_time"
}

check_applied() {
  local release_version=$1 target=$2 applied
  applied=$(applied_commit)
  [[ "$applied" == "$target" ]] && {
    echo "$release_version is live."; return 0
  }
  echo "The sync agent last applied ${applied:-nothing}, not $release_version."; return 1
}

tag_promoted() {
  local version=$1 commit=$2 newest next
  newest=$(promotion_tags | head -n 1)
  next=$((${newest#promoted/} + 1))
  git tag -a "promoted/$next" -m "$version" "$commit" > /dev/null || {
    echo "The promotion could not be recorded as promoted/$next."; return 1
  }
  echo "Recorded as promoted/$next."
}

older_major_fingerprints() {
  local repository=$1 major=$2 version
  while read -r version; do
    [[ "$version" =~ ^[0-9]+\. ]] || continue
    (($(web_major "$version") < major)) || continue
    registry_fingerprint "$repository" "$version"
  done < <(registry_versions "$repository") | sort -u
}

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

pinned_web_fingerprint() {
  local target=$1
  git show "$target:base/kustomization.yaml" | "$yq" eval ".images[] | select(.name == \"$registry/${app_prefix}web\") | .digest // \"\"" -
}

main_web_version() {
  git show "main:base/kustomization.yaml" | "$yq" eval ".images[] | select(.name == \"$registry/${app_prefix}web\") | .newTag // \"\"" -
}

offer_pin() {
  local release_version=$1 web_version fingerprint answer="" result
  web_version=$(get_web_version "$release_version")
  fingerprint=$(pinned_web_fingerprint "$release_commit")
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
  # Reason: pin.sh ends with 3 when its pipeline failed, which it has already reported, so only 1, when no pin is made, fails this step.
  [ "$result" -ne 1 ]
}

release_set_check() {
  local stage_name=$1
  step "$stage_name" "Check yq is there" check_yq
  step "$stage_name" "Find the release set" check_release "$release" "$release_commit"
  step "$stage_name" "Check it is not retired" check_supported "$release"
  step "$stage_name" "Check its web version is not rejected" check_not_rejected "$release"
}

whats_live() {
  local stage_name=$1
  step "$stage_name" "Read what the cluster applied" show_live
  step "$stage_name" "Read what was live before" show_live_before
  step "$stage_name" "Check it is not below the live web major" check_live_major "$release"
}

confirm_stage() {
  local stage_name=$1
  step "$stage_name" "Ask to promote" confirm "$release"
}

sign_and_push_stage() {
  local stage_name=$1
  step "$stage_name" "Check the signing key" check_signing_key
  step "$stage_name" "Sign the live tag" sign_tag "$release" "$release_commit"
  step "$stage_name" "Push the live tag" push_tag "$release"
}

sync_stage() {
  local stage_name=$1
  step "$stage_name" "Fetch the live tag" run_or_show_put_back fetch_live_tag
  step "$stage_name" "Apply it and wait for the app" run_or_show_put_back apply_now
  step "$stage_name" "Check this release set was applied" run_or_show_put_back check_applied "$release" "$release_commit"
  step "$stage_name" "Record the promotion" tag_promoted "$release" "$release_commit"
}

older_images_stage() {
  local stage_name=$1 major=$2
  step "$stage_name" "Remove older-major web images" remove_older_major "$major"
}

rollback_stage() {
  local stage_name=$1
  step "$stage_name" "Offer to pin its web version on main" offer_pin "$release"
}

# Reason: without "trap ... INT", a command that catches Ctrl-C and exits on its own would let the promotion carry on.
trap 'exit 130' INT

live_commit="$(applied_commit)"
readonly live_commit
live_version="$(newest_release_on "$live_commit")"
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
