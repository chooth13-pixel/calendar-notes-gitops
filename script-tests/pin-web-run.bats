#!/usr/bin/env bats
# Behavioral tests for pin-web.sh: each test runs the script in a throwaway gitops repo, with a mock kustomize. They check that a pin lands on its own test branch with the right commit, and that a pin that can't be made leaves nothing behind. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

@test "given main pins web 0.1.0, when pin-web.sh pins 0.2.1, then test/web-0.2.1 has the commit \"Pin web version 0.2.1\" with the image line" {
  # Arrange
  fingerprint="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  # Act
  run "$GITOPS/pin-web.sh" 0.2.1 "$fingerprint" "Image: $fingerprint"

  # Assert
  run git -C "$GITOPS" log -1 --format=%B test/web-0.2.1
  assert_output "$(printf 'Pin web version 0.2.1\n\nImage: %s' "$fingerprint")"
}

@test "given main pins web 0.1.0, when pin-web.sh pins 0.2.1, then kustomize sets the web image to 0.2.1 with its fingerprint" {
  # Arrange
  fingerprint="sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  # Act
  run "$GITOPS/pin-web.sh" 0.2.1 "$fingerprint" "Image: $fingerprint"

  # Assert
  run grep --fixed-strings --line-regexp "kustomize edit set image localhost:5001/calendar-notes-web:0.2.1@$fingerprint" "$FAKE_LOG"
  assert_success
}

@test "given the folder has an uncommitted change, when pin-web.sh pins 0.2.1, then it fails and no test/web-0.2.1 branch is made" {
  # Arrange
  echo "change" > "$GITOPS/unfinished.txt"

  # Act
  run "$GITOPS/pin-web.sh" 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  # Assert
  assert_failure
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

@test "given a fingerprint that is not a full sha256, when pin-web.sh pins 0.2.1, then it fails and no test/web-0.2.1 branch is made" {
  # Act
  run "$GITOPS/pin-web.sh" 0.2.1 sha256:abc "Image: sha256:abc"

  # Assert
  assert_failure
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}

@test "given kustomize fails, when pin-web.sh pins 0.2.1, then the folder is back on main and no test/web-0.2.1 branch is left" {
  # Arrange
  export KUSTOMIZE=false

  # Act
  run "$GITOPS/pin-web.sh" 0.2.1 "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "Image: sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

  # Assert
  assert_failure
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
  run git -C "$GITOPS" rev-parse --verify --quiet refs/heads/test/web-0.2.1
  assert_failure
}
