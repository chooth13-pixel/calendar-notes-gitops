#!/usr/bin/env bats
# Behavioral tests for promote.sh: each test runs the whole script in a throwaway gitops repo, with stand-in tools for flux, kubectl and curl. They check the happy path of a promotion. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

@test "given release set 0.2.5, when it is promoted with y, then the promoted package is pushed to Flux labelled with it" {
  # Arrange
  set_release_set 0.2.5 0.2.1
  released=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/promote.sh" release/0.2.5 <<< "y"

  # Assert
  run grep --fixed-strings --line-regexp "flux push artifact oci://localhost:5001/calendar-notes-gitops:promoted --path=$TMPDIR/calendar-notes-promote --source=calendar-notes-gitops --revision=release/0.2.5@sha1:$released" "$FAKE_LOG"
  assert_success
}

@test "given release set 0.2.5, when it is promoted with y, then the local promoted tag moves to it" {
  # Arrange
  set_release_set 0.2.5 0.2.1
  released=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/promote.sh" release/0.2.5 <<< "y"

  # Assert
  run git -C "$GITOPS" rev-parse "promoted^{commit}"
  assert_output "$released"
}
