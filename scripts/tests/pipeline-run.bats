#!/usr/bin/env bats
# Behavioral tests for pipeline.sh: each test runs the whole script in a throwaway gitops repo, with mock tools for kubectl, docker, curl, trivy and git-cliff. The real test-stack.sh runs too. They check:
# - the happy path of a run on a test branch
# - the shell checks and secret scan it runs
# - that a missing https certificate or trust store stops the run before any test stack is made
# - the release set name
# - a pass that records no release set
# - the image cleanup and exit code after failed end-to-end tests
# - that a broken load-time budget fails the run
# - the removal from local Docker of the test images the run fetched
# The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Pipeline checks

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# THEN the shell checks run, with ShellCheck and shfmt
# AND the secret scan runs, with gitleaks
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the shell checks run, with ShellCheck and shfmt, and the secret scan runs, with gitleaks" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "shell-checks.sh" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp "secret-scan.sh" "$FAKE_LOG"
  assert_success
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

# Feature: Scan exceptions check

# GIVEN a test branch whose allow list was changed by hand
# WHEN the pipeline runs
# THEN the run fails, saying how to write the exception files from the decisions file
# AND no release set is recorded
@test "given a test branch whose allow list was changed by hand, when the pipeline runs, then the run fails, saying how to write the exception files from the decisions file, and no release set is recorded" {
  # Arrange
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  change_allow_list
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure
  assert_output --partial "Run ./scripts/exceptions.sh, and commit the files it writes."
  run git -C "$GITOPS" tag --list "release/*"
  assert_output ""
}

# Feature: Image scan

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# THEN the image scan scans web 0.2.1's image by its version, with the allow list and the VEX file
# AND it scans web 0.2.1's test image for all its high and critical findings, with the allow list and the VEX file
# AND both images are read from the registry
# AND both scans come before the end-to-end tests
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the image scan scans web 0.2.1's image by its version, with the allow list and the VEX file, and it scans web 0.2.1's test image for all its high and critical findings, with the allow list and the VEX file, and both images are read from the registry and both scans come before the end-to-end tests" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 ""
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_success
  local scans="trivy image --scanners vuln --severity HIGH,CRITICAL --image-src remote --exit-code 1 --ignorefile .trivyignore.yaml --vex vex.openvex.json"
  run grep --line-number --fixed-strings --line-regexp "$scans localhost:5001/calendar-notes-web:0.2.1" "$FAKE_LOG"
  assert_success
  local image_line=${output%%:*}
  run grep --line-number --fixed-strings --line-regexp "$scans localhost:5001/calendar-notes-web-e2e:0.2.1" "$FAKE_LOG"
  assert_success
  local test_image_line=${output%%:*}
  run grep --line-number "^docker run " "$FAKE_LOG"
  assert_success
  local tests_line=${output%%:*}
  ((image_line < tests_line && test_image_line < tests_line))
}

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# AND the image scan finds a high finding
# THEN the report of web 0.2.1's image is kept for the scan review
# AND so is the report of its test image
@test "given a test branch pinning web 0.2.1, when the pipeline runs and the image scan finds a high finding, then the report of web 0.2.1's image is kept for the scan review and so is the report of its test image" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 ""
  stub_scan_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run yq -p json -o yaml '.ArtifactName' "$GITOPS/security/failed-scans/calendar-notes-web-0.2.1.json"
  assert_output "localhost:5001/calendar-notes-web:0.2.1"
  run yq -p json -o yaml '.ArtifactName' "$GITOPS/security/failed-scans/calendar-notes-web-e2e-0.2.1.json"
  assert_output "localhost:5001/calendar-notes-web-e2e:0.2.1"
}

# Feature: Integration run

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# THEN the trust store is made from the certificate, mounted read-only
# AND the web 0.2.1 test image runs against the test stack's https address on the cluster's network, with the trust store where its browser looks
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then the trust store is made from the certificate, mounted read-only, and the web 0.2.1 test image runs against the test stack's https address on the cluster's network, with the trust store where its browser looks" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  local store="$TMPDIR/calendar-notes-integration.lock/trust-store"
  run grep --fixed-strings "docker run --rm --user root -v $store:/store -v $PIPELINE_CERTIFICATE:/certs/calendar-notes.crt:ro calendar-notes-lighthouse:local sh -c certutil" "$FAKE_LOG"
  assert_success
  run grep --fixed-strings --line-regexp "docker run --rm --init --ipc=host --network kind -v $store:/root/.pki/nssdb -e BASE_URL=https://calendar-notes-control-plane:30081 localhost:5001/calendar-notes-web-e2e:0.2.1" "$FAKE_LOG"
  assert_success
}

# GIVEN a test branch pinning web 0.2.1
# AND PIPELINE_CERTIFICATE names a file that is not there
# WHEN the pipeline runs
# THEN the run fails at the settings check, naming the missing certificate
# AND no test stack is made
@test "given a test branch pinning web 0.2.1 and PIPELINE_CERTIFICATE names a file that is not there, when the pipeline runs, then the run fails at the settings check, naming the missing certificate, and no test stack is made" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  export PIPELINE_CERTIFICATE="$BATS_TEST_TMPDIR/missing.crt"

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure
  assert_line --partial "PIPELINE_CERTIFICATE names $PIPELINE_CERTIFICATE, which is not a file."
  assert_line 'FAILED: Integration run, at "Check the settings". The run stops here.'
  run grep --fixed-strings "kubectl" "$FAKE_LOG"
  refute_output --partial "apply -k test"
}

