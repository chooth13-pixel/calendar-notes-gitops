#!/usr/bin/env bats
# Behavioral tests for pipeline.sh: each test runs the whole script in a throwaway gitops repo, with a throwaway web repo next to it and mock tools for kubectl, docker, curl, npm and npx. The real test-stack.sh runs too. They check the happy path of a run on a test branch, and the image cleanup after failed end-to-end tests. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

@test "given a test branch pinning web 0.2.1 after release set 0.2.4, when the pipeline runs, then release set 0.2.5 names web 0.2.1" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 0

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run git -C "$GITOPS" tag --list release/0.2.5 --format='%(contents)'
  assert_line "calendar-notes-web: 0.2.1"
}

@test "given a test branch pinning web 0.2.1, when the pipeline runs, then main moves forward to the tested commit" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 0
  tested=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run git -C "$GITOPS" rev-parse main
  assert_output "$tested"
}

@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the test branch is deleted and the folder is on main" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 0

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run git -C "$GITOPS" branch --list test/web-0.2.1
  assert_output ""
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
}

@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the end-to-end tests of web 0.2.1 run in the test stack" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 0

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "npm --prefix $TMPDIR/calendar-notes-integration-tests run test:e2e" "$FAKE_LOG"
  assert_success
}

@test "given web 0.2.1 whose end-to-end tests fail, when the pipeline runs, then image cleanup removes its image from the registry" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 1

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web/manifests/sha256:feed" "$FAKE_LOG"
  assert_success
}

@test "given a test branch pinning web 0.2.1 without its fingerprint, when the pipeline runs, then it fails at the fingerprint check and records no release set" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  set_unpinned_fingerprint
  stub_e2e_result 0

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  assert_output --partial 'at "Check the web pin has its fingerprint"'
  run git -C "$GITOPS" tag --list release/0.2.5
  assert_output ""
}
