#!/usr/bin/env bash
#
# The calendar-notes-gitops pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Branch check:        one run at a time: a run that finds another going fails. The run is on a test branch (test/<name>),
#                        everything is committed, and main has not moved past it.
#   Desired-state check: every app is pinned with its own registry fingerprint, and the real stack's apps (prod/), its observability stack (observability/) and the test stack (test/) all build.
#                        base/ is built as part of both. It needs no cluster.
#                        An app is any image named localhost:5001/calendar-notes-<app> in base/kustomization.yaml, such as calendar-notes-web. Everything else about an app follows from its name.
#   Third-party image scan: every image the real stack names, other than the app images, is scanned for known security problems,
#                        including the images inside every chart, which Helm fills in from its observability/<name>-chart.yaml, <name>.yaml and <name>-values.yaml. Lower findings are only shown.
#                        High and critical findings stop the run, unless listed in .trivyignore.yaml with a reason and an end date, or stated not affected in vex.openvex.json. It needs Helm, Trivy and the internet.
#   Integration run:     every pinned app's end-to-end tests run in a fresh test stack, which is always wiped. They come from the app's test image, calendar-notes-<app>-e2e, at the same version as the app,
#                        which Docker starts on this machine, on the cluster's network. It needs PIPELINE_KUBECONFIG and Docker.
#   Release set:         a release set tag records each app's version and this repo's next version,
#                        which passed together, and main moves forward to the commit. The folder then switches to main, and the test branch is deleted.
#   Image cleanup:       removes the image and the test image of each app version whose tests failed in this run, by the fingerprints its pipeline recorded in its "Pin <app> version" commit, when it recorded them as new and no release set names the version. Then it frees their disk space. Every other image stays.
#                        It runs after every run that held the lock: pass, fail or Ctrl-C.
#                        It needs curl and Docker only when it removes an image.
#
# Its script conventions are in SCRIPTS.md.

########################
### Pipeline definitions
########################

# (-u) treat an unset variable as an error, and (-o pipefail) treat a chain of commands joined by "|" fail when any command in it fails.
set -uo pipefail

# Move to the repo folder, one up from the folder this script lives in, so it works from any folder.
cd "$(dirname "$0")/.."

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

# The cluster's Docker network, which kind makes, and the test stack's address on it: its node port on the cluster's node, as the test stack sets it. A test image runs in its own container, where localhost is the container itself, so it reaches the test stack through the cluster's network instead of this machine's localhost:8081.
readonly cluster_network="kind"
readonly test_address="http://calendar-notes-control-plane:30081"

# The lock that keeps pipeline runs one at a time. It lives in the system's temp folder, outside the repos.
readonly lock_dir="${TMPDIR:-/tmp}/calendar-notes-integration.lock"

# Files in the lock, so each lasts only as long as the run that holds it.
# failed_mark names each app and version whose tests failed in this run, one "<app> <version>" per line. cleanup_mark shows image cleanup has started.
# removal_file holds each image image cleanup removes, one "<repository> <fingerprint>" per line, and is empty when none goes.
readonly failed_mark="$lock_dir/failed-version"
readonly cleanup_mark="$lock_dir/cleanup-started"
readonly removal_file="$lock_dir/image-to-remove"
# images_file lists the third-party images that the image scan checks, one per line.
readonly images_file="$lock_dir/third-party-images"

# The local image registry, the start of every app's repository name in it, and the container it runs in. An app's image is calendar-notes-<app>, and its test image calendar-notes-<app>-e2e.
readonly registry="localhost:5001"
readonly app_prefix="calendar-notes-"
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

## Apps

# pinned_apps: prints each pinned app once as "<app> <version> <fingerprint>", such as "web 0.2.1 sha256:...", with "-" when it has no fingerprint. Kustomize builds base/ and joins each image's version and fingerprint into the container's image line, such as "image: localhost:5001/calendar-notes-web:0.2.1@sha256:...", so the lines read are exactly what every stack runs, and kustomize does the YAML reading.
# The sed keeps only image lines of localhost:5001/calendar-notes-<app> images, and splits each into the app, the version and the fingerprint.
pinned_apps() {
  "$kubectl" kustomize base | sed -nE "s#^[[:space:]-]*image:[[:space:]]*\"?$registry/$app_prefix([^:@\"[:space:]]+):([^@\"[:space:]]+)(@([^\"[:space:]]+))?.*#\1 \2 \4#p" | sort -u | awk '{ print $1, $2, ($3 == "" ? "-" : $3) }'
}

