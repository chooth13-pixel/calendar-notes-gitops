#!/usr/bin/env bats
# Behavioral tests for exceptions.sh: each test runs the whole script in a throwaway gitops repo, with the real yq. They check the happy path: the VEX statements and allow list entries it writes from the decisions file, the actions that write none, and that the check writes nothing. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: VEX statements

# GIVEN a not-affected entry for a Docker Hub official image's system package
# WHEN the generator runs
# THEN the VEX file has a statement naming the image as Trivy names it
# AND the package
# AND the justification 
# AND the reason
@test "given a not-affected entry for a Docker Hub official image's system package, when the generator runs, then the VEX file has a statement naming the image as Trivy names it, the package, the justification and the reason" {
  # Arrange
  set_decisions "$(decisions_with docker.io/traefik CVE-2026-1 not-affected pkg:apk/alpine/busybox@1.38.0-r9 '')"

  # Act
  run "$GITOPS/scripts/exceptions.sh"

  # Assert
  assert_success
  run yq -o json -I0 '.statements[]' "$GITOPS/vex.openvex.json"
  assert_output '{"vulnerability":{"name":"CVE-2026-1"},"products":[{"@id":"pkg:oci/traefik?repository_url=index.docker.io/library/traefik","subcomponents":[{"@id":"pkg:apk/alpine/busybox@1.38.0-r9"}]}],"status":"not_affected","justification":"vulnerable_code_not_in_execute_path","impact_statement":"Reason for CVE-2026-1."}'
}

# GIVEN a not-affected entry for the web image's system package
# WHEN the generator runs
# THEN the VEX file has a statement naming the web image by its local registry name
# AND the package
@test "given a not-affected entry for the web image's system package, when the generator runs, then the VEX file has a statement naming the web image by its local registry name and the package" {
  # Arrange
  set_decisions "$(decisions_with localhost:5001/calendar-notes-web CVE-2026-124747 not-affected pkg:apk/alpine/busybox@1.38.0-r9 '')"

  # Act
  run "$GITOPS/scripts/exceptions.sh"

  # Assert
  assert_success
  run yq -o json -I0 '.statements[].products' "$GITOPS/vex.openvex.json"
  assert_output '[{"@id":"pkg:oci/calendar-notes-web?repository_url=localhost:5001/calendar-notes-web","subcomponents":[{"@id":"pkg:apk/alpine/busybox@1.38.0-r9"}]}]'
}

# Feature: Allow list

# GIVEN an accepted entry in a program's own library
# AND an accepted entry in a system package
# WHEN the generator runs
# THEN the allow list names the first by its file 
# AND the second by its package
# AND each with its reason and end date
@test "given an accepted entry in a program's own library and an accepted entry in a system package, when the generator runs, then the allow list names the first by its file and the second by its package, each with its reason and end date" {
  # Arrange
  set_decisions "$(decisions_with quay.io/example/tool CVE-2026-1 accept pkg:golang/stdlib@v1.26.6 bin/tool quay.io/example/tool CVE-2026-2 accept pkg:apk/alpine/busybox@1.38.0-r9 '')"

  # Act
  run "$GITOPS/scripts/exceptions.sh"

  # Assert
  assert_success
  run yq -o json -I0 '.vulnerabilities[]' "$GITOPS/.trivyignore.yaml"
  assert_line --index 0 '{"id":"CVE-2026-1","statement":"Reason for CVE-2026-1.","paths":["bin/tool"],"expired_at":"2027-01-17"}'
  assert_line --index 1 '{"id":"CVE-2026-2","statement":"Reason for CVE-2026-2.","purls":["pkg:apk/alpine/busybox@1.38.0-r9"],"expired_at":"2027-01-17"}'
}

# Feature: No exception

# GIVEN entries decided upgrade, fix, replace and mitigate
# WHEN the generator runs
# THEN neither the allow list nor the VEX file has an entry
@test "given entries decided upgrade, fix, replace and mitigate, when the generator runs, then neither the allow list nor the VEX file has an entry" {
  # Arrange
  set_decisions "$(decisions_with quay.io/example/tool CVE-2026-1 upgrade pkg:golang/stdlib@v1.26.6 bin/tool quay.io/example/tool CVE-2026-2 fix pkg:golang/stdlib@v1.26.6 bin/tool quay.io/example/tool CVE-2026-3 replace pkg:golang/stdlib@v1.26.6 bin/tool quay.io/example/tool CVE-2026-4 mitigate pkg:golang/stdlib@v1.26.6 bin/tool)"

  # Act
  run "$GITOPS/scripts/exceptions.sh"

  # Assert
  assert_success
  run yq '(.vulnerabilities | length), (load("'"$GITOPS"'/vex.openvex.json").statements | length)' "$GITOPS/.trivyignore.yaml"
  assert_output $'0\n0'
}

# Feature: Check

# GIVEN a decisions file the exception files don't match
# WHEN the check runs
# THEN the exception files are left as they were
@test "given a decisions file the exception files don't match, when the check runs, then the exception files are left as they were" {
  # Arrange
  set_decisions "$(decisions_with quay.io/example/tool CVE-2026-1 accept pkg:golang/stdlib@v1.26.6 bin/tool)"

  # Act
  run "$GITOPS/scripts/exceptions.sh" --check

  # Assert
  assert_failure
  run git -C "$GITOPS" status --porcelain -- .trivyignore.yaml vex.openvex.json
  assert_output ""
}
