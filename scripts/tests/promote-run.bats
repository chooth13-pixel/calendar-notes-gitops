#!/usr/bin/env bats
# Behavioral tests for promote.sh: each test runs the whole script in a throwaway gitops repo, with mock tools for flux, kubectl, curl and docker, a bare repo as its origin and a throwaway signing key. They check the happy path of a promotion, its refusals (a retired set, a rejected web version, a set below the live web major), the record of each promotion, the warning and image cleanup for a new web major, and the pin offer after a rollback. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Promotion

# GIVEN release set 1.0.0
# WHEN it is promoted with y
# THEN the live tag on origin is a signed tag on its commit
# AND the local live tag moves to it
@test "given release set 1.0.0, when it is promoted with y, then the live tag on origin is a signed tag on its commit and the local live tag moves to it" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  released=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT="$released"

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse "live^{commit}"
  assert_output "$released"
  run git -C "$BATS_TEST_TMPDIR/origin.git" cat-file -p live
  assert_output --partial "BEGIN SSH SIGNATURE"
  run git -C "$GITOPS" rev-parse "live^{commit}"
  assert_output "$released"
}

# GIVEN release set 1.0.0
# WHEN it is promoted with y
# THEN the sync agent fetches the git source
@test "given release set 1.0.0, when it is promoted with y, then the sync agent fetches the git source" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  run grep --fixed-strings --line-regexp "flux --context kind-calendar-notes reconcile source git calendar-notes-gitops" "$FAKE_LOG"
  assert_success
}

# Feature: promoted/[running number] tag

# GIVEN release set 1.0.0 and no promotion recorded
# WHEN it is promoted with y
# THEN promoted/1 is on its commit and names release/1.0.0
@test "given release set 1.0.0 and no promotion recorded, when it is promoted with y, then promoted/1 is on its commit and names release/1.0.0" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  released=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT="$released"

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  run git -C "$GITOPS" rev-parse "promoted/1^{commit}"
  assert_output "$released"
  run git -C "$GITOPS" tag --list promoted/1 --format='%(contents:subject)'
  assert_output "release/1.0.0"
}

# GIVEN release set 1.0.0 promoted as promoted/1
# AND release set 1.0.1 promoted as promoted/2 and live
# WHEN promote.sh runs
# THEN it names release/1.0.0 as live before
@test "given release set 1.0.0 promoted as promoted/1 and release set 1.0.1 promoted as promoted/2 and live, when promote.sh runs, then it names release/1.0.0 as live before" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  pin_on_main 1.0.1
  set_app_release_set 1.0.1 1.0.1
  set_promotion 1 release/1.0.0
  set_promotion 2 release/1.0.1
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.1 <<< "n"

  # Assert
  assert_output --partial "Live before: release/1.0.0 (promoted/1)"
}

# GIVEN release set 1.0.0 promoted as promoted/1
# AND release set 1.0.1 promoted as promoted/2 and again as promoted/3, and live
# WHEN promote.sh runs
# THEN it names release/1.0.0 as live before
@test "given release set 1.0.0 promoted as promoted/1 and release set 1.0.1 promoted as promoted/2 and again as promoted/3 and live, when promote.sh runs, then it names release/1.0.0 as live before" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  pin_on_main 1.0.1
  set_app_release_set 1.0.1 1.0.1
  set_promotion 1 release/1.0.0
  set_promotion 2 release/1.0.1
  set_promotion 3 release/1.0.1
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.1 <<< "n"

  # Assert
  assert_output --partial "Live before: release/1.0.0 (promoted/1)"
}

# Feature: Failed sync

# GIVEN release set 1.0.0
# AND release set 1.0.1 live
# WHEN release set 1.0.0 is promoted with y
# AND the sync fails
# THEN the run fails, records no promotion, and names release/1.0.1 with the command to promote it again
@test "given release set 1.0.0 and release set 1.0.1 live, when release set 1.0.0 is promoted with y and the sync fails, then the run fails, records no promotion, and names release/1.0.1 with the command to promote it again" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  pin_on_main 1.0.1
  set_app_release_set 1.0.1 1.0.1
  stub_live release/1.0.1 release/1.0.0
  export FAKE_APPLY_RESULT=1

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  assert_failure
  assert_output --partial "release/1.0.1 was live before this promotion. To put it back, promote it again: ./scripts/promote.sh release/1.0.1"
  run git -C "$GITOPS" tag --list 'promoted/*'
  assert_output ""
}

# Feature: Retired release sets

# GIVEN release set 0.2.20 is retired
# WHEN it is promoted with y
# THEN nothing is pushed to origin
@test "given release set 0.2.20 is retired, when it is promoted with y, then nothing is pushed to origin" {
  # Arrange
  set_release_set 0.2.20 0.2.6

  # Act
  run "$GITOPS/scripts/promote.sh" release/0.2.20 <<< "y"

  # Assert
  assert_output --partial "release/0.2.20 is below release/0.2.21. Those release sets are retired."
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse --verify --quiet refs/tags/live
  assert_failure
}

# Feature: Rejected web versions

# GIVEN release set 1.0.0+config.1 holding web 1.0.0
# AND web 1.0.0 marked rejected
# WHEN it is promoted with y
# THEN nothing is pushed to origin
@test "given release set 1.0.0+config.1 holding web 1.0.0 and web 1.0.0 marked rejected, when it is promoted with y, then nothing is pushed to origin" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0+config.1 1.0.0
  set_rejected 1.0.0 "Web 1.0.0 loses events on save"

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0+config.1 <<< "y"

  # Assert
  assert_output --partial "which is rejected (rejected/1.0.0): Web 1.0.0 loses events on save."
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse --verify --quiet refs/tags/live
  assert_failure
}

