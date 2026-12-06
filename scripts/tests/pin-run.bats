#!/usr/bin/env bats
# Behavioral tests for pin.sh: each test runs the script in a throwaway gitops repo, with a mock kustomize and a mock .githooks/start-pipeline. They check that a pin lands on its own test branch with the right commit, that it starts the pipeline in a clean folder and leaves it blocked in a folder with uncommitted changes, and that a pin that can't be made leaves nothing behind. The layout follows TESTS.md.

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
# THEN it ends with 2, saying its pipeline is blocked
# AND test/web-0.2.1 has the commit "chore: pin web version 0.2.1"
# AND the folder is still on main with its uncommitted change
# AND no pipeline is started
# AND no worktree is left
@test "given the folder has an uncommitted change on main, when pin.sh pins web 0.2.1, then it ends with 2, saying its pipeline is blocked and test/web-0.2.1 has the commit \"chore: pin web version 0.2.1\" and the folder is still on main with its uncommitted change and no pipeline is started and no worktree is left" {
  # Arrange
  echo "change" > "$GITOPS/unfinished.txt"

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Web image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa (for cleanup purpose)"

  # Assert
  assert_equal "$status" 2
  assert_output --partial "Its pipeline is blocked: calendar-notes-gitops has uncommitted changes."
  assert_equal "$(git -C "$GITOPS" log -1 --format=%s test/web-0.2.1)" "chore: pin web version 0.2.1"
  assert_equal "$(git -C "$GITOPS" branch --show-current)" "main"
  assert_equal "$(cat "$GITOPS/unfinished.txt")" "change"
  run grep --fixed-strings "start-pipeline" "$FAKE_LOG"
  assert_failure
  assert_equal "$(git -C "$GITOPS" worktree list | grep -c .)" 1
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
