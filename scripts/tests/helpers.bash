# Shared setup for the script tests: the bats helpers, the mock tools, and throwaway repos.

# Reason: "run --separate-stderr" needs bats 1.5.0 or newer.
bats_require_minimum_version 1.5.0

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

# use_fakes: puts the mock tools in scripts/tests/fakes first on this test's PATH, so the scripts call them instead of the real tools:
# - kubectl
# - flux
# - docker
# - curl
# - trivy
# - kustomize
# - git-cliff
# Each call is written to a log file. The change ends with the test.
use_fakes() {
  # Reason: a pipeline that runs these tests passes on its own settings, which name the real tools, so they are cleared here.
  unset CLIFF DOCKER FLUX KUBECTL KUSTOMIZE TRIVY
  export PATH="$BATS_TEST_DIRNAME/fakes:$PATH"
  export FAKE_LOG="$BATS_TEST_TMPDIR/calls.log"
  : > "$FAKE_LOG"
}

# isolate_git: git ignores this machine's own git settings, such as hooks, and commits under a test name.
isolate_git() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid
  export GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
}

# make_fake_start_pipeline: writes a mock .githooks/start-pipeline that records its call and ends with FAKE_PIPELINE_RESULT, 0 (the run passed) by default. When FAKE_PIPELINE_FAILED is set, it first prints it as the run's FAILED line.
# Use it as: make_fake_start_pipeline "<file>"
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

# make_gitops_repo: makes a throwaway gitops repo with:
# - a copy of the seven scripts and their shared scripts/lib/
# - its .gitignore
# - a mock scripts/script-tests.sh, scripts/shell-checks.sh and scripts/secret-scan.sh
# - small base/, prod/ and test/ folders pinning web version 0.1.0 with a fingerprint, on main with one commit
# The mock script-tests.sh records its call and passes, so a test run never starts the script tests inside itself. Its scripts/commit-message.sh is a mock too, which records its call and passes, so the tests' own commit messages need no type. A CHANGELOG.md with only its title gives the changelog step a file to add to, and an empty decisions file with the exception files written from it lets the exceptions check pass.
# Use it as: make_gitops_repo "<folder>"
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

# set_up_repos: makes the throwaway gitops repo, gives it a bare origin and a signing key (see set_up_origin_and_signing), gives the scripts the settings they need, and keeps their temporary files, such as the run lock, inside this test.
set_up_repos() {
  isolate_git
  export GITOPS="$BATS_TEST_TMPDIR/gitops"
  export PIPELINE_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig" PIPELINE_CERTIFICATE="$BATS_TEST_TMPDIR/calendar-notes.crt" TMPDIR="$BATS_TEST_TMPDIR/tmp"
  touch "$PIPELINE_KUBECONFIG" "$PIPELINE_CERTIFICATE" && mkdir "$TMPDIR"
  make_gitops_repo "$GITOPS"
  set_up_origin_and_signing
}

# set_up_origin_and_signing: gives the throwaway gitops repo a bare repo as its "origin", standing in for GitHub, and a throwaway ssh signing key, so promote.sh can sign the live tag and push it. The bare repo is $BATS_TEST_TMPDIR/origin.git.
set_up_origin_and_signing() {
  git init --quiet --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$GITOPS" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  ssh-keygen -q -t ed25519 -N '' -f "$BATS_TEST_TMPDIR/signing_key"
  git -C "$GITOPS" config gpg.format ssh
  git -C "$GITOPS" config user.signingkey "$BATS_TEST_TMPDIR/signing_key.pub"
}

# A full registry fingerprint, as pin.sh and the pipeline's fingerprint check expect.
readonly pinned_fingerprint="sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"

## Values a test depends on, set in its Arrange section

# set_release_set: tags the current commit of the throwaway gitops repo as an older release set, from before sets were named after the web version: named after this repo's version, which its message names too.
# Use it as: set_release_set "<gitops version>" "<web version>"
set_release_set() {
  local version=$1 web_version=$2
  git -C "$GITOPS" tag -a "release/$version" -m "Release set $version" -m "calendar-notes-gitops: $version" -m "calendar-notes-web: $web_version"
}

# set_app_release_set: tags the current commit of the throwaway gitops repo as a release set, with the same message the pipeline writes: named after the web version, with a config count when there is one, such as 0.1.0+config.1.
# Use it as: set_app_release_set "<name>" "<web version>"
set_app_release_set() {
  local name=$1 web_version=$2
  git -C "$GITOPS" tag -a "release/$name" -m "Release set $name" -m "calendar-notes-web: $web_version"
}

# set_rejected: marks a web version rejected in the throwaway gitops repo, with the tag a person makes by hand: rejected/<web version> on main, with the reason as its message.
# Use it as: set_rejected "<web version>" "<reason>"
set_rejected() {
  local version=$1 reason=$2
  git -C "$GITOPS" tag -a "rejected/$version" -m "$reason" main
}

