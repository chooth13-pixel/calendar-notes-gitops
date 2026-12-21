#!/usr/bin/env bats
# Behavioral tests for pin.sh: each test runs the script in a throwaway gitops repo, with a mock kustomize and a mock .githooks/start-pipeline. They check:
# - that a pin lands on its own test branch with the right commit
# - that it starts the pipeline in a clean folder and refuses a folder with uncommitted changes
# - that --check only answers whether the folder is ready
# - that a failed run says whether the end-to-end tests failed, puts the folder back on main and deletes the test branch
# - that a pin that can't be made leaves nothing behind
# The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Pinning a version

# GIVEN main pins web 0.1.0
# WHEN pin.sh pins web 0.2.1
# THEN test/web-0.2.1 has the commit "chore: pin web version 0.2.1" with the image lines
# AND kustomize sets the web image to 0.2.1 with its fingerprint
@test "given main pins web 0.1.0, when pin.sh pins web 0.2.1, then test/web-0.2.1 has the commit \"chore: pin web version 0.2.1\" with the image lines and kustomize sets the web image to 0.2.1 with its fingerprint" {
  # Arrange
  fingerprint="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  note=$(printf 'Web image: %s (for cleanup purpose)\nWeb e2e image: sha256:bbbb (for cleanup purpose)' "$fingerprint")

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "$fingerprint" "$note"

  # Assert
  run git -C "$GITOPS" log -1 --format=%B test/web-0.2.1
  assert_output "$(printf 'chore: pin web version 0.2.1\n\n%s' "$note")"
  run grep --fixed-strings --line-regexp "kustomize edit set image localhost:5001/calendar-notes-web:0.2.1@$fingerprint" "$FAKE_LOG"
  assert_success
}

# Feature: Starting the pipeline

# GIVEN a clean folder on main
# WHEN pin.sh pins web 0.2.1
# THEN it starts the pipeline on test/web-0.2.1
# AND it passes
@test "given a clean folder on main, when pin.sh pins web 0.2.1, then it starts the pipeline on test/web-0.2.1 and it passes" {
  # Arrange: the shared setup leaves the folder clean on main.

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_success
  run grep --fixed-strings --line-regexp "start-pipeline on test/web-0.2.1" "$FAKE_LOG"
  assert_success
}

# GIVEN the folder has an uncommitted change on main
# WHEN pin.sh pins web 0.2.1
# THEN it ends with 1, saying the folder has uncommitted changes
# AND no test/web-0.2.1 branch is made
# AND the folder is still on main with its uncommitted change
# AND no pipeline is started
@test "given the folder has an uncommitted change on main, when pin.sh pins web 0.2.1, then it ends with 1, saying the folder has uncommitted changes and no test/web-0.2.1 branch is made and the folder is still on main with its uncommitted change and no pipeline is started" {
  # Arrange
  echo "change" > "$GITOPS/unfinished.txt"

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_failure 1
  assert_output --partial "calendar-notes-gitops has uncommitted changes. Commit or remove them first."
  assert_equal "$(git -C "$GITOPS" branch --show-current)" "main"
  assert_equal "$(cat "$GITOPS/unfinished.txt")" "change"
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
  run grep --fixed-strings "start-pipeline" "$FAKE_LOG"
  assert_failure
}

# GIVEN a clean folder on main
# WHEN pin.sh --check runs
# THEN it passes
# AND no branch is made
@test "given a clean folder on main, when pin.sh --check runs, then it passes and no branch is made" {
  # Arrange: the shared setup leaves the folder clean on main.

  # Act
  run "$GITOPS/scripts/pin.sh" --check

  # Assert
  assert_success
  assert_equal "$(git -C "$GITOPS" branch --list | grep -c .)" 1
}

# GIVEN the folder has an uncommitted change on main
# WHEN pin.sh --check runs
# THEN it ends with 1, saying the folder has uncommitted changes
# AND the folder is still on main with its uncommitted change
@test "given the folder has an uncommitted change on main, when pin.sh --check runs, then it ends with 1, saying the folder has uncommitted changes and the folder is still on main with its uncommitted change" {
  # Arrange
  echo "change" > "$GITOPS/unfinished.txt"

  # Act
  run "$GITOPS/scripts/pin.sh" --check

  # Assert
  assert_failure 1
  assert_output "calendar-notes-gitops has uncommitted changes. Commit or remove them first."
  assert_equal "$(git -C "$GITOPS" branch --show-current)" "main"
  assert_equal "$(cat "$GITOPS/unfinished.txt")" "change"
}

# Feature: Leaving nothing behind

# refused_pin is the shared test body, registered below once per case with bats_test_function, which gives each case its own name in the results.
# Use it as: refused_pin "<fingerprint>"
refused_pin() {
  local fingerprint=$1
  # Arrange: the shared setup leaves the folder clean on main.

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "$fingerprint" "Web image: $fingerprint (for cleanup purpose)"

  # Assert
  assert_failure
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

# GIVEN a fingerprint that is not a full sha256
# WHEN pin.sh pins web 0.2.1
# THEN it fails
# AND no test/web-0.2.1 branch is made
bats_test_function --description "given a fingerprint that is not a full sha256, when pin.sh pins web 0.2.1, then it fails and no test/web-0.2.1 branch is made" -- refused_pin "sha256:abc"

# GIVEN main pins web 0.1.0
# WHEN pin.sh pins web 0.2.1
# AND kustomize fails
# THEN the folder is back on main
# AND no test/web-0.2.1 branch is left
@test "given main pins web 0.1.0, when pin.sh pins web 0.2.1 and kustomize fails, then the folder is back on main and no test/web-0.2.1 branch is left" {
  # Arrange
  export KUSTOMIZE=false

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_failure
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

# Feature: A failed run

# GIVEN a clean folder on main
# WHEN pin.sh pins web 0.2.1
# AND the pipeline's end-to-end tests fail
# THEN it ends with 3, with a warning that names where the pipeline failed
# AND the folder is back on main
# AND test/web-0.2.1 is deleted
@test "given a clean folder on main, when pin.sh pins web 0.2.1 and the pipeline's end-to-end tests fail, then it ends with 3, with a warning that names where the pipeline failed and the folder is back on main and test/web-0.2.1 is deleted" {
  # Arrange
  export FAKE_PIPELINE_RESULT=3 FAKE_PIPELINE_FAILED='Integration run, at "Run the web tests in the test stack". The run stops here.'

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_failure 3
  assert_output --partial "WARNING: calendar-notes-gitops's pipeline failed: FAILED: Integration run, at \"Run the web tests in the test stack\". The run stops here."
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

# GIVEN a clean folder on main
# WHEN pin.sh pins web 0.2.1
# AND the pipeline fails outside the end-to-end tests
# THEN it ends with 3, with a warning that names where the pipeline failed
# AND the folder is back on main
# AND test/web-0.2.1 is deleted
@test "given a clean folder on main, when pin.sh pins web 0.2.1 and the pipeline fails outside the end-to-end tests, then it ends with 3, with a warning that names where the pipeline failed and the folder is back on main and test/web-0.2.1 is deleted" {
  # Arrange
  export FAKE_PIPELINE_RESULT=1 FAKE_PIPELINE_FAILED='Integration run, at "Make the test stack". The run stops here.'

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_failure 3
  assert_output --partial "WARNING: calendar-notes-gitops's pipeline failed: FAILED: Integration run, at \"Make the test stack\". The run stops here."
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}