## Branch check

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

## Desired state

# check_pinned_fingerprints: fails unless every app in base/kustomization.yaml is pinned with its own registry fingerprint, a "digest: sha256:<64 hex characters>" line, so every stack runs exactly the build that passed, and names each app that is not. A version alone can name another build on a node that holds an older image under the same version. It also fails when no app is pinned at all.
check_pinned_fingerprints() {
  local missing
  [ -n "$(pinned_apps)" ] || { echo "base/kustomization.yaml pins no app (no localhost:5001/calendar-notes-<app> image)."; return 1; }
  missing=$(pinned_apps | grep -Ev ' sha256:[0-9a-f]{64}$' | cut -d ' ' -f 1 | paste -sd ',' - | sed 's/,/, /g')
  [ -z "$missing" ] && echo "Every app has its fingerprint." && return 0
  echo "base/kustomization.yaml pins these apps without their registry fingerprint: $missing. Pin app versions with pin.sh, which writes both."; return 1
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
# It extract the values from Flux's yaml format into Helm's command format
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

# list_images: writes every third-party image to the images file, once each and without the app images, which their own pipelines scan, then shows them.
# It fails when a file does not build, or when no image is found, because the real stack always names some.
list_images() {
  local images
  images=$(image_lines) || return 1
  grep -v "^$registry/$app_prefix" <<< "$images" | sort -u > "$images_file"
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
  check_setting PIPELINE_KUBECONFIG
}

# show_apps: prints each app under test with its version, and fails when no app is pinned.
show_apps() {
  local apps
  apps=$(pinned_apps)
  [ -n "$apps" ] || { echo "No app is pinned in base/kustomization.yaml."; return 1; }
  awk '{ print "Testing " $1 " version " $2 "." }' <<< "$apps"
}

# run_tests: runs one app's end-to-end tests in a fresh test stack, which test-stack.sh always wipes. Docker starts the app's test image, at the app's version, on the cluster's network, and removes the container when it ends. Docker fetches the image from the registry the first time.
# The test image runs the tests against BASE_URL. "--init" passes Ctrl-C on to the tests, and "--ipc=host" gives the browser the shared memory it needs. Each test gets a fresh browser profile, so browser storage starts empty.
# Use it as: run_tests "<app>" "<version>"
run_tests() {
  local app=$1 version=$2
  ./scripts/test-stack.sh "$docker" run --rm --init --ipc=host --network "$cluster_network" -e BASE_URL="$test_address" "$registry/$app_prefix$app-e2e:$version"
}

# run_tests_marked: runs one app's tests, and marks that app's version as failed when the tests themselves fail.
# test-stack.sh ends with 1 when the tests fail, and with 3 when the test stack could not be made,
# so a stopped cluster or a Ctrl-C never marks a version. Docker's own errors, such as a missing test image, end with 125 or more, so they never mark one either.
# Use it as: run_tests_marked "<app>" "<version>"
run_tests_marked() {
  local app=$1 version=$2 result
  run_tests "$app" "$version"
  result=$?
  [ "$result" -eq 1 ] && echo "$app $version" >> "$failed_mark"
  return "$result"
}

# test_apps: runs each pinned app's tests in the test stack, one app at a time. The first app whose tests fail stops the run.
# "< /dev/null" keeps the tests from reading the list of apps the loop reads.
# Use it as: test_apps "<stage name>"
test_apps() {
  local stage_name=$1 app version fingerprint
  while read -r app version fingerprint; do
    step "$stage_name" "Run the $app tests in the test stack" run_tests_marked "$app" "$version" < /dev/null
  done <<< "$(pinned_apps)"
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

# release_lines: prints one release set line per pinned app, such as "calendar-notes-web: 0.2.1".
release_lines() {
  pinned_apps | awk -v prefix="$app_prefix" '{ print prefix $1 ": " $2 }'
}

# record_release_set: records the release set as an annotated tag on the current commit, naming this repo's version and each app's version, one line each.
# The tag's name carries this repo's version. A tag that already exists makes git fail, so a version is never reused.
# Use it as: record_release_set "<version>"
record_release_set() {
  local version=$1 lines
  lines=$(release_lines)
  git tag -a "release/$version" -m "Release set $version" -m "calendar-notes-gitops: $version" -m "$lines" || return 1
  echo "Release set release/$version: calendar-notes-gitops $version, $(paste -sd ',' - <<< "$lines" | sed 's/,/, /g; s/: / /g')."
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

# record_new_set: records the release set, which gives the commit its version, moves main forward, and deletes the test branch.
# Use it as: record_new_set "<stage name>" "<version>"
record_new_set() {
  local stage_name=$1 version=$2
  step "$stage_name" "Find the version" show_new_version "$version"
  step "$stage_name" "Record the release set" record_release_set "$version"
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
  released_versions "$app" | grep -qxF "$version"
}

# app_label: prints the app's name with its first letter in capitals, such as "Web" for web, as the image lines start with it. "tr" does it, because older bash can't change case by itself.
# Use it as: app_label "<app>"
app_label() {
  local app=$1
  echo "$(tr '[:lower:]' '[:upper:]' <<< "${app:0:1}")${app:1}"
}

# recorded_line: prints one image line that the app's pipeline added to the "Pin <app> version <version>" commit, or nothing when the commit has none. The label is "<App> image" for the app's image, such as "Web image", and "<App> e2e image" for its test image. The line is "<label>: <fingerprint> (for cleanup purpose)" for a new image, and "<label>: Existing image reused (no cleanup needed)" for an image an earlier version has too. "${version//./\\.}" puts a "\" before each dot, so the dots match only dots.
# Use it as: recorded_line "<app>" "<version>" "<label>"
recorded_line() {
  local app=$1 version=$2 label=$3
  git log -1 --format=%B --grep="^Pin $app version ${version//./\\.}\$" | grep -m 1 "^$label: "
}

# image_stays_reason: prints why the image with this image line stays, or nothing when it goes. Only a new image, with its fingerprint, goes.
# Use it as: image_stays_reason "<image line>" "<label>"
image_stays_reason() {
  local line=$1 label=$2
  [ -z "$line" ] && echo "no \"$label\" line was recorded for it" && return 0
  [ "$line" = "$label: Existing image reused (no cleanup needed)" ] && echo "it reuses an image an earlier version has too" && return 0
  [[ "$line" == "$label: sha256:"* ]] || echo "its \"$label\" line is not one this script knows (\"$line\")"
}

# line_fingerprint: prints the fingerprint on a new image's line, the first word after "<label>: ".
# "${line#"$label: "}" removes "<label>: " from the start, and "%% *" drops everything from the first space on, such as "(for cleanup purpose)".
# Use it as: line_fingerprint "<image line>" "<label>"
line_fingerprint() {
  local line=$1 label=$2 rest
  rest=${line#"$label: "}
  echo "${rest%% *}"
}

# keep_or_mark: says why one image of the failed version stays, or adds its repository and fingerprint to the removal file.
# Use it as: keep_or_mark "<app>" "<version>" "<label>" "<repository>"
keep_or_mark() {
  local app=$1 version=$2 label=$3 repository=$4 line reason
  line=$(recorded_line "$app" "$version" "$label")
  reason=$(image_stays_reason "$line" "$label")
  [ -n "$reason" ] && echo "$app version $version failed, but $reason, so $repository:$version stays." && return 0
  echo "$repository $(line_fingerprint "$line" "$label")" >> "$removal_file" && echo "$app version $version failed and made a new image, $repository:$version ($(line_fingerprint "$line" "$label")), which will be removed."
}

# pick_failed_images: adds the failed app version's image and test image to the removal file, unless they must stay.
# Use it as: pick_failed_images "<app>" "<version>"
pick_failed_images() {
  local app=$1 version=$2
  is_released "$app" "$version" && { echo "$app version $version failed, but a release set names it, so its images stay."; return 0; }
  keep_or_mark "$app" "$version" "$(app_label "$app") image" "$app_prefix$app"
  keep_or_mark "$app" "$version" "$(app_label "$app") e2e image" "$app_prefix$app-e2e"
}

# pick_images: writes to the removal file the images of each app version whose tests failed in this run, when they go.
# Otherwise the file stays empty, and nothing is removed. With no failed version, nothing is looked up.
pick_images() {
  local app version
  # wipe the file, or creates it if it doesn't exist yet
  : > "$removal_file"
  [ -s "$failed_mark" ] || { echo "No app failed its tests in this run, so nothing is removed."; return 0; }
  while read -r app version; do pick_failed_images "$app" "$version"; done < "$failed_mark"
}

# remove_one: removes one image from the registry by its repository and fingerprint.
# Use it as: remove_one "<repository>" "<fingerprint>"
remove_one() {
  local repository=$1 digest=$2
  curl -sf -X DELETE "http://$registry/v2/$repository/manifests/$digest" > /dev/null || { echo "Could not remove $repository image $digest."; return 1; }
  echo "Removed $repository image $digest."
}

# remove_images: removes every picked image, and does nothing when none was picked. It tries them all before it fails, so one that can't be removed doesn't keep the others.
remove_images() {
  local repository digest result=0
  while read -r repository digest; do remove_one "$repository" "$digest" || result=1; done < "$removal_file"
  return "$result"
}

# collect_garbage: frees the disk space of a removed image, inside the registry's container.
# It removes only the layers that no image points to, so every image that stays is kept.
collect_garbage() {
  [ -s "$removal_file" ] || { echo "Nothing was removed, so there is no disk space to free."; return 0; }
  "$docker" exec "$registry_container" registry garbage-collect /etc/distribution/config.yml > /dev/null || return 1
  echo "Disk space freed."
}

## Run end

# finish_failed_run: runs image cleanup for a run that failed or was stopped before its own image cleanup stage, then says the run did not pass, so image cleanup's own PASSED line isn't read as the run's result.
# Image cleanup runs in a subshell "( )", so a failure in it ends only the subshell, and the rest still runs.
finish_failed_run() {
  ( run_stage "Image cleanup" image_cleanup )
  printf '\n%s\n' "Pipeline failed or was stopped ($((SECONDS - run_start))s). See the FAILED line above, if any."
}

# owns_lock: succeeds when this run holds the lock.
owns_lock() {
  [ "$(cat "$lock_dir/pid" 2> /dev/null)" = "$$" ]
}

# clean_up: runs when the pipeline ends, however it ends. It finishes a run that didn't reach its own image cleanup stage, then frees the lock. It only acts when this run holds the lock, so a run that found another going leaves that run alone.
clean_up() {
  owns_lock || return 0
  [ -e "$cleanup_mark" ] || finish_failed_run
  rm -rf "$lock_dir"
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
  step "$stage_name" "Check every app is pinned with its fingerprint" check_pinned_fingerprints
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

# Use it as: run_stage "<name>" integration_run
integration_run() {
  local stage_name=$1
  step "$stage_name" "Check the settings" check_settings
  step "$stage_name" "Find the apps" show_apps
  test_apps "$stage_name"
}

# release_set: records a new release set, unless this commit already has one, such as on a re-run.
# Use it as: run_stage "<name>" release_set
release_set() {
  local stage_name=$1 released
  released=$(release_of_commit)
  [ -z "$released" ] || { echo "This commit already has release set $released. No new set is made."; return 0; }
  record_new_set "$stage_name" "$(next_version)"
}

# image_cleanup: removes the image and test image of each app version whose tests failed in this run, when its pipeline recorded them as new and no release set names the version, then frees their disk space. Every other image stays. It runs once per run: its mark stops clean_up from running it again. A failed step skips the steps after it, so the disk space is only freed after the removal worked.
# Use it as: run_stage "<name>" image_cleanup
image_cleanup() {
  local stage_name=$1
  touch "$cleanup_mark"
  step "$stage_name" "Find the failed images" pick_images
  step "$stage_name" "Remove the failed images" remove_images
  step "$stage_name" "Free the disk space" collect_garbage
}

######################
### Pipeline execution
######################

# "trap ... EXIT" runs clean_up whenever the pipeline ends: pass, fail or Ctrl-C.
# On a failed or stopped run, clean_up also runs image cleanup.
trap clean_up EXIT
# "trap ... INT" ends the run on Ctrl-C as soon as the command running then returns, with 130, the usual code for Ctrl-C. Without it, bash only stops when that command was killed by the signal, and a tool that catches Ctrl-C and exits with an error, such as Trivy, would let the run carry on, as in the scan loop, which goes on to the next image. clean_up still runs, because the run ends through EXIT.
trap 'exit 130' INT

run_stage "Branch check" branch_check
run_stage "Desired-state check" desired_state_check
run_stage "Third-party image scan" third_party_scan
run_stage "Integration run" integration_run
run_stage "Release set" release_set
run_stage "Image cleanup" image_cleanup

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
