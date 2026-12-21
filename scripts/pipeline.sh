#!/usr/bin/env bash
#
# The calendar-notes-gitops pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Branch check:        one run at a time: a run that finds another going fails. yq is there. These also hold:
#     - the run is on a test branch (test/<name>)
#     - everything is committed
#     - main has not moved past it
#     - every commit on the branch has a typed message (scripts/commit-message.sh)
#   Desired-state check: the shell scripts pass ShellCheck and shfmt (scripts/shell-checks.sh), which fails when either is missing. No commit holds a secret (scripts/secret-scan.sh), which fails when gitleaks is missing. The script tests pass, which fail when bats is missing. The scan exceptions match the decisions file (scripts/exceptions.sh --check). Every app is pinned with its own registry fingerprint, and the real stack's apps (prod/) and the test stack (test/) both build. base/ is built as part of both. It needs no cluster.
#                        An app is any image named localhost:5001/calendar-notes-<app> in base/kustomization.yaml, such as calendar-notes-web. Everything else about an app follows from its name.
#   Image scan:          each pinned app image and its test image, by their version, then every other image the real stack names, such as the log reader beside the web app, are scanned for known security problems. The report of each app image or test image whose scan fails is kept in security/failed-scans/, for the scan review, and the reports of the run before are cleared first. Then the Lighthouse image, which the integration run uses, is built from lighthouse/Dockerfile and scanned, stopping only on high and critical findings with a fix. The observability stack's images are scanned by calendar-notes-platform's own pipeline. High and critical findings stop the run, unless listed in .trivyignore.yaml with a reason and an end date, or stated not affected in vex.openvex.json, both written from security/exceptions.yaml. Lower findings are not shown; the image scanner in the cluster records them. It needs Trivy and the internet.
#   Integration run:     every pinned app's end-to-end tests run in a fresh test stack, which is always wiped. They come from the app's test image, calendar-notes-<app>-e2e, at the same version as the app, which Docker starts on this machine, on the cluster's network. Before them, the test browsers' trust store is made from the https certificate and lent to every test container. Then, in another fresh test stack, the Lighthouse image checks the web app's load-time budget (lighthouse/web.json). It needs PIPELINE_KUBECONFIG, PIPELINE_CERTIFICATE and Docker.
#   Release set:         when the app differs from main (a pinned version, or base/, prod/ or test/), a release set tag records each app's version, which passed together. It is named after the web version, such as release/1.0.3, with a config count, such as release/1.0.3+config.2, when that web version already has a set. A pass that changes only the pipeline, the scripts or the docs records none. When a set is recorded, a CHANGELOG.md section for it is built by git-cliff from the commit messages and committed with the hooks off. Either way main moves forward to the newest commit, the folder switches to main, and the test branch is deleted.
#   Image cleanup:       first removes from this machine's Docker each test image the run fetched from the registry; a copy that was already there, such as one an app's pipeline just built, stays. Then it frees each app version whose tests failed in this run, and the test version a failed run was testing, whatever stage failed, so its pipeline can use the version again, unless a release set names it. It removes the image and the test image by the fingerprints its pipeline recorded in its "chore: pin <app> version" commit, when it recorded them as new, and only the version's name when it recorded an image an earlier version has too, so that image stays. Then it frees the disk space. Every other image stays. It runs after every run that held the lock: pass, fail or Ctrl-C. It needs Docker when the run fetched a test image or removes an image from the registry, and curl only when it removes one.
#
# It ends with:
# - 0 when the run passed
# - 3 when an app's end-to-end tests failed or a run on a test version failed in any way
# - 1 or another code when any other run failed or was stopped
# Its script conventions are in SCRIPTS.md.

########################
### Pipeline definitions
########################

set -uo pipefail

# The git-cliff to use, which writes the changelog. CLIFF can name another one, such as a copy that is not on the PATH.
readonly cliff="${CLIFF:-git-cliff}"

# Reason: moving to the repo folder, one up from the folder this script lives in, makes it work from any folder.
cd "$(dirname "$0")/.." || exit 1

readonly run_start=$SECONDS

# The kubectl to use. KUBECTL can name another one, such as a copy that is not on the PATH.
readonly kubectl="${KUBECTL:-kubectl}"

# The trivy to use. TRIVY can name another one, such as a copy that is not on the PATH.
readonly trivy="${TRIVY:-trivy}"

# The yq to use, which reads the YAML that kustomize builds. YQ can name another one, such as a copy that is not on the PATH.
readonly yq="${YQ:-yq}"

# The registry's address and helpers, shared with promote.sh.
source scripts/lib/registry.sh
source scripts/lib/images.sh
source scripts/lib/scan.sh

