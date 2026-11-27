#!/usr/bin/env bash
#
# The calendar-notes-gitops pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Branch check:        one run at a time: a run that finds another going fails. The run is on a test branch (test/<name>),
#                        everything is committed, and main has not moved past it.
#   Desired-state check: the web version is pinned with its registry fingerprint, and the real stack's web app (prod/), its observability stack (observability/) and the test stack (test/) all build.
#                        base/ is built as part of both. It needs no cluster.
#   Third-party image scan: every image the real stack names, other than the web image, is scanned for known security problems,
#                        including the images inside every chart, which Helm fills in from its observability/<name>-chart.yaml, <name>.yaml and <name>-values.yaml. Lower findings are only shown.
#                        High and critical findings stop the run, unless listed in .trivyignore.yaml with a reason and an end date, or stated not affected in vex.openvex.json. It needs Helm, Trivy and the internet.
#   Integration run:     the end-to-end tests of the pinned web version run in a fresh test stack,
#                        which is always wiped. It needs WEB_REPO, PIPELINE_KUBECONFIG, Node and npm.
#   Release set:         a release set tag records the web version and this repo's next version,
#                        which passed together, and main moves forward to the commit. The folder then switches to main, and the test branch is deleted.
#   Image cleanup:       removes the image of the web version whose tests failed in this run, by the fingerprint the web pipeline recorded in its "Pin web version" commit, when it recorded the image as new and no release set names the version. Then it frees its disk space. Every other image stays.
#                        It runs after every run that held the lock: pass, fail or Ctrl-C.
#                        It needs curl and Docker only when it removes an image.
#
# Its script conventions are in SCRIPTS.md.

########################
### Pipeline definitions
########################

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")"

# Remember when the run started. SECONDS is bash's built-in timer.
# "readonly" makes bash refuse any later change to the value.
readonly run_start=$SECONDS

# The kubectl to use. KUBECTL can name another one, such as a copy that is not on the PATH.
readonly kubectl="${KUBECTL:-kubectl}"

# The helm and trivy to use. HELM and TRIVY can name other ones, such as copies that are not on the PATH.
readonly helm="${HELM:-helm}"
readonly trivy="${TRIVY:-trivy}"

# The allow list of reviewed findings whose risky code runs here, and the "not affected" statements for findings whose risky code never runs here.
readonly allow_list=".trivyignore.yaml"
readonly vex_file="vex.openvex.json"

# The calendar-notes-web repo folder, where the end-to-end tests live. Checked by the integration run.
readonly web_repo="${WEB_REPO:-}"

# The test stack's address on this machine, as in test-stack.sh.
readonly test_address="http://localhost:8081"

# The lock that keeps pipeline runs one at a time, and the temporary checkout of the tests.
# Both live in the system's temp folder, outside the repos.
readonly lock_dir="${TMPDIR:-/tmp}/calendar-notes-integration.lock"
readonly tests_dir="${TMPDIR:-/tmp}/calendar-notes-integration-tests"

# Files in the lock, so each lasts only as long as the run that holds it.
# failed_mark names the web version whose tests failed in this run. cleanup_mark shows image cleanup has started.
# removal_file holds the fingerprint of the image image cleanup removes, and is empty when none goes.
readonly failed_mark="$lock_dir/failed-version"
readonly cleanup_mark="$lock_dir/cleanup-started"
readonly removal_file="$lock_dir/image-to-remove"
# images_file lists the third-party images that the image scan checks, one per line.
readonly images_file="$lock_dir/third-party-images"

# The local image registry, the web images' repository in it, and the container it runs in.
readonly registry="localhost:5001"
readonly web_images="calendar-notes-web"
readonly registry_container="calendar-notes-registry"

# The docker to use. DOCKER can name another one, such as a copy that is not on the PATH.
readonly docker="${DOCKER:-docker}"

# The branch this run checks. Only a test branch can run, and only a test branch moves main.
readonly branch="$(git branch --show-current)"

