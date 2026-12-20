#!/usr/bin/env bats
# Behavioral tests for scan-review.sh: each test runs the whole script in a throwaway gitops repo, with mock tools for kubectl and trivy, and the real yq. The mock kubectl's real stack names one third-party image, quay.io/example/tool:1.0. They check the happy path: the files a review writes, the decisions file's entries on a first and a later review, and the summary. The layout follows TESTS.md.

load helpers

setup() {
  use_fakes
  set_up_repos
}

# Feature: Review files

# GIVEN the real stack names a third-party image with a finding
# WHEN the review runs
# THEN it writes the decisions file with an entry under that image
@test "given the real stack names a third-party image with a finding, when the review runs, then it writes the decisions file with an entry under that image" {
  # Arrange
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  assert_success
  run yq '.images[].image' "$GITOPS/security/exceptions.yaml"
  assert_output "quay.io/example/tool"
}

# Feature: Decisions file entries

# GIVEN an image with one finding in two packages
# WHEN the review runs
# THEN the decisions file has one entry for the finding
# AND it names both packages by their full IDs, the file, the severity and both fixed versions
@test "given an image with one finding in two packages, when the review runs, then the decisions file has one entry for the finding and it names both packages by their full IDs, the file, the severity and both fixed versions" {
  # Arrange
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12), $(finding_json CVE-2026-1 golang.org/x/net v0.62.0 0.64.0)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run yq -o json -I0 '.images[].findings[] | pick(["finding", "severity", "packages", "files", "fixed_in"])' "$GITOPS/security/exceptions.yaml"
  assert_output '{"finding":"CVE-2026-1","severity":"HIGH","packages":["pkg:golang/golang.org/x/net@v0.62.0","pkg:golang/stdlib@v1.26.6"],"files":["bin/tool"],"fixed_in":["0.64.0","1.26.12"]}'
}

# GIVEN an image with a finding that has a title 
# AND a description
# WHEN the review runs
# THEN the finding's entry has its title 
# AND description, right after its ID
@test "given an image with a finding that has a title and a description, when the review runs, then the finding's entry has its title and description, right after its ID" {
  # Arrange
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12 'Crash when parsing a header' 'A crafted header crashes the parser. Parsing now checks it.')"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run yq -o json -I0 '.images[].findings[] | to_entries | .[0:3] | from_entries' "$GITOPS/security/exceptions.yaml"
  assert_output '{"finding":"CVE-2026-1","title":"Crash when parsing a header","description":"A crafted header crashes the parser. Parsing now checks it."}'
}

# GIVEN an image with a finding whose title is cut off
# WHEN the review runs
# THEN the finding's title is the first sentence of its description
@test "given an image with a finding whose title is cut off, when the review runs, then the finding's title is the first sentence of its description" {
  # Arrange
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12 'A crafted header could cause ex ...' 'A crafted header could cause excessive allocations. Parsing now limits them.')"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run decision CVE-2026-1 title
  assert_output "A crafted header could cause excessive allocations."
}

# GIVEN no decisions file yet
# WHEN the review runs
# THEN each finding's entry is undecided
# AND its impact, risk and reason are empty
@test "given no decisions file yet, when the review runs, then each finding's entry is undecided and its impact, risk and reason are empty" {
  # Arrange
  remove_decisions
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run yq -o json -I0 '.images[].findings[] | pick(["action", "impact", "risk", "reason"])' "$GITOPS/security/exceptions.yaml"
  assert_output '{"action":"undecided","impact":"","risk":"","reason":""}'
}

# GIVEN a decided entry whose finding is still found in the same package
# WHEN the review runs
# THEN the entry keeps its impact, risk, action, reason, end date and review date
@test "given a decided entry whose finding is still found in the same package, when the review runs, then the entry keeps its impact, risk, action, reason, end date and review date" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Only the local machine can reach it.')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run yq -o json -I0 '.images[].findings[] | pick(["impact", "risk", "action", "reason", "until", "reviewed"])' "$GITOPS/security/exceptions.yaml"
  assert_output '{"impact":"Crash","risk":"Local only","action":"accept","reason":"Only the local machine can reach it.","until":"2027-01-17","reviewed":"2026-12-18"}'
}

# GIVEN a decisions file with one decided entry
# WHEN the review runs
# AND finds a new finding too
# THEN the new finding is added as an undecided entry
@test "given a decisions file with one decided entry, when the review runs and finds a new finding too, then the new finding is added as an undecided entry" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Only the local machine can reach it.')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12), $(finding_json CVE-2026-2 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run decision CVE-2026-2 action
  assert_output "undecided"
}

# GIVEN a decided entry whose finding is gone
# WHEN the review runs
# THEN the entry is dropped
@test "given a decided entry whose finding is gone, when the review runs, then the entry is dropped" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Only the local machine can reach it.')"
  stub_scan_findings "$(finding_json CVE-2026-2 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run decision CVE-2026-1 finding
  assert_output ""
}