# The allow list of reviewed findings whose risky code runs here, and the "not affected" statements for findings whose risky code never runs here.
readonly allow_list=".trivyignore.yaml"
readonly vex_file="vex.openvex.json"

# The cluster's Docker network, which kind makes, and the test stack's address on it: the proxy's https node port, 30081. The https certificate covers this name too.
# Reason: a test image runs in its own container, where localhost is the container itself, so it reaches the test stack through the cluster's network instead of this machine's localhost:8081.
readonly cluster_network="kind"
readonly test_address="https://calendar-notes-control-plane:30081"

# Where the trust-store step finds the https certificate, mounted read-only from PIPELINE_CERTIFICATE.
readonly certificate_mount="/certs/calendar-notes.crt"

# The image that checks the web app's load-time budget, which the pipeline builds on this machine from the Dockerfile in its folder, with the folder's settings and scripts mounted when it runs. It is never pushed, so it keeps one local name.
readonly lighthouse_image="calendar-notes-lighthouse:local"
readonly lighthouse_folder="lighthouse"

# The lock that keeps pipeline runs one at a time. It lives in the system's temp folder, outside the repos.
readonly lock_dir="${TMPDIR:-/tmp}/calendar-notes-integration.lock"

# Reason: these files live in the lock, so each lasts only as long as the run that holds it.
# failed_mark names each app and version whose tests failed in this run, one "<app> <version>" per line. cleanup_mark shows image cleanup has started.
# removal_file holds each image or name image cleanup removes, one "<repository> <fingerprint>" or "<repository> <version>" per line, and is empty when none goes.
readonly failed_mark="$lock_dir/failed-version"
readonly cleanup_mark="$lock_dir/cleanup-started"
readonly removal_file="$lock_dir/image-to-remove"
readonly pulled_file="$lock_dir/pulled-test-images"
# images_file lists the images that the image scan checks, one per line.
readonly images_file="$lock_dir/scanned-images"
# trust_store is the test browsers' trust store, Chromium's ~/.pki/nssdb on Linux, holding only the https certificate. It is made once per run and mounted into every test container.
# Reason: the browsers then trust the test stack rather than skip the warning, as service workers need, and the test images themselves never need the certificate or a tool to add it.
readonly trust_store="$lock_dir/trust-store"

# The branch this run checks. Only a test branch can run, and only a test branch moves main.
branch="$(git branch --show-current)"
readonly branch

## Stages and steps

# fail_run: prints which stage and step failed, and ends the whole run.
# Use it as: fail_run "<stage name>" "<step name>"
fail_run() {
  local stage_name=$1 step_name=$2
  printf '\n%s\n' "FAILED: $stage_name, at \"$step_name\". The run stops here."
  exit 1
}

# step_header: prints the name of the step that starts now.
# Use it as: step_header "<name>"
step_header() {
  local name=$1
  echo
  echo "--- $name"
}

# step: runs one step of a stage. A failing step ends the whole run.
# Reason: the stage's name is passed in, so a failure can say which stage it was in.
# Use it as: step "<stage name>" "<step name>" <command> <arguments>
step() {
  local stage_name=$1 step_name=$2
  shift 2
  step_header "$step_name"
  "$@" || fail_run "$stage_name" "$step_name"
}

# run_stage: runs one stage, then prints its result and time.
# It passes the stage's name to the stage function, which passes it on to each step.
# Use it as: run_stage "<name>" <stage function>
run_stage() {
  local stage_name=$1 stage_function=$2
  local stage_start=$SECONDS
  printf '\n%s\n' "=== $stage_name"
  "$stage_function" "$stage_name"
  printf '\n%s\n' "PASSED: $stage_name ($((SECONDS - stage_start))s)"
}

## Apps

# pinned_apps: prints each pinned app once as "<app> <version> <fingerprint>", such as "web 0.2.1 sha256:...", with "-" when it has no fingerprint. Kustomize builds base/ and joins each image's version and fingerprint into the container's image, such as "localhost:5001/calendar-notes-web:0.2.1@sha256:...", so the images read are exactly what every stack runs.
# The sed keeps only localhost:5001/calendar-notes-<app> images, and splits each into the app, the version and the fingerprint.
pinned_apps() {
  "$kubectl" kustomize base | image_names | sed -nE "s#^$registry/$app_prefix([^:@]+):([^@]+)(@(.+))?\$#\1 \2 \4#p" | sort -u | awk '{ print $1, $2, ($3 == "" ? "-" : $3) }'
}

## Branch check

