#!/usr/bin/env bash
#
# The reminder-manifest pipeline. Stages run fastest first, and a failing stage stops the run.
#
#   Desired-state check: the real stack (prod/) and the test stack (test/) both build.
#                        base/ is built as part of both. It needs no cluster.
#
# Each function's body has five lines of code or fewer, so each one does a single job.
# A function's first line names its arguments, such as "local folder=$1".
# No function changes a global variable. Values set at the top level are read-only, and everything else is passed as an argument or kept in a function's local variables.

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

## Stages

# Each stage function gets its own name from run_stage, and passes it to each step.
# Use it as: run_stage "<name>" desired_state_check
desired_state_check() {
  local stage_name=$1
  step "$stage_name" "Build the real stack" build_stack prod
  step "$stage_name" "Build the test stack" build_stack test
}

######################
### Pipeline execution
######################

run_stage "Desired-state check" desired_state_check

printf '\n%s\n' "Pipeline passed ($((SECONDS - run_start))s)."
