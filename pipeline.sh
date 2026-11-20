#!/usr/bin/env bash
#
# The reminder-manifest pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Branch check:        the run is on a test branch (test/<name>), everything is committed, and main has not moved past it.
#   Desired-state check: the real stack (prod/) and the test stack (test/) both build.
#                        base/ is built as part of both. It needs no cluster.
#   Integration run:     the end-to-end tests of the pinned web version run in a fresh test stack,
#                        which is always wiped. One run at a time: a run that finds another going fails.
#                        It needs WEB_REPO, PIPELINE_KUBECONFIG, Node and npm.
#   Release set:         a release set tag records the web version and this repo's next version,
#                        which passed together, and main moves forward to the commit.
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

# The reminder-web repo folder, where the end-to-end tests live. Checked by the integration run.
readonly web_repo="${WEB_REPO:-}"

# The test stack's address on this machine, as in test-stack.sh.
readonly test_address="http://localhost:8081"

# The lock that keeps integration runs one at a time, and the temporary checkout of the tests.
# Both live in the system's temp folder, outside the repos.
readonly lock_dir="${TMPDIR:-/tmp}/reminder-integration.lock"
readonly tests_dir="${TMPDIR:-/tmp}/reminder-integration-tests"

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

# build_stack: builds one stack's desired state, and fails when it does not build.
# The built files are not needed, so they are hidden. Errors still show, because they go to stderr.
# Use it as: build_stack "<folder>"
build_stack() {
  local folder=$1
  "$kubectl" kustomize "$folder" > /dev/null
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
  mkdir "$lock" 2> /dev/null || { echo "Another integration run is going. Try again when it ends."; return 1; }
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
# A worktree is a second checkout that shares the repo, so the reminder-web folder itself is not touched.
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

# clean_up: runs when the pipeline ends, however it ends. It removes the tests' checkout and frees the lock,
# but only when this run holds the lock, so a run that found another going leaves that run alone.
clean_up() {
  owns_lock || return 0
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
  git tag -a "release/$version" -m "Release set $version" -m "reminder-manifest: $version" -m "reminder-web: $web_version" || return 1
  echo "Release set release/$version: reminder-manifest $version, reminder-web $web_version."
}

# move_main: moves main forward to the current commit.
# "git fetch . HEAD:main" only fast-forwards main, and refuses anything else.
move_main() {
  git fetch --quiet . HEAD:main || return 1
  echo "main is now at $(git rev-parse --short HEAD)."
}

# release_of_commit: prints the release set tag on the current commit, or nothing when it has none.
release_of_commit() {
  git tag --points-at HEAD --list 'release/*' | head -n 1
}

## Stages

# Each stage function gets its own name from run_stage, and passes it to each step.
# Use it as: run_stage "<name>" branch_check
branch_check() {
  local stage_name=$1
  step "$stage_name" "Check it is a test branch" check_test_branch "$branch"
  step "$stage_name" "Check everything is committed" check_committed
  step "$stage_name" "Check main has not moved past it" check_up_to_date
}

# Use it as: run_stage "<name>" desired_state_check
desired_state_check() {
  local stage_name=$1
  step "$stage_name" "Build the real stack" build_stack prod
  step "$stage_name" "Build the test stack" build_stack test
}

# prepare_integration: checks the settings, claims the run and shows the web version under test.
# Use it as: prepare_integration "<stage name>" "<version>"
prepare_integration() {
  local stage_name=$1 version=$2
  step "$stage_name" "Check the settings" check_settings
  step "$stage_name" "Claim the run" claim_lock "$lock_dir"
  step "$stage_name" "Find the web version" show_version "$version"
}

# test_integration: gets the tests of the web version under test, then runs them in the test stack.
# Use it as: test_integration "<stage name>" "<version>"
test_integration() {
  local stage_name=$1 version=$2
  step "$stage_name" "Check out the tests" checkout_tests "$version"
  step "$stage_name" "Install the tests" install_tests
  step "$stage_name" "Run the tests in the test stack" run_tests
}

# Use it as: run_stage "<name>" integration_run
integration_run() {
  local stage_name=$1 version
  version=$(pinned_web_version)
  prepare_integration "$stage_name" "$version"
  test_integration "$stage_name" "$version"
}

# record_new_set: records the release set, which gives the commit its version, and moves main forward.
# Use it as: record_new_set "<stage name>" "<version>"
record_new_set() {
  local stage_name=$1 version=$2
  step "$stage_name" "Find the version" show_new_version "$version"
  step "$stage_name" "Record the release set" record_release_set "$version" "$(pinned_web_version)"
  step "$stage_name" "Move main forward" move_main
}

# release_set: records a new release set, unless this commit already has one, such as on a re-run.
# Use it as: run_stage "<name>" release_set
release_set() {
  local stage_name=$1 released
  released=$(release_of_commit)
  [ -z "$released" ] || { echo "This commit already has release set $released. No new set is made."; return 0; }
  record_new_set "$stage_name" "$(next_version)"
}

######################
### Pipeline execution
######################

# "trap ... EXIT" runs clean_up whenever the pipeline ends: pass, fail or Ctrl-C.
trap clean_up EXIT

run_stage "Branch check" branch_check
run_stage "Desired-state check" desired_state_check
run_stage "Integration run" integration_run
run_stage "Release set" release_set

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