# check_yq: fails, with a message, when the yq to use can't be found, so a run never stops partway through its checks for it.
check_yq() {
  command -v "$yq" > /dev/null && return 0
  echo "yq was not found at \"$yq\". Install it, or name it in YQ (see README.md, Pipeline)."
  return 1
}

# check_test_branch: fails unless the run is on a test branch, such as test/web-0.1.10 or test/config-<name>.
# Use it as: check_test_branch "<branch>"
check_test_branch() {
  local name=$1
  [[ "$name" == test/* ]] && return 0
  echo "This run is on \"${name:-no branch}\", not a test branch. Put the change on a test/<name> branch (see README.md, Pipeline)."
  return 1
}

# check_committed: fails when any file is uncommitted or untracked, and names those files.
# Reason: the stages read the files on disk, but the release set is recorded on the commit, so the two must match.
check_committed() {
  local changes
  changes=$(git status --porcelain)
  [ -z "$changes" ] && return 0
  printf '%s\n%s\n' "These files are not committed. Commit them on the test branch, or remove them, then run again:" "$changes"
  return 1
}

# check_up_to_date: fails when main has moved past this branch, because the two changes were never tested together.
check_up_to_date() {
  git merge-base --is-ancestor main HEAD && return 0
  echo "main has moved since this branch began. Bring the branch up to date with main, which starts a fresh run."
  return 1
}

# clear_stale_lock: removes the lock when the run that made it is no longer running, such as after a crash.
# "kill -0" sends no signal; it only checks that the process is alive.
# Use it as: clear_stale_lock "<lock folder>"
clear_stale_lock() {
  local lock=$1 owner
  owner=$(cat "$lock/pid" 2> /dev/null) || return 0
  kill -0 "$owner" 2> /dev/null && return 0
  echo "Clearing a lock left by run $owner, which is no longer running."
  rm -rf "$lock"
}

# claim_lock: makes the lock and records this run's process number in it.
# Reason: "mkdir" fails when the folder exists, so only one run can make it. A run that finds it taken fails at once.
# Use it as: claim_lock "<lock folder>"
claim_lock() {
  local lock=$1
  clear_stale_lock "$lock"
  mkdir "$lock" 2> /dev/null || {
    echo "Another pipeline run is going. Try again when it ends."; return 1
  }
  echo $$ > "$lock/pid"
}

## Desired state

# check_pinned_fingerprints: fails unless every app in base/kustomization.yaml is pinned with its own registry fingerprint, a "digest: sha256:<64 hex characters>" line, so every stack runs exactly the build that passed, and names each app that is not. A version alone can name another build on a node that holds an older image under the same version. It also fails when no app is pinned at all.
check_pinned_fingerprints() {
  local missing
  [ -n "$(pinned_apps)" ] || {
    echo "base/kustomization.yaml pins no app (no localhost:5001/calendar-notes-<app> image)."; return 1
  }
  missing=$(pinned_apps | grep -Ev ' sha256:[0-9a-f]{64}$' | cut -d ' ' -f 1 | paste -sd ',' - | sed 's/,/, /g')
  [ -z "$missing" ] && echo "Every app has its fingerprint." && return 0
  echo "base/kustomization.yaml pins these apps without their registry fingerprint: $missing. Pin app versions with pin.sh, which writes both."; return 1
}

# build_stack: builds one stack's desired state, and fails when it does not build.
# Reason: the built files are not needed, so they are hidden. Errors still show, because they go to stderr.
# Use it as: build_stack "<folder>"
build_stack() {
  local folder=$1
  "$kubectl" kustomize "$folder" > /dev/null
}

## Image scan

# list_images: writes every image the scan checks to the images file, then shows them: each pinned app image and its test image, then the third-party images.
# It fails when a file does not build, or when no third-party image is found, because the real stack always names some.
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

# clear_kept_reports: empties the folder of kept scan reports, so it only ever holds the reports of the latest run.
clear_kept_reports() {
  rm -rf "$kept_reports" && mkdir -p "$kept_reports"
}

# keep_report: writes the report of an app image or test image whose scan failed to the kept reports folder, with no allow list or VEX file, as the scan review scans, so the review can add its findings after image cleanup has removed the image. Any other image writes nothing.
# Use it as: keep_report "<image>"
keep_report() {
  local image=$1 name
  [[ "$image" == "$registry/$app_prefix"* ]] || return 0
  name=${image##*/}
  image_findings "$image" --quiet --format json --output "$kept_reports/${name//:/-}.json"
}

# check_findings: scans every image for high and critical findings, skipping those on the allow list and those stated not affected, and fails when any image has one left. It keeps the report of each app image or test image that fails.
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

# build_lighthouse: builds the Lighthouse image from its folder, with the day's date, so the first build each day picks up the newest fixes, and later builds that day reuse it.
build_lighthouse() {
  "$docker" build --pull --build-arg "UPGRADE_DAY=$(date +%F)" -t "$lighthouse_image" "$lighthouse_folder"
}

# drop_old_lighthouse: removes older builds of the Lighthouse image, which a new build leaves without a name, so only the latest stays on this machine.
drop_old_lighthouse() {
  "$docker" image prune --force --filter "label=calendar-notes.image=lighthouse"
}

# scan_lighthouse: scans the Lighthouse image for high and critical findings, and fails only on those with a fix, because this pipeline builds the image and can pick up a fix by building again.
scan_lighthouse() {
  "$trivy" image --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "$lighthouse_image"
}

## Integration run

# check_setting: fails, with a message, when the named setting is empty.
# Use it as: check_setting <name>
check_setting() {
  local name=$1
  [ -n "${!name:-}" ] && return 0
  echo "$name is not set. See the Pipeline section of README.md."
  return 1
}

# check_certificate: fails, with a message, when PIPELINE_CERTIFICATE names no file.
check_certificate() {
  [ -f "$PIPELINE_CERTIFICATE" ] && return 0
  echo "PIPELINE_CERTIFICATE names $PIPELINE_CERTIFICATE, which is not a file. Name the https certificate (calendar-notes.crt, never its key; see the Pipeline section of README.md)."
  return 1
}

# check_settings: fails when a setting the integration run needs is missing.
check_settings() {
  check_setting PIPELINE_KUBECONFIG && check_setting PIPELINE_CERTIFICATE && check_certificate
}

# make_trust_store: makes the test browsers' trust store from the certificate, with certutil in the Lighthouse image, which this pipeline builds. "P,," marks the certificate as a trusted website certificate, not as an authority that could vouch for others.
# Reason: the web test image runs as root and the Lighthouse image as node, and Chromium opens the store for writing, so it runs as root, then lets every user read and write the store. The store is a throwaway copy that goes with the run lock.
make_trust_store() {
  rm -rf "$trust_store" && mkdir "$trust_store" || return 1
  "$docker" run --rm --user root -v "$trust_store:/store" -v "$PIPELINE_CERTIFICATE:$certificate_mount:ro" "$lighthouse_image" sh -c "certutil -d sql:/store -N --empty-password && certutil -d sql:/store -A -t P,, -n calendar-notes -i $certificate_mount && chmod -R a+rwX /store"
}

# show_apps: prints each app under test with its version, and fails when no app is pinned.
show_apps() {
  local apps
  apps=$(pinned_apps)
  [ -n "$apps" ] || {
    echo "No app is pinned in base/kustomization.yaml."; return 1
  }
  awk '{ print "Testing " $1 " version " $2 "." }' <<< "$apps"
}

# note_pulled_image: adds a test image to the list image cleanup removes from this machine's Docker, when it isn't in this machine's Docker yet, so Docker will fetch it from the registry. It is noted before the tests start, so a run stopped during the fetch still removes it. An image that was already there, such as one an app's pipeline just built, isn't noted, so it stays.
# Use it as: note_pulled_image "<image>"
note_pulled_image() {
  local image=$1
  "$docker" image inspect "$image" > /dev/null 2>&1 || echo "$image" >> "$pulled_file"
}

# run_tests: runs one app's end-to-end tests in a fresh test stack, which test-stack.sh always wipes. Docker starts the app's test image, at the app's version, on the cluster's network, and removes the container when it ends. Docker fetches the image from the registry the first time, and image cleanup removes that copy (see note_pulled_image).
# The test image runs the tests against BASE_URL. Each test gets a fresh browser profile, so browser storage starts empty.
# Reason: the test image runs as root, so the trust store is mounted where root's browser looks. "--init" passes Ctrl-C on to the tests, and "--ipc=host" gives the browser the shared memory it needs.
# Use it as: run_tests "<app>" "<version>"
run_tests() {
  local app=$1 version=$2
  local image="$registry/$app_prefix$app-e2e:$version"
  note_pulled_image "$image"
  ./scripts/test-stack.sh "$docker" run --rm --init --ipc=host --network "$cluster_network" -v "$trust_store:/root/.pki/nssdb" -e BASE_URL="$test_address" "$image"
}

# run_tests_marked: runs one app's tests, and marks that app's version as failed when the tests themselves fail.
# Reason: test-stack.sh ends with 1 when the tests fail, and with 3 when the test stack could not be made, so a stopped cluster or a Ctrl-C never marks a version. Docker's own errors, such as a missing test image, end with 125 or more, so they never mark one either.
# Use it as: run_tests_marked "<app>" "<version>"
run_tests_marked() {
  local app=$1 version=$2 result
  run_tests "$app" "$version"
  result=$?
  [ "$result" -eq 1 ] && echo "$app $version" >> "$failed_mark"
  return "$result"
}

# test_apps: runs each pinned app's tests in the test stack, one app at a time. The first app whose tests fail stops the run.
# Reason: "< /dev/null" keeps the tests from reading the list of apps the loop reads.
# Use it as: test_apps "<stage name>"
test_apps() {
  local stage_name=$1 app version
  while read -r app version _; do
    step "$stage_name" "Run the $app tests in the test stack" run_tests_marked "$app" "$version" < /dev/null
  done <<< "$(pinned_apps)"
}

# check_budget: loads the web app in a fresh test stack with the Lighthouse image, and fails when any of these is over its limit in lighthouse/web.json:
# - First Contentful Paint
# - Largest Contentful Paint
# - the first-load size
# - the script size
# It runs after the end-to-end tests, so a broken page fails with a clear test message instead of a missing number.
# The settings folder is mounted read-only.
# Reason: the Lighthouse image runs as node, so the trust store is mounted where node's browser looks. "--ipc=host" gives Chrome the shared memory it needs, as for the end-to-end tests.
check_budget() {
  ./scripts/test-stack.sh "$docker" run --rm --init --ipc=host --network "$cluster_network" -v "$PWD/$lighthouse_folder:/budget:ro" -v "$trust_store:/home/node/.pki/nssdb" "$lighthouse_image" /budget/check.sh "$test_address/"
}

## Release set

# web_version: prints the pinned web version, which names the release set.
web_version() {
  pinned_apps | awk '$1 == "web" { print $2 }'
}

# app_changed: succeeds when the app differs from main's: a pinned version in base/, or the stacks' config in base/, prod/ or test/.
# Reason: everything else is the pipeline, its scripts and docs, which deploy nothing, so a change to those alone records no release set.
app_changed() {
  ! git diff --quiet main HEAD -- base prod test
}

# next_config_count: prints the config count after the highest one recorded for a web version, such as 3 after release/1.0.3+config.2, or 1 when there is none.
# Use it as: next_config_count "<web version>"
next_config_count() {
  local version=$1 highest
  highest=$(git tag --list "release/$version+config.*" | sed -nE 's#^release/.*\+config\.([0-9]+)$#\1#p' | sort -n | tail -n 1)
  echo $((${highest:-0} + 1))
}

# release_name: prints this run's release set name: the web version, such as 1.0.3, or the web version with the next config count, such as 1.0.3+config.2, when that web version already has a release set. It prints nothing when no web version is pinned.
# Use it as: release_name "<web version>"
release_name() {
  local version=$1
  [ -n "$version" ] || return 0
  if git rev-parse --quiet --verify "refs/tags/release/$version" > /dev/null; then
    echo "$version+config.$(next_config_count "$version")"
  else
    echo "$version"
  fi
}

# show_release_name: prints this run's release set name, and fails when none could be worked out.
# Use it as: show_release_name "<name>"
show_release_name() {
  local name=$1
  [ -n "$name" ] || {
    echo "No release set name could be worked out: base/kustomization.yaml pins no web version."; return 1
  }
  echo "This run's release set: release/$name"
}

# release_lines: prints one release set line per pinned app, such as "calendar-notes-web: 1.0.3".
release_lines() {
  pinned_apps | awk -v prefix="$app_prefix" '{ print prefix $1 ": " $2 }'
}

# record_release_set: records the release set as an annotated tag on the current commit, naming each app's version, one line each.
# Reason: a tag that already exists makes git fail, so a name is never reused.
# Use it as: record_release_set "<name>"
record_release_set() {
  local name=$1 lines
  lines=$(release_lines)
  git tag -a "release/$name" -m "Release set $name" -m "$lines" || return 1
  echo "Release set release/$name: $(paste -sd ',' - <<< "$lines" | sed 's/,/, /g; s/: / /g')."
}

## Changelog

# changelog_start: prints where the new section's commits start: the last changelog commit, or main when there is none yet.
changelog_start() {
  local last
  last=$(git log -1 --format=%H --grep='^docs: changelog for ' HEAD)
  echo "${last:-main}"
}

# write_changelog: puts a section, built by git-cliff from the commit messages since the last changelog commit, above the newest section in CHANGELOG.md. A range with no typed commit gets its heading only.
# Use it as: write_changelog "<heading>"
write_changelog() {
  local heading=$1 section
  section=$("$cliff" --config cliff.toml --unreleased --tag "$heading" "$(changelog_start)..HEAD") || return 1
  section="${section:-## $heading}" awk '!done && /^## /{print ENVIRON["section"]; print ""; done=1} {print} END{if(!done){print ""; print ENVIRON["section"]}}' CHANGELOG.md > CHANGELOG.md.new && mv CHANGELOG.md.new CHANGELOG.md
}

# add_changelog: writes the section and commits it on the test branch as "docs: changelog for <version>", so main moves to that commit. Git hooks are off for the commit, so it starts no run.
# Use it as: add_changelog "<heading>" "<version>"
add_changelog() {
  local heading=$1 version=$2
  write_changelog "$heading" || return 1
  git add CHANGELOG.md && git -c core.hooksPath=/dev/null commit --quiet --message "docs: changelog for $version" || return 1
  echo "CHANGELOG.md has a new section: $heading."
}

# move_main: moves main forward to the current commit.
# Reason: "git fetch . HEAD:main" only fast-forwards main, and refuses anything else.
move_main() {
  git fetch --quiet . HEAD:main || return 1
  echo "main is now at $(git rev-parse --short HEAD)."
}

# drop_test_branch: switches this folder to main, which now holds the same commit, so no file changes, then deletes the test branch that passed.
# Reason: "git branch -d" deletes only a branch that main already holds, and refuses anything else.
# Use it as: drop_test_branch "<branch>"
drop_test_branch() {
  local name=$1
  git switch --quiet main && git branch --quiet -d "$name" || return 1
  echo "Deleted branch $name. This folder is now on main."
}

# release_of_commit: prints the release set tag on the current commit, or nothing when it has none.
release_of_commit() {
  git tag --points-at HEAD --list 'release/*' | head -n 1
}

# record_new_set: records the release set, commits its changelog section, moves main forward, and deletes the test branch.
# Use it as: record_new_set "<stage name>" "<version>"
record_new_set() {
  local stage_name=$1 version=$2
  step "$stage_name" "Find the release set name" show_release_name "$version"
  step "$stage_name" "Record the release set" record_release_set "$version"
  step "$stage_name" "Add the changelog section" add_changelog "release/$version ($(date +%F))" "release/$version"
  main_steps "$stage_name"
}

# show_no_app_change: says why no release set is recorded.
show_no_app_change() {
  echo "The app is the same as on main: no pinned version and nothing in base/, prod/ or test/ changed. A pipeline, script or doc change deploys nothing, so no release set is recorded."
}

# move_on_without_set: moves main forward and deletes the test branch, recording no release set.
# Use it as: move_on_without_set "<stage name>"
move_on_without_set() {
  local stage_name=$1
  step "$stage_name" "Check for an app change" show_no_app_change
  main_steps "$stage_name"
}

# main_steps: moves main forward and deletes the test branch.
# Use it as: main_steps "<stage name>"
main_steps() {
  local stage_name=$1
  step "$stage_name" "Move main forward" move_main
  step "$stage_name" "Delete the test branch" drop_test_branch "$branch"
}

## Image cleanup

# released_versions: prints each version of one app that a release set names, one per line.
# "%(contents)" is a tag's message, which has a line per app, such as "calendar-notes-web: 0.1.10".
# Use it as: released_versions "<app>"
released_versions() {
  local app=$1
  git for-each-ref --format='%(contents)' 'refs/tags/release/*' | awk -v key="$app_prefix$app:" '$1 == key { print $2 }' | sort -u
}

# is_released: succeeds when a release set names the app's version.
# Use it as: is_released "<app>" "<version>"
is_released() {
  local app=$1 version=$2
  grep -qxF "$version" <<< "$(released_versions "$app")"
}

# app_label: prints the app's name with its first letter in capitals, such as "Web" for web, as the image lines start with it. "tr" does it, because older bash can't change case by itself.
# Use it as: app_label "<app>"
app_label() {
  local app=$1
  echo "$(tr '[:lower:]' '[:upper:]' <<< "${app:0:1}")${app:1}"
}

# recorded_line: prints one image line that the app's pipeline added to the "chore: pin <app> version <version>" commit, or to the "Pin <app> version <version>" one that pins made before commit messages had a type, or nothing when the commit has none. The label is "<App> image" for the app's image, such as "Web image", and "<App> e2e image" for its test image. The line is "<label>: <fingerprint> (for cleanup purpose)" for a new image, and "<label>: Existing image reused (no cleanup needed)" for an image an earlier version has too. "${version//./\\.}" puts a "\" before each dot, so the dots match only dots.
# Use it as: recorded_line "<app>" "<version>" "<label>"
recorded_line() {
  local app=$1 version=$2 label=$3
  git log -1 --format=%B -E --grep="^(chore: pin|Pin) $app version ${version//./\\.}\$" | grep -m 1 "^$label: "
}

# image_stays_reason: prints why the image with this image line stays whole, or nothing when it goes. A new image, with its fingerprint, goes; a reused one loses only the failed version's name (see keep_or_mark).
# Use it as: image_stays_reason "<image line>" "<label>"
image_stays_reason() {
  local line=$1 label=$2
  [ -z "$line" ] && echo "no \"$label\" line was recorded for it" && return 0
  [ "$line" = "$label: Existing image reused (no cleanup needed)" ] && return 0
  [[ "$line" == "$label: sha256:"* ]] || echo "its \"$label\" line is not one this script knows (\"$line\")"
}

# line_fingerprint: prints the fingerprint on a new image's line, the first word after "<label>: ".
# Use it as: line_fingerprint "<image line>" "<label>"
line_fingerprint() {
  local line=$1 label=$2 after_label
  after_label=${line#"$label: "}
  echo "${after_label%% *}"
}

# keep_or_mark: says why one image of the failed version stays, or adds to the removal file its repository and either its fingerprint, for a new image, or the version, for a reused one, whose image an earlier version still names.
# Use it as: keep_or_mark "<app>" "<version>" "<label>" "<repository>"
keep_or_mark() {
  local app=$1 version=$2 label=$3 repository=$4 line reason
  line=$(recorded_line "$app" "$version" "$label")
  reason=$(image_stays_reason "$line" "$label")
  [ -n "$reason" ] && echo "$app version $version failed, but $reason, so $repository:$version stays." && return 0
  [ "$line" = "$label: Existing image reused (no cleanup needed)" ] && echo "$repository $version" >> "$removal_file" && echo "$app version $version failed and reuses an image an earlier version has too, so only its name, $repository:$version, will be removed." && return 0
  echo "$repository $(line_fingerprint "$line" "$label")" >> "$removal_file" && echo "$app version $version failed and made a new image, $repository:$version ($(line_fingerprint "$line" "$label")), which will be removed."
}

# pick_failed_images: adds the failed app version's image and test image to the removal file, unless they must stay.
# Use it as: pick_failed_images "<app>" "<version>"
pick_failed_images() {
  local app=$1 version=$2
  is_released "$app" "$version" && {
    echo "$app version $version failed, but a release set names it, so its images stay."; return 0
  }
  keep_or_mark "$app" "$version" "$(app_label "$app") image" "$app_prefix$app"
  keep_or_mark "$app" "$version" "$(app_label "$app") e2e image" "$app_prefix$app-e2e"
}

# pick_images: writes to the removal file the images of each app version that failed in this run, when they go.
# Otherwise the file stays empty, and nothing is removed. With no failed version, nothing is looked up.
pick_images() {
  local app version
  # ": >" empties the file, or creates it when it doesn't exist yet.
  : > "$removal_file"
  [ -s "$failed_mark" ] || {
    echo "No app version failed in this run, so nothing is removed."; return 0
  }
  while read -r app version; do pick_failed_images "$app" "$version"; done < "$failed_mark"
}

# remove_images: removes every picked image or name, and does nothing when none was picked. A fingerprint removes the image, and a version removes only that name. It tries them all before it fails, so one that can't be removed doesn't keep the others.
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

# remove_pulled_images: removes from this machine's Docker each test image this run fetched from the registry, and names each copy Docker can't remove, which stays. It never fails the run, and the registry keeps every image.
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

# collect_garbage: frees the disk space of a removed image, when one was removed.
collect_garbage() {
  [ -s "$removal_file" ] || {
    echo "Nothing was removed, so there is no disk space to free."; return 0
  }
  registry_free_space
}

## Run end

# mark_test_version: adds the app version this run was testing to the failed versions, when the run is on a test version, whose newest commit is its "chore: pin <app> version <version>" commit, so image cleanup frees it whatever stage failed. A config or pipeline change pins no new version, so it adds nothing.
mark_test_version() {
  local subject app version
  subject=$(git log -1 --format=%s)
  [[ "$subject" =~ ^chore:\ pin\ ([a-z][a-z0-9-]*)\ version\ ([^ ]+)$ ]] || return 0
  app=${BASH_REMATCH[1]}
  version=${BASH_REMATCH[2]}
  grep -qxF "$app $version" "$failed_mark" 2> /dev/null || echo "$app $version" >> "$failed_mark"
}

# finish_failed_run: marks the test version as failed, runs image cleanup for a run that failed or was stopped before its own image cleanup stage, then says the run did not pass, so image cleanup's own PASSED line isn't read as the run's result.
# Reason: image cleanup runs in a subshell "( )", so a failure in it ends only the subshell, and the rest still runs.
finish_failed_run() {
  mark_test_version
  (run_stage "Image cleanup" image_cleanup)
  printf '\n%s\n' "Pipeline failed or was stopped ($((SECONDS - run_start))s). See the FAILED line above, if any."
}

# owns_lock: succeeds when this run holds the lock.
owns_lock() {
  [ "$(cat "$lock_dir/pid" 2> /dev/null)" = "$$" ]
}

# clean_up: runs when the pipeline ends, however it ends. It finishes a run that didn't reach its own image cleanup stage, then frees the lock. It only acts when this run holds the lock, so a run that found another going leaves that run alone.
# When an app's tests failed, or a run on a test version failed in any way, it ends the run with 3, so pin.sh can tell that the version was freed. The failed mark is read before the lock folder that holds it is removed.
clean_up() {
  local tests_failed=no
  owns_lock || return 0
  [ -e "$cleanup_mark" ] || finish_failed_run
  [ -s "$failed_mark" ] && tests_failed=yes
  rm -rf "$lock_dir"
  [ "$tests_failed" = no ] || exit 3
}

## Stages

# Each stage function gets its own name from run_stage, and passes it to each step.
# Use it as: run_stage "<name>" branch_check
branch_check() {
  local stage_name=$1
  step "$stage_name" "Claim the run" claim_lock "$lock_dir"
  step "$stage_name" "Check yq is there" check_yq
  step "$stage_name" "Check it is a test branch" check_test_branch "$branch"
  step "$stage_name" "Check everything is committed" check_committed
  step "$stage_name" "Check main has not moved past it" check_up_to_date
  step "$stage_name" "Check the commit messages" ./scripts/commit-message.sh --range main..HEAD
}

# Use it as: run_stage "<name>" desired_state_check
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

# Use it as: run_stage "<name>" image_scan
image_scan() {
  local stage_name=$1
  step "$stage_name" "List the images" list_images
  step "$stage_name" "Clear the kept scan reports" clear_kept_reports
  step "$stage_name" "Scan the images, high and critical findings" check_findings
  step "$stage_name" "Build the Lighthouse image" build_lighthouse
  step "$stage_name" "Remove older Lighthouse builds" drop_old_lighthouse
  step "$stage_name" "Scan the Lighthouse image, high and critical findings with a fix" scan_lighthouse
}

# Use it as: run_stage "<name>" integration_run
integration_run() {
  local stage_name=$1
  step "$stage_name" "Check the settings" check_settings
  step "$stage_name" "Make the test browsers' trust store" make_trust_store
  step "$stage_name" "Find the apps" show_apps
  test_apps "$stage_name"
  step "$stage_name" "Check the web load-time budget" check_budget
}

# release_set: records a new release set when the app changed from main, unless this commit already has one, such as on a re-run. Main moves forward either way.
# Use it as: run_stage "<name>" release_set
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

# image_cleanup: removes from this machine's Docker the test images this run fetched. Then it removes the image and test image of each app version whose tests failed in this run, when its pipeline recorded them as new and no release set names the version, and frees their disk space. Every other image stays. It runs once per run: its mark stops clean_up from running it again. A failed step skips the steps after it, so the disk space is only freed after the removal worked.
# Use it as: run_stage "<name>" image_cleanup
image_cleanup() {
  local stage_name=$1
  touch "$cleanup_mark"
  step "$stage_name" "Remove the local test images" remove_pulled_images
  step "$stage_name" "Find the failed images" pick_images
  step "$stage_name" "Remove the failed images" remove_images
  step "$stage_name" "Free the disk space" collect_garbage
}

######################
### Pipeline execution
######################

trap clean_up EXIT
# Reason: "trap ... INT" ends the run on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C. Without it, bash only stops when that command was killed by the signal, and a tool that catches Ctrl-C and exits with an error, such as Trivy, would let the run carry on, as in the scan loop, which goes on to the next image. clean_up still runs, because the run ends through EXIT.
trap 'exit 130' INT

run_stage "Branch check" branch_check
run_stage "Desired-state check" desired_state_check
run_stage "Image scan" image_scan
run_stage "Integration run" integration_run
run_stage "Release set" release_set
run_stage "Image cleanup" image_cleanup

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