# GIVEN a test branch pinning web 0.2.1
# WHEN the pipeline runs
# AND the trust store can't be made
# THEN the run fails at the trust store step
# AND no test stack is made
@test "given a test branch pinning web 0.2.1, when the pipeline runs and the trust store can't be made, then the run fails at the trust store step and no test stack is made" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  export FAKE_TRUST_STORE_RESULT=1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure
  assert_line "FAILED: Integration run, at \"Make the test browsers' trust store\". The run stops here."
  run grep --fixed-strings "kubectl" "$FAKE_LOG"
  refute_output --partial "apply -k test"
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

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the image scan finds a high finding
# THEN image cleanup removes its image from the registry
# AND image cleanup removes its test image from the registry
# AND it ends with 3, as when the end-to-end tests fail
@test "given a new release web 0.2.1, when the pipeline runs and the image scan finds a high finding, then image cleanup removes its image from the registry and image cleanup removes its test image from the registry and it ends with 3, as when the end-to-end tests fail" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_scan_result 1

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

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN image cleanup restarts the registry after its garbage collect
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests fail, then image cleanup restarts the registry after its garbage collect" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp --after-context=1 "docker exec calendar-notes-registry registry garbage-collect /etc/distribution/config.yml" "$FAKE_LOG"
  assert_line --index 1 "docker restart calendar-notes-registry"
}

# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests fail
# AND the registry can't restart
# THEN the free disk space step fails and shows why
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests fail and the registry can't restart, then the free disk space step fails and shows why" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_e2e_result 1
  export FAKE_RESTART_RESULT=1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_failure
  assert_output --partial 'at "Free the disk space"'
  assert_line "restart error line"
  assert_line "Could not restart the registry."
}

# Feature: Local test images

# GIVEN release set 0.1.0 for web 0.1.0 and a test branch changing the real stack's config
# AND web 0.1.0's test image is not in local Docker
# WHEN the pipeline runs
# THEN image cleanup removes the local copy of web 0.1.0's test image
@test "given release set 0.1.0 for web 0.1.0 and a test branch changing the real stack's config and web 0.1.0's test image is not in local Docker, when the pipeline runs, then image cleanup removes the local copy of web 0.1.0's test image" {
  # Arrange
  set_app_release_set 0.1.0 0.1.0
  set_config_branch log-level
  stub_local_images ""
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "docker image rm localhost:5001/calendar-notes-web-e2e:0.1.0" "$FAKE_LOG"
  assert_success
}

# GIVEN a new release web 0.2.1
# AND web 0.2.1's test image is not in local Docker
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN image cleanup removes the local copy of web 0.2.1's test image
@test "given a new release web 0.2.1 and web 0.2.1's test image is not in local Docker, when the pipeline runs and the end-to-end tests fail, then image cleanup removes the local copy of web 0.2.1's test image" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_local_images ""
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "docker image rm localhost:5001/calendar-notes-web-e2e:0.2.1" "$FAKE_LOG"
  assert_success
}

# GIVEN a new release web 0.2.1
# AND web 0.2.1's test image is not in local Docker
# WHEN the pipeline runs
# AND it is stopped with Ctrl-C during the end-to-end tests
# THEN image cleanup removes the local copy of web 0.2.1's test image
@test "given a new release web 0.2.1 and web 0.2.1's test image is not in local Docker, when the pipeline runs and it is stopped with Ctrl-C during the end-to-end tests, then image cleanup removes the local copy of web 0.2.1's test image" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_local_images ""
  stub_e2e_interrupt

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_output --partial "Pipeline failed or was stopped"
  run grep --fixed-strings --line-regexp "docker image rm localhost:5001/calendar-notes-web-e2e:0.2.1" "$FAKE_LOG"
  assert_success
}

# GIVEN a new release web 0.2.1
# AND web 0.2.1's test image is already in local Docker
# WHEN the pipeline runs
# THEN image cleanup leaves the local copy of web 0.2.1's test image
@test "given a new release web 0.2.1 and web 0.2.1's test image is already in local Docker, when the pipeline runs, then image cleanup leaves the local copy of web 0.2.1's test image" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_local_images "localhost:5001/calendar-notes-web-e2e:0.2.1"
  stub_e2e_result 0

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings "docker image rm" "$FAKE_LOG"
  assert_failure
}

# GIVEN a new release web 0.2.1
# AND web 0.2.1's test image is not in local Docker
# WHEN the pipeline runs
# AND Docker can't remove the local copy of the test image
# THEN image cleanup names the local copy that stays
@test "given a new release web 0.2.1 and web 0.2.1's test image is not in local Docker, when the pipeline runs and Docker can't remove the local copy of the test image, then image cleanup names the local copy that stays" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "$(printf 'Web image: sha256:feed (for cleanup purpose)\nWeb e2e image: sha256:beef (for cleanup purpose)')"
  stub_local_images ""
  stub_e2e_result 0
  stub_image_rm_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  assert_line "The local copy localhost:5001/calendar-notes-web-e2e:0.2.1 stays."
}
