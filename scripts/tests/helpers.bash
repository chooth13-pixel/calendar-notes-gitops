# Reason: "run --separate-stderr" needs bats 1.5.0 or newer.
bats_require_minimum_version 1.5.0

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

use_fakes() {
  # Reason: a pipeline that runs these tests passes on its own settings, which name the real tools, so they are cleared here.
  unset CLIFF DOCKER FLUX KUBECTL KUSTOMIZE TRIVY
  export PATH="$BATS_TEST_DIRNAME/fakes:$PATH"
  export FAKE_LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$FAKE_LOG"
}

isolate_git() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
}

make_fake_start_pipeline() {
  local file=$1
  cat > "$file" << 'SCRIPT'
#!/usr/bin/env bash
echo "start-pipeline on $(git branch --show-current)" >> "$FAKE_LOG"
[ -z "${FAKE_PIPELINE_FAILED:-}" ] || echo "FAILED: $FAKE_PIPELINE_FAILED"
exit "${FAKE_PIPELINE_RESULT:-0}"
SCRIPT
  chmod +x "$file"
}

make_gitops_repo() {
  local dir=$1 source="$BATS_TEST_DIRNAME/../.."
  git init --quiet --initial-branch=main "$dir"
  mkdir "$dir/scripts"
  cp "$source/scripts/pipeline.sh" "$source/scripts/promote.sh" "$source/scripts/test-stack.sh" "$source/scripts/pin.sh" "$source/scripts/main-check.sh" "$source/scripts/scan-review.sh" "$source/scripts/exceptions.sh" "$dir/scripts/"
  cp "$source/.gitignore" "$dir/"
  cp -R "$source/scripts/lib" "$dir/scripts/"
  printf '#!/usr/bin/env bash\necho "script-tests.sh" >> "$FAKE_LOG"\n' > "$dir/scripts/script-tests.sh"
  chmod +x "$dir/scripts/script-tests.sh"
  printf '#!/usr/bin/env bash\necho "shell-checks.sh" >> "$FAKE_LOG"\n' > "$dir/scripts/shell-checks.sh"
  printf '#!/usr/bin/env bash\necho "secret-scan.sh" >> "$FAKE_LOG"\n' > "$dir/scripts/secret-scan.sh"
  chmod +x "$dir/scripts/secret-scan.sh"
  chmod +x "$dir/scripts/shell-checks.sh"
  printf '#!/usr/bin/env bash\necho "commit-message.sh $*" >> "$FAKE_LOG"\n' > "$dir/scripts/commit-message.sh"
  chmod +x "$dir/scripts/commit-message.sh"
  printf '# Changelog\n' > "$dir/CHANGELOG.md"
  mkdir "$dir/base" "$dir/prod" "$dir/test"
  printf 'images:\n- digest: %s\n  name: localhost:5001/calendar-notes-web\n  newTag: 0.1.0\n' "$pinned_fingerprint" > "$dir/base/kustomization.yaml"
  printf 'resources:\n  - ../base\n' | tee "$dir/prod/kustomization.yaml" > "$dir/test/kustomization.yaml"
  mkdir "$dir/.githooks" && make_fake_start_pipeline "$dir/.githooks/start-pipeline"
  mkdir "$dir/security"
  printf 'images: []\n' > "$dir/security/exceptions.yaml"
  "$dir/scripts/exceptions.sh" > /dev/null
  git -C "$dir" add --all && git -C "$dir" commit --quiet --message "Start"
}

set_up_repos() {
  isolate_git
  export GITOPS="$BATS_TEST_TMPDIR/gitops"
  export PIPELINE_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig" PIPELINE_CERTIFICATE="$BATS_TEST_TMPDIR/calendar-notes.crt" TMPDIR="$BATS_TEST_TMPDIR/tmp"
  touch "$PIPELINE_KUBECONFIG" "$PIPELINE_CERTIFICATE" && mkdir "$TMPDIR"
  make_gitops_repo "$GITOPS"
  set_up_origin_and_signing
}

set_up_origin_and_signing() {
  git init --quiet --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$GITOPS" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  ssh-keygen -q -t ed25519 -N '' -f "$BATS_TEST_TMPDIR/signing_key"
  git -C "$GITOPS" config gpg.format ssh
  git -C "$GITOPS" config user.signingkey "$BATS_TEST_TMPDIR/signing_key.pub"
}

readonly pinned_fingerprint="sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"

set_release_set() {
  local version=$1 web_version=$2
  git -C "$GITOPS" tag -a "release/$version" -m "Release set $version" -m "calendar-notes-gitops: $version" -m "calendar-notes-web: $web_version"
}

set_app_release_set() {
  local name=$1 web_version=$2
  git -C "$GITOPS" tag -a "release/$name" -m "Release set $name" -m "calendar-notes-web: $web_version"
}

set_rejected() {
  local version=$1 reason=$2
  git -C "$GITOPS" tag -a "rejected/$version" -m "$reason" main
}

