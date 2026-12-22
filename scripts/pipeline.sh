#!/usr/bin/env bash

set -uo pipefail

readonly cliff="${CLIFF:-git-cliff}"

cd "$(dirname "$0")/.." || exit 1

readonly run_start=$SECONDS

readonly kubectl="${KUBECTL:-kubectl}"

readonly trivy="${TRIVY:-trivy}"

readonly yq="${YQ:-yq}"

source scripts/lib/registry.sh
source scripts/lib/images.sh
source scripts/lib/scan.sh

readonly allow_list=".trivyignore.yaml"
readonly vex_file="vex.openvex.json"

# Reason: a test image runs in its own container, where localhost is the container itself, so it reaches the test stack through the cluster's network.
readonly cluster_network="kind"
readonly test_address="https://calendar-notes-control-plane:30081"

readonly certificate_mount="/certs/calendar-notes.crt"

readonly lighthouse_image="calendar-notes-lighthouse:local"
readonly lighthouse_folder="lighthouse"

readonly lock_dir="${TMPDIR:-/tmp}/calendar-notes-integration.lock"

readonly failed_mark="$lock_dir/failed-version"
readonly cleanup_mark="$lock_dir/cleanup-started"
readonly removal_file="$lock_dir/image-to-remove"
readonly pulled_file="$lock_dir/pulled-test-images"
readonly images_file="$lock_dir/scanned-images"
# Reason: the trust store makes the browsers trust the test stack rather than skip the warning, as service workers need.
readonly trust_store="$lock_dir/trust-store"

branch="$(git branch --show-current)"
readonly branch

fail_run() {
  local stage_name=$1 step_name=$2
  printf '\n%s\n' "FAILED: $stage_name, at \"$step_name\". The run stops here."
  exit 1
}

step_header() {
  local name=$1
  echo
  echo "--- $name"
}

step() {
  local stage_name=$1 step_name=$2
  shift 2
  step_header "$step_name"
  "$@" || fail_run "$stage_name" "$step_name"
}

run_stage() {
  local stage_name=$1 stage_function=$2
  local stage_start=$SECONDS
  printf '\n%s\n' "=== $stage_name"
  "$stage_function" "$stage_name"
  printf '\n%s\n' "PASSED: $stage_name ($((SECONDS - stage_start))s)"
}

pinned_apps() {
  "$kubectl" kustomize base | image_names | sed -nE "s#^$registry/$app_prefix([^:@]+):([^@]+)(@(.+))?\$#\1 \2 \4#p" | sort -u | awk '{ print $1, $2, ($3 == "" ? "-" : $3) }'
}

check_yq() {
  command -v "$yq" > /dev/null && return 0
  echo "yq was not found at \"$yq\". Install it, or name it in YQ (see README.md, Pipeline)."
  return 1
}

