#!/usr/bin/env bash
#
# The reminder-manifest pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Desired-state check: the real stack (prod/) and the test stack (test/) both build.
#                        base/ is built as part of both. It needs no cluster.
#   Integration run:     the end-to-end tests of the pinned web version run in a fresh test stack,
#                        which is always wiped. One run at a time: a run that finds another going fails.
#                        It needs WEB_REPO, PIPELINE_KUBECONFIG, Node and npm.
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

## Stages

# Each stage function gets its own name from run_stage, and passes it to each step.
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

######################
### Pipeline execution
######################

# "trap ... EXIT" runs clean_up whenever the pipeline ends: pass, fail or Ctrl-C.
trap clean_up EXIT

run_stage "Desired-state check" desired_state_check
run_stage "Integration run" integration_run

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