# web_fingerprint: prints a full registry fingerprint made from a web version, so each version pinned in a test has its own, as pin.sh expects: the version with "f" for each dot, which keeps it hex, padded with zeros to 64 characters, such as sha256:1f0f0000... for 1.0.0.
# Use it as: web_fingerprint "<web version>"
web_fingerprint() {
  local version=$1 hex=${1//./f}
  printf 'sha256:%s%0*d\n' "$hex" $((64 - ${#hex})) 0
}

# pin_on_main: pins a web version on main in the throwaway gitops repo, as a passed test branch leaves it, with its own full fingerprint (see web_fingerprint), so a release set can be tagged on it.
# Use it as: pin_on_main "<web version>"
pin_on_main() {
  local version=$1 file="$GITOPS/base/kustomization.yaml"
  printf 'images:\n- digest: %s\n  name: localhost:5001/calendar-notes-web\n  newTag: %s\n' "$(web_fingerprint "$version")" "$version" > "$file"
  git -C "$GITOPS" commit --quiet --allow-empty --all --message "chore: pin web version $version"
}

# set_promotion: records a promotion of a release set in the throwaway gitops repo, as promote.sh does: promoted/<n> on its commit, with the set's name as its message.
# Use it as: set_promotion <n> "<release set>"
set_promotion() {
  local number=$1 name=$2
  git -C "$GITOPS" tag -a "promoted/$number" -m "$name" "$name^{}"
}

# stub_live: sets the commit the mock kubectl reports as applied before the promotion's sync, and the one it reports after it.
# Use it as: stub_live "<release set live before>" "<release set promoted>"
stub_live() {
  FAKE_APPLIED_COMMIT=$(git -C "$GITOPS" rev-parse "$1^{commit}")
  export FAKE_APPLIED_COMMIT
  FAKE_SYNCED_COMMIT=$(git -C "$GITOPS" rev-parse "$2^{commit}")
  export FAKE_SYNCED_COMMIT
}

# stub_registry_versions: sets the versions the mock registry holds for every repository, as a space-separated list.
# Use it as: stub_registry_versions "<version> <version> ..."
stub_registry_versions() {
  export FAKE_REGISTRY_VERSIONS=$1
}

# set_test_branch: makes a test branch from main in the throwaway gitops repo, and commits a pinned web version on it, as the web pipeline does: "chore: pin web version <version>" with the image line in the message.
# Use it as: set_test_branch "<web version>" "<image line>"
set_test_branch() {
  local version=$1 note=$2
  git -C "$GITOPS" switch --quiet -c "test/web-$version" main
  sed -i.bak -E "s/^([[:space:]]*newTag:[[:space:]]*).*/\1$version/" "$GITOPS/base/kustomization.yaml" && rm "$GITOPS/base/kustomization.yaml.bak"
  git -C "$GITOPS" commit --quiet --all --message "chore: pin web version $version" --message "$note"
}

# stub_e2e_result: sets the exit code of the end-to-end tests that the mock docker runs from a test image: 0 when they pass, 1 when they fail.
# Use it as: stub_e2e_result <code>
stub_e2e_result() {
  local code=$1
  export FAKE_E2E_RESULT="$code"
}

# stub_scan_result: sets the exit code of every image scan the mock trivy runs: 0 when the image has no findings left, 1 when it has one.
# Use it as: stub_scan_result <code>
stub_scan_result() {
  local code=$1
  export FAKE_SCAN_RESULT="$code"
}

# stub_e2e_interrupt: makes the mock docker play Ctrl-C during the end-to-end tests: it stops the pipeline run as Ctrl-C does.
stub_e2e_interrupt() {
  export FAKE_E2E_INTERRUPT=1
}

# stub_local_images: sets the images the mock docker already holds on this machine, as a space-separated list.
# Use it as: stub_local_images "<image> <image> ..."
stub_local_images() {
  export FAKE_LOCAL_IMAGES=$1
}

# stub_image_rm_result: sets the exit code of the mock docker's "image rm": 0 when the local copy is removed, 1 when Docker can't remove it.
# Use it as: stub_image_rm_result <code>
stub_image_rm_result() {
  local code=$1
  export FAKE_IMAGE_RM_RESULT="$code"
}

# stub_budget_result: sets the exit code of the load-time budget check that the mock docker runs from the Lighthouse image: 0 when every number is within its limit, 1 when one is over.
# Use it as: stub_budget_result <code>
stub_budget_result() {
  local code=$1
  export FAKE_BUDGET_RESULT="$code"
}

# set_config_branch: makes a test branch from main in the throwaway gitops repo, and commits a change to the real stack's config in prod/, as a person does for an app config change.
# Use it as: set_config_branch "<name>"
set_config_branch() {
  local name=$1
  git -C "$GITOPS" switch --quiet -c "test/config-$name" main
  printf 'namePrefix: %s-\n' "$name" >> "$GITOPS/prod/kustomization.yaml"
  git -C "$GITOPS" commit --quiet --all --message "Change the real stack's config: $name"
}

# set_pipeline_branch: makes a test branch from main in the throwaway gitops repo, and commits a change to a doc only, which deploys nothing.
# Use it as: set_pipeline_branch "<name>"
set_pipeline_branch() {
  local name=$1
  git -C "$GITOPS" switch --quiet -c "test/pipeline-$name" main
  echo "$name" >> "$GITOPS/NOTES.md"
  git -C "$GITOPS" add NOTES.md && git -C "$GITOPS" commit --quiet --message "Change a doc: $name"
}

# stub_scan_findings: sets the Trivy report the mock trivy writes for each image the scan review scans: the real stack's third-party image, quay.io/example/tool:1.0, with the given findings in its program, bin/tool.
# Use it as: stub_scan_findings "<finding objects, comma-separated>", each made with finding_json
stub_scan_findings() {
  local findings=$1
  export FAKE_SCAN_REPORT="{\"ArtifactName\": \"quay.io/example/tool:1.0\", \"Results\": [{\"Target\": \"bin/tool\", \"Class\": \"lang-pkgs\", \"Vulnerabilities\": [$findings]}]}"
}

# finding_json: prints one Trivy finding in a Go program's library, rated HIGH, with the package's full ID, a title ("Title of <finding>" unless given) and a description (empty unless given).
# Use it as: finding_json "<finding>" "<package>" "<version>" "<fixed version>" [ "<title>" "<description>" ]
finding_json() {
  local finding=$1 package=$2 version=$3 fixed=$4 title=${5-Title of $1} description=${6-}
  printf '{"VulnerabilityID": "%s", "Title": "%s", "Description": "%s", "Severity": "HIGH", "PkgName": "%s", "InstalledVersion": "%s", "PkgIdentifier": {"PURL": "pkg:golang/%s@%s"}, "FixedVersion": "%s"}' "$finding" "$title" "$description" "$package" "$version" "$package" "$version" "$fixed"
}

# set_decisions: writes the throwaway repo's decisions file, security/exceptions.yaml, as a review left it.
# Use it as: set_decisions "<YAML>"
set_decisions() {
  local decisions=$1
  mkdir -p "$GITOPS/security"
  printf '%s\n' "$decisions" > "$GITOPS/security/exceptions.yaml"
}

# decided_entries: prints a decisions file with decided entries for the third-party image: each finding accepted for one package, with a reason.
# Use it as: decided_entries "<finding>" "<package ID>" "<reason>" [ "<finding>" "<package@version>" "<reason>" ... ]
decided_entries() {
  printf 'images:\n  - image: quay.io/example/tool\n    version: "1.0"\n    findings:\n'
  while [ $# -ge 3 ]; do
    printf '      - finding: %s\n        severity: HIGH\n        packages:\n          - %s\n        files:\n          - bin/tool\n        fixed_in: []\n        impact: Crash\n        risk: Local only\n        action: accept\n        reason: %s\n        justification: ""\n        until: "2027-01-17"\n        reviewed: "2026-12-18"\n' "$1" "$2" "$3"
    shift 3
  done
}

# decision: prints one field of one finding's entry in the throwaway repo's decisions file.
# Use it as: decision "<finding>" "<field>"
decision() {
  local finding=$1 field=$2
  FINDING="$finding" yq "
    .images[].findings[]
    | select(.finding == strenv(FINDING))
    | .$field
  " "$GITOPS/security/exceptions.yaml"
}

# remove_decisions: removes the throwaway repo's decisions file, as before the first review.
remove_decisions() {
  rm "$GITOPS/security/exceptions.yaml"
}

# decisions_with: prints a decisions file with one entry per image given, each decided with an action, for one package and, for a program's own library, its file. In each entry:
# - the reason is "Reason for <finding>."
# - a not-affected one's justification is vulnerable_code_not_in_execute_path
# - an accepted one ends on 2027-01-17
# Use it as: decisions_with "<image>" "<finding>" "<action>" "<package ID>" "<file, or empty>" [ ... five more ... ]
decisions_with() {
  printf 'images:\n'
  while [ $# -ge 5 ]; do
    printf '  - image: %s\n    version: "1.0"\n    findings:\n      - finding: %s\n        severity: HIGH\n        packages:\n          - %s\n        files: [%s]\n        fixed_in: []\n        impact: Crash\n        risk: Local only\n        action: %s\n        reason: Reason for %s.\n        justification: vulnerable_code_not_in_execute_path\n        until: "2027-01-17"\n        reviewed: "2026-12-18"\n' "$1" "$2" "$4" "$5" "$3" "$2"
    shift 5
  done
}

# change_allow_list: on the current test branch, adds an entry to the allow list by hand and commits it, so it no longer matches the decisions file.
change_allow_list() {
  printf '  - id: CVE-2026-9\n    statement: Added by hand.\n' >> "$GITOPS/.trivyignore.yaml"
  git -C "$GITOPS" commit --quiet --all --message "Change the allow list by hand"
}