check_test_branch() {
  local name=$1
  [[ "$name" == test/* ]] && return 0
  echo "This run is on \"${name:-no branch}\", not a test branch. Put the change on a test/<name> branch (see README.md, Pipeline)."
  return 1
}

check_committed() {
  local changes
  changes=$(git status --porcelain)
  [ -z "$changes" ] && return 0
  printf '%s\n%s\n' "These files are not committed. Commit them on the test branch, or remove them, then run again:" "$changes"
  return 1
}

check_up_to_date() {
  git merge-base --is-ancestor main HEAD && return 0
  echo "main has moved since this branch began. Bring the branch up to date with main, which starts a fresh run."
  return 1
}

clear_stale_lock() {
  local lock=$1 owner
  owner=$(cat "$lock/pid" 2> /dev/null) || return 0
  kill -0 "$owner" 2> /dev/null && return 0
  echo "Clearing a lock left by run $owner, which is no longer running."
  rm -rf "$lock"
}

claim_lock() {
  local lock=$1
  clear_stale_lock "$lock"
  # Reason: "mkdir" fails when the folder exists, so only one run can make the lock.
  mkdir "$lock" 2> /dev/null || {
    echo "Another pipeline run is going. Try again when it ends."; return 1
  }
  echo $$ > "$lock/pid"
}

check_pinned_fingerprints() {
  local missing
  [ -n "$(pinned_apps)" ] || {
    echo "base/kustomization.yaml pins no app (no localhost:5001/calendar-notes-<app> image)."; return 1
  }
  missing=$(pinned_apps | grep -Ev ' sha256:[0-9a-f]{64}$' | cut -d ' ' -f 1 | paste -sd ',' - | sed 's/,/, /g')
  [ -z "$missing" ] && echo "Every app has its fingerprint." && return 0
  echo "base/kustomization.yaml pins these apps without their registry fingerprint: $missing. Pin app versions with pin.sh, which writes both."; return 1
}

build_stack() {
  local folder=$1
  "$kubectl" kustomize "$folder" > /dev/null
}

list_images() {
  local third_party
  third_party=$(third_party_images) || return 1
  [ -n "$third_party" ] || {
    echo "No third-party images found in prod/."; return 1
  }
  {
    app_images || return 1
    printf '%s\n' "$third_party"
  } > "$images_file" || return 1
  cat "$images_file"
}

clear_kept_reports() {
  rm -rf "$kept_reports" && mkdir -p "$kept_reports"
}

keep_report() {
  local image=$1 name
  [[ "$image" == "$registry/$app_prefix"* ]] || return 0
  name=${image##*/}
  image_findings "$image" --quiet --format json --output "$kept_reports/${name//:/-}.json"
}

# Reason: every image is scanned before it fails, so one run shows all the findings.
check_findings() {
  local image result=0
  while read -r image; do
    image_findings "$image" --exit-code 1 --ignorefile "$allow_list" --vex "$vex_file" || {
      result=1
      keep_report "$image"
    }
  done < "$images_file"
  return "$result"
}

build_lighthouse() {
  "$docker" build --pull --build-arg "UPGRADE_DAY=$(date +%F)" -t "$lighthouse_image" "$lighthouse_folder"
}

drop_old_lighthouse() {
  "$docker" image prune --force --filter "label=calendar-notes.image=lighthouse"
}

scan_lighthouse() {
  "$trivy" image --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "$lighthouse_image"
}

check_setting() {
  local name=$1
  [ -n "${!name:-}" ] && return 0
  echo "$name is not set. See the Pipeline section of README.md."
  return 1
}

check_certificate() {
  [ -f "$PIPELINE_CERTIFICATE" ] && return 0
  echo "PIPELINE_CERTIFICATE names $PIPELINE_CERTIFICATE, which is not a file. Name the https certificate (calendar-notes.crt, never its key; see the Pipeline section of README.md)."
  return 1
}

check_settings() {
  check_setting PIPELINE_KUBECONFIG && check_setting PIPELINE_CERTIFICATE && check_certificate
}

# Reason: the store is made as root, as Chromium opens it for writing, then opened to every user, as the test image and the Lighthouse image run as different users.
make_trust_store() {
  rm -rf "$trust_store" && mkdir "$trust_store" || return 1
  "$docker" run --rm --user root -v "$trust_store:/store" -v "$PIPELINE_CERTIFICATE:$certificate_mount:ro" "$lighthouse_image" sh -c "certutil -d sql:/store -N --empty-password && certutil -d sql:/store -A -t P,, -n calendar-notes -i $certificate_mount && chmod -R a+rwX /store"
}

show_apps() {
  local apps
  apps=$(pinned_apps)
  [ -n "$apps" ] || {
    echo "No app is pinned in base/kustomization.yaml."; return 1
  }
  awk '{ print "Testing " $1 " version " $2 "." }' <<< "$apps"
}

note_pulled_image() {
  local image=$1
  "$docker" image inspect "$image" > /dev/null 2>&1 || echo "$image" >> "$pulled_file"
}

run_tests() {
  local app=$1 version=$2
  local image="$registry/$app_prefix$app-e2e:$version"
  note_pulled_image "$image"
  # Reason: root's browser reads the trust store from /root, "--init" passes Ctrl-C on to the tests, and "--ipc=host" gives the browser the shared memory it needs.
  ./scripts/test-stack.sh "$docker" run --rm --init --ipc=host --network "$cluster_network" -v "$trust_store:/root/.pki/nssdb" -e BASE_URL="$test_address" "$image"
}

run_tests_marked() {
  local app=$1 version=$2 result
  run_tests "$app" "$version"
  result=$?
  # Reason: only 1 marks the version, as test-stack.sh ends with 3 when it can't make the stack and Docker's own errors end with 125 or more, so neither is a failed test.
  [ "$result" -eq 1 ] && echo "$app $version" >> "$failed_mark"
  return "$result"
}

test_apps() {
  local stage_name=$1 app version
  # Reason: "< /dev/null" keeps the tests from reading the list of apps the loop reads.
  while read -r app version _; do
    step "$stage_name" "Run the $app tests in the test stack" run_tests_marked "$app" "$version" < /dev/null
  done <<< "$(pinned_apps)"
}

check_budget() {
  # Reason: node's browser reads the trust store from /home/node, and "--ipc=host" gives Chrome the shared memory it needs.
  ./scripts/test-stack.sh "$docker" run --rm --init --ipc=host --network "$cluster_network" -v "$PWD/$lighthouse_folder:/budget:ro" -v "$trust_store:/home/node/.pki/nssdb" "$lighthouse_image" /budget/check.sh "$test_address/"
}

web_version() {
  pinned_apps | awk '$1 == "web" { print $2 }'
}

app_changed() {
  # Reason: only base/, prod/ and test/ deploy anything, so a change elsewhere records no release set.
  ! git diff --quiet main HEAD -- base prod test
}

next_config_count() {
  local version=$1 highest
  highest=$(git tag --list "release/$version+config.*" | sed -nE 's#^release/.*\+config\.([0-9]+)$#\1#p' | sort -n | tail -n 1)
  echo $((${highest:-0} + 1))
}

release_name() {
  local version=$1
  [ -n "$version" ] || return 0
  if git rev-parse --quiet --verify "refs/tags/release/$version" > /dev/null; then
    echo "$version+config.$(next_config_count "$version")"
  else
    echo "$version"
  fi
}

show_release_name() {
  local name=$1
  [ -n "$name" ] || {
    echo "No release set name could be worked out: base/kustomization.yaml pins no web version."; return 1
  }
  echo "This run's release set: release/$name"
}

release_lines() {
  pinned_apps | awk -v prefix="$app_prefix" '{ print prefix $1 ": " $2 }'
}

record_release_set() {
  local name=$1 lines
  lines=$(release_lines)
  git tag -a "release/$name" -m "Release set $name" -m "$lines" || return 1
  echo "Release set release/$name: $(paste -sd ',' - <<< "$lines" | sed 's/,/, /g; s/: / /g')."
}

changelog_start() {
  local last
  last=$(git log -1 --format=%H --grep='^docs: changelog for ' HEAD)
  echo "${last:-main}"
}

write_changelog() {
  local heading=$1 section
  section=$("$cliff" --config cliff.toml --unreleased --tag "$heading" "$(changelog_start)..HEAD") || return 1
  section="${section:-## $heading}" awk '!done && /^## /{print ENVIRON["section"]; print ""; done=1} {print} END{if(!done){print ""; print ENVIRON["section"]}}' CHANGELOG.md > CHANGELOG.md.new && mv CHANGELOG.md.new CHANGELOG.md
}

add_changelog() {
  local heading=$1 version=$2
  write_changelog "$heading" || return 1
  git add CHANGELOG.md && git -c core.hooksPath=/dev/null commit --quiet --message "docs: changelog for $version" || return 1
  echo "CHANGELOG.md has a new section: $heading."
}

move_main() {
  # Reason: "git fetch . HEAD:main" only fast-forwards main, and refuses anything else.
  git fetch --quiet . HEAD:main || return 1
  echo "main is now at $(git rev-parse --short HEAD)."
}

drop_test_branch() {
  local name=$1
  # Reason: "git branch -d" deletes only a branch that main already holds, and refuses anything else.
  git switch --quiet main && git branch --quiet -d "$name" || return 1
  echo "Deleted branch $name. This folder is now on main."
}

release_of_commit() {
  git tag --points-at HEAD --list 'release/*' | head -n 1
}

record_new_set() {
  local stage_name=$1 version=$2
  step "$stage_name" "Find the release set name" show_release_name "$version"
  step "$stage_name" "Record the release set" record_release_set "$version"
  step "$stage_name" "Add the changelog section" add_changelog "release/$version ($(date +%F))" "release/$version"
  move_main_and_drop_branch "$stage_name"
}

show_no_app_change() {
  echo "The app is the same as on main: no pinned version and nothing in base/, prod/ or test/ changed. A pipeline, script or doc change deploys nothing, so no release set is recorded."
}

move_on_without_set() {
  local stage_name=$1
  step "$stage_name" "Check for an app change" show_no_app_change
  move_main_and_drop_branch "$stage_name"
}

move_main_and_drop_branch() {
  local stage_name=$1
  step "$stage_name" "Move main forward" move_main
  step "$stage_name" "Delete the test branch" drop_test_branch "$branch"
}

released_versions() {
  local app=$1
  git for-each-ref --format='%(contents)' 'refs/tags/release/*' | awk -v key="$app_prefix$app:" '$1 == key { print $2 }' | sort -u
}

is_released() {
  local app=$1 version=$2
  grep -qxF "$version" <<< "$(released_versions "$app")"
}

app_label() {
  local app=$1
  # Reason: "tr" sets the capital, because older bash can't change case by itself.
  echo "$(tr '[:lower:]' '[:upper:]' <<< "${app:0:1}")${app:1}"
}

pinned_image_line() {
  local app=$1 version=$2 label=$3
  # Reason: "Pin" matches the pins made before commit messages had a type.
  git log -1 --format=%B -E --grep="^(chore: pin|Pin) $app version ${version//./\\.}\$" | grep -m 1 "^$label: "
}

image_stays_reason() {
  local line=$1 label=$2
  [ -z "$line" ] && echo "no \"$label\" line was recorded for it" && return 0
  [ "$line" = "$label: Existing image reused (no cleanup needed)" ] && return 0
  [[ "$line" == "$label: sha256:"* ]] || echo "its \"$label\" line is not one this script knows (\"$line\")"
}

image_line_fingerprint() {
  local line=$1 label=$2 after_label
  after_label=${line#"$label: "}
  echo "${after_label%% *}"
}

mark_if_removable() {
  local app=$1 version=$2 label=$3 repository=$4 line reason
  line=$(pinned_image_line "$app" "$version" "$label")
  reason=$(image_stays_reason "$line" "$label")
  [ -n "$reason" ] && echo "$app version $version failed, but $reason, so $repository:$version stays." && return 0
  [ "$line" = "$label: Existing image reused (no cleanup needed)" ] && echo "$repository $version" >> "$removal_file" && echo "$app version $version failed and reuses an image an earlier version has too, so only its name, $repository:$version, will be removed." && return 0
  echo "$repository $(image_line_fingerprint "$line" "$label")" >> "$removal_file" && echo "$app version $version failed and made a new image, $repository:$version ($(image_line_fingerprint "$line" "$label")), which will be removed."
}

pick_failed_images() {
  local app=$1 version=$2
  is_released "$app" "$version" && {
    echo "$app version $version failed, but a release set names it, so its images stay."; return 0
  }
  mark_if_removable "$app" "$version" "$(app_label "$app") image" "$app_prefix$app"
  mark_if_removable "$app" "$version" "$(app_label "$app") e2e image" "$app_prefix$app-e2e"
}

pick_images() {
  local app version
  # Reason: the file must exist even when nothing is picked, as remove_images reads it.
  : > "$removal_file"
  [ -s "$failed_mark" ] || {
    echo "No app version failed in this run, so nothing is removed."; return 0
  }
  while read -r app version; do pick_failed_images "$app" "$version"; done < "$failed_mark"
}

remove_images() {
  local repository reference result=0
  while read -r repository reference; do
    if [[ "$reference" == sha256:* ]]; then
      registry_remove "$repository" "$reference" || result=1
    else
      registry_remove_name "$repository" "$reference" || result=1
    fi
  done < "$removal_file"
  return "$result"
}

remove_pulled_images() {
  local image
  [ -s "$pulled_file" ] || {
    echo "This run fetched no test image, so none is removed from this machine."; return 0
  }
  while read -r image; do
    if "$docker" image rm "$image" > /dev/null; then
      echo "Removed the local copy $image."
    else
      echo "The local copy $image stays."
    fi
  done < "$pulled_file"
  return 0
}

collect_garbage() {
  [ -s "$removal_file" ] || {
    echo "Nothing was removed, so there is no disk space to free."; return 0
  }
  registry_free_space
}

mark_test_version() {
  local subject app version
  subject=$(git log -1 --format=%s)
  [[ "$subject" =~ ^chore:\ pin\ ([a-z][a-z0-9-]*)\ version\ ([^ ]+)$ ]] || return 0
  app=${BASH_REMATCH[1]}
  version=${BASH_REMATCH[2]}
  grep -qxF "$app $version" "$failed_mark" 2> /dev/null || echo "$app $version" >> "$failed_mark"
}

finish_failed_run() {
  mark_test_version
  # Reason: the subshell "( )" ends alone on a failure in image cleanup, so the rest still runs.
  (run_stage "Image cleanup" image_cleanup)
  printf '\n%s\n' "Pipeline failed or was stopped ($((SECONDS - run_start))s). See the FAILED line above, if any."
}

owns_lock() {
  [ "$(cat "$lock_dir/pid" 2> /dev/null)" = "$$" ]
}

clean_up() {
  local tests_failed=no
  owns_lock || return 0
  [ -e "$cleanup_mark" ] || finish_failed_run
  [ -s "$failed_mark" ] && tests_failed=yes
  rm -rf "$lock_dir"
  # Reason: ending with 3 says this run marked a version as failed, so image cleanup freed it.
  [ "$tests_failed" = no ] || exit 3
}

branch_check() {
  local stage_name=$1
  step "$stage_name" "Claim the run" claim_lock "$lock_dir"
  step "$stage_name" "Check yq is there" check_yq
  step "$stage_name" "Check it is a test branch" check_test_branch "$branch"
  step "$stage_name" "Check everything is committed" check_committed
  step "$stage_name" "Check main has not moved past it" check_up_to_date
  step "$stage_name" "Check the commit messages" ./scripts/commit-message.sh --range main..HEAD
}

desired_state_check() {
  local stage_name=$1
  step "$stage_name" "Lint and layout check of the shell scripts" env REQUIRE_SHELL_TOOLS=1 ./scripts/shell-checks.sh
  step "$stage_name" "Secret scan of every commit" env REQUIRE_GITLEAKS=1 ./scripts/secret-scan.sh
  step "$stage_name" "Script tests" env REQUIRE_BATS=1 ./scripts/script-tests.sh
  step "$stage_name" "Check the scan exceptions match the decisions" ./scripts/exceptions.sh --check
  step "$stage_name" "Check every app is pinned with its fingerprint" check_pinned_fingerprints
  step "$stage_name" "Build the real stack" build_stack prod
  step "$stage_name" "Build the test stack" build_stack test
}

image_scan() {
  local stage_name=$1
  step "$stage_name" "List the images" list_images
  step "$stage_name" "Clear the kept scan reports" clear_kept_reports
  step "$stage_name" "Scan the images, high and critical findings" check_findings
  step "$stage_name" "Build the Lighthouse image" build_lighthouse
  step "$stage_name" "Remove older Lighthouse builds" drop_old_lighthouse
  step "$stage_name" "Scan the Lighthouse image, high and critical findings with a fix" scan_lighthouse
}

integration_run() {
  local stage_name=$1
  step "$stage_name" "Check the settings" check_settings
  step "$stage_name" "Make the test browsers' trust store" make_trust_store
  step "$stage_name" "Find the apps" show_apps
  test_apps "$stage_name"
  step "$stage_name" "Check the web load-time budget" check_budget
}

release_set() {
  local stage_name=$1 released
  released=$(release_of_commit)
  [ -z "$released" ] || {
    echo "This commit already has release set $released. No new set is made."; return 0
  }
  if app_changed; then
    record_new_set "$stage_name" "$(release_name "$(web_version)")"
  else
    move_on_without_set "$stage_name"
  fi
}

image_cleanup() {
  local stage_name=$1
  touch "$cleanup_mark"
  step "$stage_name" "Remove the local test images" remove_pulled_images
  step "$stage_name" "Find the failed images" pick_images
  step "$stage_name" "Remove the failed images" remove_images
  step "$stage_name" "Free the disk space" collect_garbage
}

trap clean_up EXIT
# Reason: without "trap ... INT", a tool that catches Ctrl-C and exits with an error, such as Trivy, would let the run carry on.
trap 'exit 130' INT

run_stage "Branch check" branch_check
run_stage "Desired-state check" desired_state_check
run_stage "Image scan" image_scan
run_stage "Integration run" integration_run
run_stage "Release set" release_set
run_stage "Image cleanup" image_cleanup

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