web_fingerprint() {
  local version=$1 hex=${1//./f}
  printf 'sha256:%s%0*d\n' "$hex" $((64 - ${#hex})) 0
}

pin_on_main() {
  local version=$1 file="$GITOPS/base/kustomization.yaml"
  printf 'images:\n- digest: %s\n  name: localhost:5001/calendar-notes-web\n  newTag: %s\n' "$(web_fingerprint "$version")" "$version" > "$file"
  git -C "$GITOPS" commit --quiet --allow-empty --all --message "chore: pin web version $version"
}

set_promotion() {
  local number=$1 name=$2
  git -C "$GITOPS" tag -a "promoted/$number" -m "$name" "$name^{}"
}

stub_live() {
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse "$1^{commit}")
  export FAKE_APPLIED_COMMIT
  FAKE_SYNCED_COMMIT=$(git -C "$GITOPS" rev-parse "$2^{commit}")
  export FAKE_SYNCED_COMMIT
}

stub_registry_versions() {
  export FAKE_REGISTRY_VERSIONS=$1
}

set_test_branch() {
  local version=$1 note=$2
  git -C "$GITOPS" switch --quiet -c "test/web-$version" main
  sed -i.bak -E "s/^([[:space:]]*newTag:[[:space:]]*).*/\1$version/" "$GITOPS/base/kustomization.yaml" && rm "$GITOPS/base/kustomization.yaml.bak"
  git -C "$GITOPS" commit --quiet --all --message "chore: pin web version $version" --message "$note"
}

stub_e2e_result() {
  local code=$1
  export FAKE_E2E_RESULT="$code"
}

stub_scan_result() {
  local code=$1
  export FAKE_SCAN_RESULT="$code"
}

stub_e2e_interrupt() {
  export FAKE_E2E_INTERRUPT=1
}

stub_local_images() {
  export FAKE_LOCAL_IMAGES=$1
}

stub_image_rm_result() {
  local code=$1
  export FAKE_IMAGE_RM_RESULT="$code"
}

stub_budget_result() {
  local code=$1
  export FAKE_BUDGET_RESULT="$code"
}

set_config_branch() {
  local name=$1
  git -C "$GITOPS" switch --quiet -c "test/config-$name" main
  printf 'namePrefix: %s-\n' "$name" >> "$GITOPS/prod/kustomization.yaml"
  git -C "$GITOPS" commit --quiet --all --message "Change the real stack's config: $name"
}

set_pipeline_branch() {
  local name=$1
  git -C "$GITOPS" switch --quiet -c "test/pipeline-$name" main
  echo "$name" >> "$GITOPS/NOTES.md"
  git -C "$GITOPS" add NOTES.md && git -C "$GITOPS" commit --quiet --message "Change a doc: $name"
}

stub_scan_findings() {
  local findings=$1
  export FAKE_SCAN_REPORT="{\"ArtifactName\": \"quay.io/example/tool:1.0\", \"Results\": [{\"Target\": \"bin/tool\", \"Class\": \"lang-pkgs\", \"Vulnerabilities\": [$findings]}]}"
}

finding_json() {
  local finding=$1 package=$2 version=$3 fixed=$4 title=${5-Title of $1} description=${6-}
  printf '{"VulnerabilityID": "%s", "Title": "%s", "Description": "%s", "Severity": "HIGH", "PkgName": "%s", "InstalledVersion": "%s", "PkgIdentifier": {"PURL": "pkg:golang/%s@%s"}, "FixedVersion": "%s"}' "$finding" "$title" "$description" "$package" "$version" "$package" "$version" "$fixed"
}

set_decisions() {
  local decisions=$1
  mkdir -p "$GITOPS/security"
  printf '%s\n' "$decisions" > "$GITOPS/security/exceptions.yaml"
}

decided_entries() {
  printf 'images:\n  - image: quay.io/example/tool\n    version: "1.0"\n    findings:\n'
  while [ $# -ge 3 ]; do
    printf '      - finding: %s\n        severity: HIGH\n        packages:\n          - %s\n        files:\n          - bin/tool\n        fixed_in: []\n        impact: Crash\n        risk: Local only\n        action: accept\n        reason: %s\n        justification: ""\n        until: "2027-01-17"\n        reviewed: "2026-12-18"\n' "$1" "$2" "$3"
    shift 3
  done
}

decision() {
  local finding=$1 field=$2
  FINDING="$finding" yq "
    .images[].findings[]
    | select(.finding == strenv(FINDING))
    | .$field
  " "$GITOPS/security/exceptions.yaml"
}

remove_decisions() {
  rm "$GITOPS/security/exceptions.yaml"
}

decisions_with() {
  printf 'images:\n'
  while [ $# -ge 5 ]; do
    printf '  - image: %s\n    version: "1.0"\n    findings:\n      - finding: %s\n        severity: HIGH\n        packages:\n          - %s\n        files: [%s]\n        fixed_in: []\n        impact: Crash\n        risk: Local only\n        action: %s\n        reason: Reason for %s.\n        justification: vulnerable_code_not_in_execute_path\n        until: "2027-01-17"\n        reviewed: "2026-12-18"\n' "$1" "$2" "$4" "$5" "$3" "$2"
    shift 5
  done
}

change_allow_list() {
  printf '  - id: CVE-2026-9\n    statement: Added by hand.\n' >> "$GITOPS/.trivyignore.yaml"
  git -C "$GITOPS" commit --quiet --all --message "Change the allow list by hand"
}
