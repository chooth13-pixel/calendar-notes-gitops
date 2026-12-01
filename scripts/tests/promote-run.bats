#!/usr/bin/env bats
# Behavioral tests for promote.sh: each test runs the whole script in a throwaway gitops repo, with mock tools for flux and kubectl, a bare repo as its origin and a throwaway signing key. They check the happy path of a promotion, plus the refusal of a rejected release set. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Promotion

# GIVEN release set 0.2.5
# WHEN it is promoted with y
# THEN the promoted tag on origin is a signed tag on its commit
# AND the local promoted tag moves to it
@test "given release set 0.2.5, when it is promoted with y, then the promoted tag on origin is a signed tag on its commit and the local promoted tag moves to it" {
  # Arrange
  set_release_set 0.2.5 0.2.1
  released=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT="$released"

  # Act
  run "$GITOPS/scripts/promote.sh" release/0.2.5 <<< "y"

  # Assert
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse "promoted^{commit}"
  assert_output "$released"
  run git -C "$BATS_TEST_TMPDIR/origin.git" cat-file -p promoted
  assert_output --partial "BEGIN SSH SIGNATURE"
  run git -C "$GITOPS" rev-parse "promoted^{commit}"
  assert_output "$released"
}

# GIVEN release set 0.2.5
# WHEN it is promoted with y
# THEN the sync agent fetches the git source
@test "given release set 0.2.5, when it is promoted with y, then the sync agent fetches the git source" {
  # Arrange
  set_release_set 0.2.5 0.2.1
  export FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/scripts/promote.sh" release/0.2.5 <<< "y"

  # Assert
  run grep --fixed-strings --line-regexp "flux --context kind-calendar-notes reconcile source git calendar-notes-gitops" "$FAKE_LOG"
  assert_success
}

# Feature: Rejected release sets

# GIVEN release set 0.2.5 marked rejected
# WHEN it is promoted with y
# THEN nothing is pushed to origin
@test "given release set 0.2.5 marked rejected, when it is promoted with y, then nothing is pushed to origin" {
  # Arrange
  set_release_set 0.2.5 0.2.1
  set_rejected 0.2.5 "Web 0.2.1 loses events on save"

  # Act
  run "$GITOPS/scripts/promote.sh" release/0.2.5 <<< "y"

  # Assert
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse --verify --quiet refs/tags/promoted
  assert_failure
}