# GIVEN a decided entry whose finding is still found
# WHEN the review runs
# AND the finding's package has a new version
# THEN the entry is undecided again
# AND it keeps its earlier reason
@test "given a decided entry whose finding is still found, when the review runs and the finding's package has a new version, then the entry is undecided again and it keeps its earlier reason" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Only the local machine can reach it.')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.9 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run yq -o json -I0 '.images[].findings[] | pick(["action", "reason"])' "$GITOPS/security/exceptions.yaml"
  assert_output '{"action":"undecided","reason":"Only the local machine can reach it."}'
}

# GIVEN the real stack pins web 0.1.0
# WHEN the review runs
# THEN it scans web 0.1.0's image by its version
# AND web 0.1.0's test image for all its high and critical findings
@test "given the real stack pins web 0.1.0, when the review runs, then it scans web 0.1.0's image by its version and web 0.1.0's test image for all its high and critical findings" {
  # Arrange
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  assert_success
  run grep --extended-regexp "^trivy image .* localhost:5001/calendar-notes-web:0\.1\.0$" "$FAKE_LOG"
  assert_success
  run grep --extended-regexp "^trivy image --scanners vuln --severity HIGH,CRITICAL --image-src remote --quiet --format json --output [^ ]+ localhost:5001/calendar-notes-web-e2e:0\.1\.0$" "$FAKE_LOG"
  assert_success
}

# GIVEN the real stack pins web 0.1.0
# AND the pipeline kept the report of web 0.2.1's image after its scan failed
# WHEN the review runs
# THEN the decisions file has web 0.2.1's finding under the web image, at version 0.2.1
@test "given the real stack pins web 0.1.0 and the pipeline kept the report of web 0.2.1's image after its scan failed, when the review runs, then the decisions file has web 0.2.1's finding under the web image, at version 0.2.1" {
  # Arrange
  mkdir -p "$GITOPS/security/failed-scans"
  printf '{"ArtifactName": "localhost:5001/calendar-notes-web:0.2.1", "Results": [{"Target": "app", "Class": "os-pkgs", "Vulnerabilities": [%s]}]}\n' "$(finding_json CVE-2026-9 busybox 1.38.0-r9 '')" > "$GITOPS/security/failed-scans/calendar-notes-web-0.2.1.json"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  assert_success
  run yq -o json -I0 '.images[] | select(.image == "localhost:5001/calendar-notes-web") | [.version, .findings[].finding]' "$GITOPS/security/exceptions.yaml"
  assert_output '["0.2.1","CVE-2026-9"]'
}

# GIVEN an allow list
# AND a VEX file in the repo
# WHEN the review runs
# THEN each image is scanned with neither
@test "given an allow list and a VEX file in the repo, when the review runs, then each image is scanned with neither" {
  # Arrange
  printf 'vulnerabilities: []\n' > "$GITOPS/.trivyignore.yaml"
  printf '{"statements": []}\n' > "$GITOPS/vex.openvex.json"
  stub_scan_findings ""

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run grep --extended-regexp -- "trivy image .*(--ignorefile|--vex)" "$FAKE_LOG"
  assert_failure
}

# Feature: Earlier actions

# GIVEN an accepted entry whose finding is still found
# WHEN the review runs
# AND the finding's package has a new version
# THEN the entry keeps its earlier action in previous_action
@test "given an accepted entry whose finding is still found, when the review runs and the finding's package has a new version, then the entry keeps its earlier action in previous_action" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Only the local machine can reach it.')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.9 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run decision CVE-2026-1 previous_action
  assert_output "accept"
}

# GIVEN a reopened entry that was decided again
# WHEN the review runs
# AND finds its finding in the same package
# THEN the entry's previous_action is empty
@test "given a reopened entry that was decided again, when the review runs and finds its finding in the same package, then the entry's previous_action is empty" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.9 'Only the local machine can reach it.' | yq '.images[].findings[].previous_action = "not-affected"')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.9 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  run decision CVE-2026-1 previous_action
  assert_output ""
}

# Feature: Summary

# GIVEN a decisions file with three decided entries
# WHEN the review runs
# AND finds one of them in the same package, one in a new version, a new finding, and not the third
# THEN it prints the added, reopened and dropped entries
# AND how many are kept and still undecided
@test "given a decisions file with three decided entries, when the review runs and finds one of them in the same package, one in a new version, a new finding, and not the third, then it prints the added, reopened and dropped entries and how many are kept and still undecided" {
  # Arrange
  set_decisions "$(decided_entries CVE-2026-1 pkg:golang/stdlib@v1.26.6 'Kept.' CVE-2026-2 pkg:golang/stdlib@v1.26.6 'Reopened.' CVE-2026-3 pkg:golang/stdlib@v1.26.6 'Dropped.')"
  stub_scan_findings "$(finding_json CVE-2026-1 stdlib v1.26.6 1.26.12), $(finding_json CVE-2026-2 stdlib v1.26.9 1.26.12), $(finding_json CVE-2026-4 stdlib v1.26.6 1.26.12)"

  # Act
  run "$GITOPS/scripts/scan-review.sh"

  # Assert
  assert_line "added quay.io/example/tool CVE-2026-4"
  assert_line "reopened quay.io/example/tool CVE-2026-2"
  assert_line "dropped quay.io/example/tool CVE-2026-3"
  assert_line "1 kept, 2 undecided"
}
