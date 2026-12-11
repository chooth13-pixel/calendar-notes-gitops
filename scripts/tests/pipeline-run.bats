#!/usr/bin/env bats
# Behavioral tests for pipeline.sh: each test runs the whole script in a throwaway gitops repo, with mock tools for kubectl, docker, curl and trivy. The real test-stack.sh runs too. They check the happy path of a run on a test branch, the release set name, a pass that records no release set, the image cleanup and exit code after failed end-to-end tests, and that a broken load-time budget fails the run. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Release tagging

# GIVEN a test branch pinning web 0.2.1 after release set 0.2.4
# WHEN the pipeline runs
# THEN release set 0.2.1 names web 0.2.1
# AND its message names no calendar-notes-gitops version
@test "given a test branch pinning web 0.2.1 after release set 0.2.4, when the pipeline runs, then release set 0.2.1 names web 0.2.1 and its message names no calendar-notes-gitops version" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run git -C "$GITOPS" tag --list release/0.2.1 --format='%(contents)'
  assert_line "calendar-notes-web: 0.2.1"
  refute_line --partial "calendar-notes-gitops"
}

# GIVEN release sets 0.1.0 and 0.1.0+config.1 for web 0.1.0
# AND a test branch changing the real stack's config
# WHEN the pipeline runs
# THEN release set 0.1.0+config.2 names web 0.1.0
@test "given release sets 0.1.0 and 0.1.0+config.1 for web 0.1.0 and a test branch changing the real stack's config, when the pipeline runs, then release set 0.1.0+config.2 names web 0.1.0" {
  # Arrange
  set_app_release_set 0.1.0 0.1.0
  set_app_release_set 0.1.0+config.1 0.1.0
  set_config_branch log-level
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run git -C "$GITOPS" tag --list release/0.1.0+config.2 --format='%(contents)'
  assert_line "calendar-notes-web: 0.1.0"
}

# GIVEN release set 0.1.0 for web 0.1.0
# AND a test branch changing a doc only
# WHEN the pipeline runs
# THEN no release set is recorded
# AND main moves forward to the tested commit
@test "given release set 0.1.0 for web 0.1.0 and a test branch changing a doc only, when the pipeline runs, then no release set is recorded and main moves forward to the tested commit" {
  # Arrange
  set_app_release_set 0.1.0 0.1.0
  set_pipeline_branch readme
  stub_e2e_result 0
  tested=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run git -C "$GITOPS" tag --list 'release/*'
  assert_output "release/0.1.0"
  run git -C "$GITOPS" rev-parse main
  assert_output "$tested"
}

# Feature: Moving main forward

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# THEN main moves forward to the changelog commit after the tested commit
# AND the test branch is deleted
# AND the folder is on main
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then main moves forward to the changelog commit after the tested commit and the test branch is deleted and the folder is on main" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0
  tested=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run git -C "$GITOPS" rev-parse main^
  assert_output "$tested"
  run git -C "$GITOPS" branch --list test/web-0.2.1
  assert_output ""
  run git -C "$GITOPS" branch --show-current
  assert_output "main"
}

# Feature: Integration run

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# THEN the web 0.2.1 test image runs against the test stack on the cluster's network
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the web 0.2.1 test image runs against the test stack on the cluster's network" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "docker run --rm --init --ipc=host --network kind -e BASE_URL=http://calendar-notes-control-plane:30081 localhost:5001/calendar-notes-web-e2e:0.2.1" "$FAKE_LOG"
  assert_success
}

# Feature: Load-time budget

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests pass
# AND the load-time budget is broken
# THEN the run fails at the load-time budget step
# AND it ends with 3, as when the end-to-end tests fail
@test "given a test branch pinning web 0.2.1, when the pipeline runs and the end-to-end tests pass and the load-time budget is broken, then the run fails at the load-time budget step and it ends with 3, as when the end-to-end tests fail" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0
  stub_budget_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure 3
  assert_line 'FAILED: Integration run, at "Check the web load-time budget". The run stops here.'
}

# Feature: Image cleanup

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN image cleanup removes its image from the registry
# AND image cleanup removes its test image from the registry
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests fail, then image cleanup removes its image from the registry and image cleanup removes its test image from the registry" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web/manifests/sha256:feed" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web-e2e/manifests/sha256:beef" "$FAKE_LOG"
  assert_success
}

# GIVEN a new release web 0.2.1 that reuses web 0.2.0's image and test image
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN image cleanup removes the names calendar-notes-web:0.2.1 and calendar-notes-web-e2e:0.2.1
# AND it removes no image and no name of 0.2.0
@test "given a new release web 0.2.1 that reuses web 0.2.0's image and test image, when the pipeline runs and the end-to-end tests fail, then image cleanup removes the names calendar-notes-web:0.2.1 and calendar-notes-web-e2e:0.2.1 and it removes no image and no name of 0.2.0" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: Existing image reused (no cleanup needed)\nWeb e2e image: Existing image reused (no cleanup needed)')"
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web/manifests/0.2.1" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web-e2e/manifests/0.2.1" "$FAKE_LOG"
  assert_success
  run grep -E "DELETE .*/manifests/(sha256:|0\.2\.0$)" "$FAKE_LOG"
  assert_failure
}

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN it ends with 3, so pin.sh can tell failed tests from other failures
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests fail, then it ends with 3, so pin.sh can tell failed tests from other failures" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure 3
}

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND it fails outside the end-to-end tests, as when the test image can't start
# THEN image cleanup removes its image from the registry
# AND image cleanup removes its test image from the registry
# AND it ends with 3, as when the end-to-end tests fail
@test "given a new release web 0.2.1, when the pipeline runs and it fails outside the end-to-end tests, as when the test image can't start, then image cleanup removes its image from the registry and image cleanup removes its test image from the registry and it ends with 3, as when the end-to-end tests fail" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 125

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure 3
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web/manifests/sha256:feed" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web-e2e/manifests/sha256:beef" "$FAKE_LOG"
  assert_success
}

# GIVEN release set 0.1.0 for web 0.1.0 and a test branch changing the real stack's config
# WHEN the pipeline runs
# AND it fails, as when the test image can't start
# THEN image cleanup removes no image
@test "given release set 0.1.0 for web 0.1.0 and a test branch changing the real stack's config, when the pipeline runs and it fails, as when the test image can't start, then image cleanup removes no image" {
  # Arrange
  set_release_set 0.1.0 0.1.0
  set_config_branch test/config
  stub_e2e_result 125

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure
  run grep --fixed-strings "curl -sf -X DELETE http://localhost:5001/v2/" "$FAKE_LOG"
  assert_failure
}

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests pass
# THEN image cleanup removes no image
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests pass, then image cleanup removes no image" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings "curl -sf -X DELETE http://localhost:5001/v2/" "$FAKE_LOG"
  assert_failure
}
