#!/usr/bin/env bats
# Behavioral tests for main-check.sh: each test runs the script in a throwaway gitops repo. They check that a folder that can take a test version passes, and that one that can't is refused, with the reason. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Ready for a test version

# GIVEN a gitops folder with nothing uncommitted
# WHEN main-check.sh runs
# THEN it passes
@test "given a gitops folder with nothing uncommitted, when main-check.sh runs, then it passes" {
  # Arrange: the shared setup leaves the folder with nothing uncommitted.

  # Act
  run "$GITOPS/scripts/main-check.sh"

  # Assert
  assert_success
}

# GIVEN a gitops folder with an uncommitted change
# WHEN main-check.sh runs
# THEN it is refused, saying the folder has uncommitted changes
@test "given a gitops folder with an uncommitted change, when main-check.sh runs, then it is refused, saying the folder has uncommitted changes" {
  # Arrange
  echo "draft" > "$GITOPS/draft.yaml"

  # Act
  run "$GITOPS/scripts/main-check.sh"

  # Assert
  assert_failure
  assert_output "calendar-notes-gitops has uncommitted changes. Commit or remove them first."
}