# Feature: Major version wall

# GIVEN release set 0.2.53 holding web 0.3.1
# AND release set 1.0.0 live
# WHEN release set 0.2.53 is promoted with y
# THEN nothing is pushed to origin
@test "given release set 0.2.53 holding web 0.3.1 and release set 1.0.0 live, when release set 0.2.53 is promoted with y, then nothing is pushed to origin" {
  # Arrange
  pin_on_main 0.3.1
  set_release_set 0.2.53 0.3.1
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse HEAD)
  export FAKE_APPLIED_COMMIT

  # Act
  run "$GITOPS/scripts/promote.sh" release/0.2.53 <<< "y"

  # Assert
  assert_output --partial "below the live web major 1"
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse --verify --quiet refs/tags/live
  assert_failure
}

# GIVEN release set 0.2.53 holding web 0.3.1 live
# AND release set 1.0.0
# WHEN release set 1.0.0 is promoted with y
# THEN it warns before asking that older-major images will be removed and no rollback can go back past it
@test "given release set 0.2.53 holding web 0.3.1 live and release set 1.0.0, when release set 1.0.0 is promoted with y, then it warns before asking that older-major images will be removed and no rollback can go back past it" {
  # Arrange
  pin_on_main 0.3.1
  set_release_set 0.2.53 0.3.1
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  stub_live release/0.2.53 release/1.0.0

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  assert_output --partial "WARNING: release/1.0.0 brings a new web major (1.0.0). Once it is live, every older-major web image and test image is removed from the local registry, and no rollback can go back past it."
}

# GIVEN release set 0.2.53 holding web 0.3.1 live
# AND release set 1.0.0
# AND the registry holds web versions 0.3.0, 0.3.1 and 1.0.0
# WHEN release set 1.0.0 is promoted with y
# THEN the web and web test images of 0.3.0 and 0.3.1 are removed from the registry
# AND no 1.0.0 image is removed
# AND their disk space is freed
@test "given release set 0.2.53 holding web 0.3.1 live and release set 1.0.0 and the registry holds web versions 0.3.0, 0.3.1 and 1.0.0, when release set 1.0.0 is promoted with y, then the web and web test images of 0.3.0 and 0.3.1 are removed and no 1.0.0 image is removed and their disk space is freed" {
  # Arrange
  pin_on_main 0.3.1
  set_release_set 0.2.53 0.3.1
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  stub_live release/0.2.53 release/1.0.0
  stub_registry_versions "0.3.0 0.3.1 1.0.0"

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  for repository in calendar-notes-web calendar-notes-web-e2e; do
    for version in 0.3.0 0.3.1; do
      run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/$repository/manifests/sha256:$repository-$version" "$FAKE_LOG"
      assert_success
    done
  done
  run grep --fixed-strings "manifests/sha256:calendar-notes-web-1.0.0" "$FAKE_LOG"
  assert_failure
  run grep --fixed-strings "docker exec calendar-notes-registry registry garbage-collect" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp --after-context=1 "docker exec calendar-notes-registry registry garbage-collect /etc/distribution/config.yml" "$FAKE_LOG"
  assert_line --index 1 "docker restart calendar-notes-registry"
}

# Feature: Rollback

# GIVEN release set 1.0.0
# AND release set 1.0.1 live
# WHEN release set 1.0.0 is promoted with y
# THEN the live tag on origin is on its commit
@test "given release set 1.0.0 and release set 1.0.1 live, when release set 1.0.0 is promoted with y, then the live tag on origin is on its commit" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  pin_on_main 1.0.1
  set_app_release_set 1.0.1 1.0.1
  stub_live release/1.0.1 release/1.0.0

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< "y"

  # Assert
  run git -C "$BATS_TEST_TMPDIR/origin.git" rev-parse "live^{commit}"
  assert_output "$(git -C "$GITOPS" rev-parse 'release/1.0.0^{commit}')"
}

# GIVEN release set 1.0.0
# AND release set 1.0.1 live, with main pinning web 1.0.1
# WHEN release set 1.0.0 is promoted with y
# AND the pin offer is answered with y
# THEN test/web-1.0.0 pins web 1.0.0 with its fingerprint from release set 1.0.0
@test "given release set 1.0.0 and release set 1.0.1 live with main pinning web 1.0.1, when release set 1.0.0 is promoted with y and the pin offer is answered with y, then test/web-1.0.0 pins web 1.0.0 with its fingerprint from release set 1.0.0" {
  # Arrange
  pin_on_main 1.0.0
  set_app_release_set 1.0.0 1.0.0
  pin_on_main 1.0.1
  set_app_release_set 1.0.1 1.0.1
  stub_live release/1.0.1 release/1.0.0

  # Act
  run "$GITOPS/scripts/promote.sh" release/1.0.0 <<< $'y\ny'

  # Assert
  run git -C "$GITOPS" log -1 --format=%s test/web-1.0.0
  assert_output "chore: pin web version 1.0.0"
  run grep --fixed-strings "localhost:5001/calendar-notes-web:1.0.0@$(web_fingerprint 1.0.0)" "$FAKE_LOG"
  assert_success
}
