#!/usr/bin/env bats
# Behavioral tests for pin.sh: each test runs the script in a throwaway gitops repo, with a mock kustomize. They check that a pin lands on its own test branch with the right commit, and that a pin that can't be made leaves nothing behind. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Pinning a version

# GIVEN main pins web 0.1.0
# WHEN pin.sh pins web 0.2.1
# THEN test/web-0.2.1 has the commit "Pin web version 0.2.1" with the image lines
# AND kustomize sets the web image to 0.2.1 with its fingerprint
@test "given main pins web 0.1.0, when pin.sh pins web 0.2.1, then test/web-0.2.1 has the commit \"Pin web version 0.2.1\" with the image lines and kustomize sets the web image to 0.2.1 with its fingerprint" {
  # Arrange
  fingerprint="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  note=$(printf 'Web image: %s (for cleanup purpose)\nWeb e2e image: sha256:bbbb (for cleanup purpose)' "$fingerprint")

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "$fingerprint" "$note"

  # Assert
  run git -C "$GITOPS" log -1 --format=%B test/web-0.2.1
  assert_output "$(printf 'Pin web version 0.2.1\n\n%s' "$note")"
  run grep --fixed-strings --line-regexp "kustomize edit set image localhost:5001/calendar-notes-web:0.2.1@$fingerprint" "$FAKE_LOG"
  assert_success
}

# Feature: Leaving nothing behind

# refused_pin is the shared test body, registered below once per case with bats_test_function, which gives each case its own name in the results.
# Use it as: refused_pin <uncommitted change: yes or no> "<fingerprint>"
refused_pin() {
  local change=$1 fingerprint=$2
  # Arrange
  if [ "$change" = yes ]; then echo "change" > "$GITOPS/unfinished.txt"; fi

  # Act
  run "$GITOPS/scripts/pin.sh" web 0.2.1 "$fingerprint" "Web image: $fingerprint (for cleanup purpose)"

  # Assert
  assert_failure
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

# GIVEN the folder has an uncommitted change
# WHEN pin.sh pins web 0.2.1
# THEN it fails
# AND no test/web-0.2.1 branch is made
bats_test_function --description "given the folder has an uncommitted change, when pin.sh pins web 0.2.1, then it fails and no test/web-0.2.1 branch is made" -- refused_pin yes "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

# GIVEN a fingerprint that is not a full sha256
# WHEN pin.sh pins web 0.2.1
# THEN it fails
# AND no test/web-0.2.1 branch is made
bats_test_function --description "given a fingerprint that is not a full sha256, when pin.sh pins web 0.2.1, then it fails and no test/web-0.2.1 branch is made" -- refused_pin no "sha256:abc"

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