# The file that holds this repo's major.minor version, which is changed by hand.
readonly version_file="VERSION"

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
# The stage's name is passed in, so a failure can say which stage it was in.
# Use it as: step "<stage name>" "<step name>" <command> <arguments>
step() {
  local stage_name=$1 step_name=$2
  # Drop the two names from the arguments, so only the command is left.
  shift 2
  step_header "$step_name"
  # Run the command, and end the run when it fails.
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

## Branch

# check_test_branch: fails unless the run is on a test branch, such as test/web-0.1.10 or test/config-<name>.
# Use it as: check_test_branch "<branch>"
check_test_branch() {
  local name=$1
  [[ "$name" == test/* ]] && return 0
  echo "This run is on \"${name:-no branch}\", not a test branch. Put the change on a test/<name> branch (see README.md, Pipeline)."
  return 1
}

# check_committed: fails when any file is uncommitted or untracked, and names those files.
# The stages read the files on disk, but the release set is recorded on the commit, so the two must match.
check_committed() {
  local changes
  changes=$(git status --porcelain)
  [ -z "$changes" ] && return 0
  printf '%s\n%s\n' "These files are not committed. Commit them on the test branch, or remove them, then run again:" "$changes"
  return 1
}

# check_up_to_date: fails when main has moved past this branch, because the two changes were never tested together.
# "git merge-base --is-ancestor main HEAD" succeeds when main is part of this branch's history.
check_up_to_date() {
  git merge-base --is-ancestor main HEAD && return 0
  echo "main has moved since this branch began. Bring the branch up to date with main, which starts a fresh run."
  return 1
}

## Desired state

# check_pinned_fingerprint: fails unless base/kustomization.yaml pins the web image with its registry fingerprint, a "digest: sha256:<64 hex characters>" line, which kustomize may write as the image entry's first line, after "- ", so every stack runs exactly the build that passed. A version alone can name another build on a node that holds an older image under the same version.
check_pinned_fingerprint() {
  grep -Eq '^[[:space:]]*(-[[:space:]]+)?digest:[[:space:]]*sha256:[0-9a-f]{64}[[:space:]]*$' base/kustomization.yaml && return 0
  echo "base/kustomization.yaml pins the web version without its registry fingerprint. Pin web versions with pin-web.sh, which writes both."
  return 1
}

# build_stack: builds one stack's desired state, and fails when it does not build.
# The built files are not needed, so they are hidden. Errors still show, because they go to stderr.
# Use it as: build_stack "<folder>"
build_stack() {
  local folder=$1
  "$kubectl" kustomize "$folder" > /dev/null
}


## Third-party image scan

# field_of: prints the first value of one field in a file, such as the url in a chart's source or the version in its HelmRelease. A field with no value on its line, such as "chart:" before its nested fields, is skipped.
# Use it as: field_of <field> <file>
field_of() {
  local field=$1 file=$2
  awk -v field="$field:" '$1 == field && $2 != "" { print $2; exit }' "$file"
}

# chart_names: prints the name of every chart in observability/, taken from its <name>-chart.yaml file. Each chart also has <name>.yaml, its HelmRelease, and <name>-values.yaml, its settings.
chart_names() {
  local source
  for source in observability/*-chart.yaml; do [ -e "$source" ] && basename "$source" -chart.yaml; done
}

# chart_args: prints the chart and version arguments helm needs for one chart. An OCI source names the chart in its url and the version in its tag. A Helm repository holds many charts, so the HelmRelease names the chart and its version.
# Use it as: chart_args <name>
chart_args() {
  local name=$1 url
  url=$(field_of url "observability/$name-chart.yaml")
  [[ "$url" == oci://* ]] && { echo "$url --version $(field_of tag "observability/$name-chart.yaml")"; return 0; }
  echo "$(field_of chart "observability/$name.yaml") --repo $url --version $(field_of version "observability/$name.yaml")"
}

# render_chart: prints one chart filled in with its settings file, as the sync agent installs it. chart_args prints several arguments, so it is left unquoted on purpose.
# Use it as: render_chart <name>
render_chart() {
  local name=$1
  "$helm" template "$name" $(chart_args "$name") --namespace calendar-notes --values "observability/$name-values.yaml"
}

# render_charts: prints every chart in observability/ filled in, and fails when one can't be.
render_charts() {
  local name
  for name in $(chart_names); do render_chart "$name" || return 1; done
}

# check_charts: fails when the observability stack holds a different number of HelmReleases than observability/ has <name>-chart.yaml files, because a chart without its three files would not be scanned.
check_charts() {
  local releases charts
  releases=$("$kubectl" kustomize observability | grep -c '^kind: HelmRelease$')
  charts=$(chart_names | wc -l)
  [ "$releases" -eq "$charts" ] && { echo "$charts charts: $(chart_names | tr '\n' ' ')"; return 0; }
  echo "observability/ has $releases HelmReleases but $charts charts. Give each chart its <name>-chart.yaml, <name>.yaml and <name>-values.yaml in observability/."; return 1
}

# image_lines: prints the image of every container the real stack names, from its own files and from every filled-in chart.
# The sed keeps only "image:" lines, and drops the dash, the quotes and the spaces around the name.
image_lines() {
  { "$kubectl" kustomize prod && "$kubectl" kustomize observability && render_charts; } | sed -nE 's/^[[:space:]-]*image:[[:space:]]*"?([^"[:space:]]+)"?.*$/\1/p'
}

# list_images: writes every third-party image to the images file, once each and without the web image, then shows them.
# It fails when a file does not build, or when no image is found, because the real stack always names some.
list_images() {
  local images
  images=$(image_lines) || return 1
  grep -v "^$registry/$web_images:" <<< "$images" | sort -u > "$images_file"
  [ -s "$images_file" ] || { echo "No third-party images found in prod/ or observability/."; return 1; }
  cat "$images_file"
}

# show_findings: shows the unknown, low and medium findings in each third-party image. Findings never stop the run, but an image that can't be scanned does.
show_findings() {
  local image
  while read -r image; do
    "$trivy" image --scanners vuln --severity UNKNOWN,LOW,MEDIUM "$image" || return 1
  done < "$images_file"
}

# check_findings: scans every third-party image for high and critical findings, skipping those on the allow list and those stated not affected, and fails when any image has one left.
# Every image is scanned before it fails, so one run shows all the findings.
check_findings() {
  local image result=0
  while read -r image; do
    "$trivy" image --scanners vuln --severity HIGH,CRITICAL --exit-code 1 --ignorefile "$allow_list" --vex "$vex_file" "$image" || result=1
  done < "$images_file"
  return "$result"
}
## Integration run

# check_setting: fails, with a message, when the named setting is empty.
# "${!name}" is the value of the variable whose name is in "name".
# Use it as: check_setting <name>
check_setting() {
  local name=$1
  [ -n "${!name:-}" ] && return 0
  echo "$name is not set. See the Pipeline section of README.md."
  return 1
}

# check_settings: fails when a setting the integration run needs is missing.
check_settings() {
  check_setting WEB_REPO && check_setting PIPELINE_KUBECONFIG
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
# "mkdir" fails when the folder exists, so only one run can make it. A run that finds it taken fails at once.
# Use it as: claim_lock "<lock folder>"
claim_lock() {
  local lock=$1
  clear_stale_lock "$lock"
  mkdir "$lock" 2> /dev/null || { echo "Another pipeline run is going. Try again when it ends."; return 1; }
  echo $$ > "$lock/pid"
}

# owns_lock: succeeds when this run holds the lock.
owns_lock() {
  [ "$(cat "$lock_dir/pid" 2> /dev/null)" = "$$" ]
}

# pinned_web_version: prints the web version pinned as newTag in base/kustomization.yaml.
pinned_web_version() {
  awk '/newTag:/ { print $2 }' base/kustomization.yaml
}

# show_version: prints the web version under test, and fails when none was found.
# Use it as: show_version "<version>"
show_version() {
  local version=$1
  [ -n "$version" ] || { echo "No newTag found in base/kustomization.yaml."; return 1; }
  echo "Testing web version $version."
}

# remove_tests: removes the temporary checkout of the tests, if there is one.
remove_tests() {
  git -C "$web_repo" worktree remove --force "$tests_dir" 2> /dev/null
  rm -rf "$tests_dir"
  git -C "$web_repo" worktree prune
}

# checkout_tests: checks out the tests of one web version, at its tag, in a temporary git worktree.
# A worktree is a second checkout that shares the repo, so the calendar-notes-web folder itself is not touched.
# Use it as: checkout_tests "<version>"
checkout_tests() {
  local version=$1
  remove_tests
  git -C "$web_repo" worktree add --detach "$tests_dir" "v$version"
}

# install_tests: installs the tests' libraries and Playwright's Chromium. The install is quick when Chromium is already there.
install_tests() {
  (cd "$tests_dir" && npm ci --no-audit --no-fund && npx playwright install chromium)
}

# run_tests: runs the end-to-end tests in a fresh test stack, which test-stack.sh always wipes.
# Each test gets a fresh browser profile from Playwright, so browser storage starts empty.
run_tests() {
  ./test-stack.sh env BASE_URL="$test_address" npm --prefix "$tests_dir" run test:e2e
}

# run_tests_marked: runs the tests, and marks the web version as failed when the tests themselves fail.
# test-stack.sh ends with 1 when the tests fail, and with 3 when the test stack could not be made,
# so a stopped cluster or a Ctrl-C never marks a version.
# Use it as: run_tests_marked "<version>"
run_tests_marked() {
  local version=$1 result
  run_tests
  result=$?
  [ "$result" -eq 1 ] && echo "$version" > "$failed_mark"
  return "$result"
}

# finish_failed_run: runs image cleanup for a run that failed or was stopped before its own image cleanup stage, then says the run did not pass, so image cleanup's own PASSED line isn't read as the run's result.
# Image cleanup runs in a subshell "( )", so a failure in it ends only the subshell, and the rest still runs.
finish_failed_run() {
  ( run_stage "Image cleanup" image_cleanup )
  printf '\n%s\n' "Pipeline failed or was stopped ($((SECONDS - run_start))s). See the FAILED line above, if any."
}

# clean_up: runs when the pipeline ends, however it ends. It finishes a run that didn't reach its own image cleanup stage, then removes the tests' checkout and frees the lock. It only acts when this run holds the lock, so a run that found another going leaves that run alone.
clean_up() {
  owns_lock || return 0
  [ -e "$cleanup_mark" ] || finish_failed_run
  remove_tests
  rm -rf "$lock_dir"
}

## Release set

# version_base: prints the major.minor version from the VERSION file, and fails when it is not like 0.1.
version_base() {
  local base
  base=$(tr -d '[:space:]' < "$version_file") || return 1
  [[ "$base" =~ ^[0-9]+\.[0-9]+$ ]] && { echo "$base"; return 0; }
  echo "$version_file must hold major.minor, such as 0.1." >&2
  return 1
}

# newest_release_tag: prints the newest release set tag for a major.minor, such as release/0.1.2, or nothing when there is none.
# Use it as: newest_release_tag "<major.minor>"
newest_release_tag() {
  local base=$1
  # Newest version first. The grep keeps only plain release set tags, and "head" keeps the first one.
  git tag --list "release/$base.*" --sort=-version:refname | grep -E '^release/[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1
}

# next_patch: prints the patch number that comes after a tag, or 0 when there is no tag.
# "${tag##*.}" is the part after the last dot: the patch number.
# Use it as: next_patch "<tag>"
next_patch() {
  local tag=$1
  [ -z "$tag" ] && { echo 0; return 0; }
  echo $((${tag##*.} + 1))
}

# next_version: prints this run's version: major.minor from VERSION, and the patch after the newest release set.
next_version() {
  local base
  base=$(version_base) || return 1
  echo "$base.$(next_patch "$(newest_release_tag "$base")")"
}

# show_new_version: prints this run's version, and fails when none could be worked out.
# Use it as: show_new_version "<version>"
show_new_version() {
  local version=$1
  [ -n "$version" ] || { echo "No version could be worked out. Check the $version_file file."; return 1; }
  echo "This run's version: $version"
}

# record_release_set: records the release set as an annotated tag on the current commit, naming both versions.
# The tag's name carries this repo's version. A tag that already exists makes git fail, so a version is never reused.
# Use it as: record_release_set "<version>" "<web version>"
record_release_set() {
  local version=$1 web_version=$2
  git tag -a "release/$version" -m "Release set $version" -m "calendar-notes-gitops: $version" -m "calendar-notes-web: $web_version" || return 1
  echo "Release set release/$version: calendar-notes-gitops $version, calendar-notes-web $web_version."
}

# move_main: moves main forward to the current commit.
# "git fetch . HEAD:main" only fast-forwards main, and refuses anything else.
move_main() {
  git fetch --quiet . HEAD:main || return 1
  echo "main is now at $(git rev-parse --short HEAD)."
}

# drop_test_branch: switches this folder to main, which now holds the same commit, so no file changes, then deletes the test branch that passed.
# "git branch -d" deletes only a branch that main already holds, and refuses anything else.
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

## Image cleanup

# released_web_versions: prints each web version that a release set names, one per line.
# "%(contents)" is a tag's message, which has a line such as "calendar-notes-web: 0.1.10".
released_web_versions() {
  git for-each-ref --format='%(contents)' 'refs/tags/release/*' | awk '$1 == "calendar-notes-web:" { print $2 }' | sort -u
}

# is_released: succeeds when a release set names the web version.
# Use it as: is_released "<version>"
is_released() {
  local version=$1
  released_web_versions | grep -qxF "$version"
}

# recorded_image_line: prints the image line that the web pipeline added to the "Pin web version <version>" commit, or nothing when the commit has none. It is "Image: <fingerprint>" for a new image, and "Image already in the registry" for an image an earlier version has too. "${version//./\\.}" puts a "\" before each dot, so the dots match only dots.
# Use it as: recorded_image_line "<version>"
recorded_image_line() {
  local version=$1
  git log -1 --format=%B --grep="^Pin web version ${version//./\\.}\$" | grep -m 1 "^Image"
}

# image_stays_reason: prints why the image with this image line stays, or nothing when it goes. Only a new image, with its fingerprint, goes.
# Use it as: image_stays_reason "<image line>"
image_stays_reason() {
  local line=$1
  [ -z "$line" ] && echo "no image line was recorded for it" && return 0
  [ "$line" = "Image already in the registry" ] && echo "its image was already in the registry for an earlier version" && return 0
  [[ "$line" == "Image: sha256:"* ]] || echo "its image line is not one this script knows (\"$line\")"
}

# keep_or_mark: says why the failed image stays, or writes its fingerprint to the removal file.
# ${line#Image: } remove "Image: " from $line
# Use it as: keep_or_mark "<version>" "<image line>"
keep_or_mark() {
  local version=$1 line=$2 reason
  reason=$(image_stays_reason "$line")
  [ -n "$reason" ] && echo "Web version $version failed, but $reason, so its image stays." && return 0
  echo "${line#Image: }" > "$removal_file" && echo "Web version $version failed and made a new image, ${line#Image: }, will be removed."
}

# pick_failed_image: writes the failed web version's fingerprint to the removal file, unless its image must stay.
# Use it as: pick_failed_image "<version>"
pick_failed_image() {
  local version=$1
  is_released "$version" && { echo "Web version $version failed, but a release set names it, so its image stays."; return 0; }
  keep_or_mark "$version" "$(recorded_image_line "$version")"
}

# pick_image: writes to the removal file the image of the web version whose tests failed in this run, when it goes.
# Otherwise the file stays empty, and nothing is removed. With no failed version, nothing is looked up.
pick_image() {
  # wipe the file, or creates it if it doesn't exist yet
  local failed
  : > "$removal_file"
  failed=$(cat "$failed_mark" 2> /dev/null)
  [ -n "$failed" ] || { echo "No web version failed its tests in this run, so nothing is removed."; return 0; }
  pick_failed_image "$failed"
}

# remove_image: removes the picked image from the registry by its fingerprint, and does nothing when none was picked.
remove_image() {
  local digest
  digest=$(cat "$removal_file")
  [ -n "$digest" ] || return 0
  curl -sf -X DELETE "http://$registry/v2/$web_images/manifests/$digest" > /dev/null || { echo "Could not remove the image $digest."; return 1; }
  echo "Removed the image $digest."
}

# collect_garbage: frees the disk space of a removed image, inside the registry's container.
# It removes only the layers that no image points to, so every image that stays, and the promoted package, are kept.
collect_garbage() {
  [ -s "$removal_file" ] || { echo "Nothing was removed, so there is no disk space to free."; return 0; }
  "$docker" exec "$registry_container" registry garbage-collect /etc/distribution/config.yml > /dev/null || return 1
  echo "Disk space freed."
}

## Stages

# Each stage function gets its own name from run_stage, and passes it to each step.
# Use it as: run_stage "<name>" branch_check
branch_check() {
  local stage_name=$1
  step "$stage_name" "Claim the run" claim_lock "$lock_dir"
  step "$stage_name" "Check it is a test branch" check_test_branch "$branch"
  step "$stage_name" "Check everything is committed" check_committed
  step "$stage_name" "Check main has not moved past it" check_up_to_date
}

# Use it as: run_stage "<name>" desired_state_check
desired_state_check() {
  local stage_name=$1
  step "$stage_name" "Check the web pin has its fingerprint" check_pinned_fingerprint
  step "$stage_name" "Build the real stack" build_stack prod
  step "$stage_name" "Build the observability stack" build_stack observability
  step "$stage_name" "Build the test stack" build_stack test
}

# Use it as: run_stage "<name>" third_party_scan
third_party_scan() {
  local stage_name=$1
  step "$stage_name" "Check every chart has its files" check_charts
  step "$stage_name" "List the third-party images" list_images
  step "$stage_name" "Scan the images, minor findings" show_findings
  step "$stage_name" "Scan the images, high and critical findings" check_findings
}

# prepare_integration: checks the settings and shows the web version under test.
# Use it as: prepare_integration "<stage name>" "<version>"
prepare_integration() {
  local stage_name=$1 version=$2
  step "$stage_name" "Check the settings" check_settings
  step "$stage_name" "Find the web version" show_version "$version"
}

# test_integration: gets the tests of the web version under test, then runs them in the test stack.
# Use it as: test_integration "<stage name>" "<version>"
test_integration() {
  local stage_name=$1 version=$2
  step "$stage_name" "Check out the tests" checkout_tests "$version"
  step "$stage_name" "Install the tests" install_tests
  step "$stage_name" "Run the tests in the test stack" run_tests_marked "$version"
}

# Use it as: run_stage "<name>" integration_run
integration_run() {
  local stage_name=$1 version
  version=$(pinned_web_version)
  prepare_integration "$stage_name" "$version"
  test_integration "$stage_name" "$version"
}

# record_new_set: records the release set, which gives the commit its version, moves main forward, and deletes the test branch.
# Use it as: record_new_set "<stage name>" "<version>"
record_new_set() {
  local stage_name=$1 version=$2
  step "$stage_name" "Find the version" show_new_version "$version"
  step "$stage_name" "Record the release set" record_release_set "$version" "$(pinned_web_version)"
  step "$stage_name" "Move main forward" move_main
  step "$stage_name" "Delete the test branch" drop_test_branch "$branch"
}

# release_set: records a new release set, unless this commit already has one, such as on a re-run.
# Use it as: run_stage "<name>" release_set
release_set() {
  local stage_name=$1 released
  released=$(release_of_commit)
  [ -z "$released" ] || { echo "This commit already has release set $released. No new set is made."; return 0; }
  record_new_set "$stage_name" "$(next_version)"
}

# image_cleanup: removes the image of the web version whose tests failed in this run, when the web pipeline recorded it as a new image and no release set names the version, then frees its disk space. Every other image stays. It runs once per run: its mark stops clean_up from running it again. A failed step skips the steps after it, so the disk space is only freed after the removal worked.
# Use it as: run_stage "<name>" image_cleanup
image_cleanup() {
  local stage_name=$1
  touch "$cleanup_mark"
  step "$stage_name" "Find the failed image" pick_image
  step "$stage_name" "Remove the failed image" remove_image
  step "$stage_name" "Free the disk space" collect_garbage
}

######################
### Pipeline execution
######################

# "trap ... EXIT" runs clean_up whenever the pipeline ends: pass, fail or Ctrl-C.
# On a failed or stopped run, clean_up also runs image cleanup.
trap clean_up EXIT

run_stage "Branch check" branch_check
run_stage "Desired-state check" desired_state_check
run_stage "Third-party image scan" third_party_scan
run_stage "Integration run" integration_run
run_stage "Release set" release_set
run_stage "Image cleanup" image_cleanup

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
