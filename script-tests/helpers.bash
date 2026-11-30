# Shared setup for the script tests: the bats helpers, the mock tools, and throwaway repos.

# "run --separate-stderr" needs bats 1.5.0 or newer.
bats_require_minimum_version 1.5.0

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

# use_fakes: puts the mock tools in script-tests/fakes first on this test's PATH, so the scripts call them instead of the real kubectl, flux, docker, curl, npm, npx and kustomize. Each call is written to a log file. The change ends with the test.
use_fakes() {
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

# make_web_repo: makes a throwaway web repo whose only commit is tagged v0.2.1, so the pipeline can check out the tests of that version.
# Use it as: make_web_repo "<folder>"
make_web_repo() {
  local dir=$1
  git init --quiet --initial-branch=main "$dir"
  echo '{ "version": "0.2.0" }' > "$dir/package.json"
  git -C "$dir" add --all && git -C "$dir" commit --quiet --message "Start"
  git -C "$dir" tag v0.2.1
}

# make_gitops_repo: makes a throwaway gitops repo with a copy of the four scripts, VERSION at 0.2, and small base/, prod/, observability/ and test/ folders pinning web version 0.1.0 with a fingerprint, on main with one commit. observability/ also gets a copy of the Prometheus chart's three files (source, HelmRelease and settings), which the image scan reads.
# Use it as: make_gitops_repo "<folder>"
make_gitops_repo() {
  local dir=$1 source="$BATS_TEST_DIRNAME/.."
  git init --quiet --initial-branch=main "$dir"
  cp "$source/pipeline.sh" "$source/promote.sh" "$source/test-stack.sh" "$source/pin-web.sh" "$dir/"
  echo "0.2" > "$dir/VERSION"
  mkdir "$dir/base" "$dir/prod" "$dir/observability" "$dir/test"
  printf 'images:\n- digest: %s\n  name: localhost:5001/calendar-notes-web\n  newTag: 0.1.0\n' "$pinned_fingerprint" > "$dir/base/kustomization.yaml"
  printf 'resources:\n  - ../base\n' | tee "$dir/prod/kustomization.yaml" > "$dir/test/kustomization.yaml"
  printf 'resources: []\n' > "$dir/observability/kustomization.yaml"
  cp "$source/observability/metrics-chart.yaml" "$source/observability/metrics.yaml" "$source/observability/metrics-values.yaml" "$dir/observability/"
  git -C "$dir" add --all && git -C "$dir" commit --quiet --message "Start"
}

# set_up_repos: makes both throwaway repos side by side, gives the gitops repo a bare origin and a signing key (see set_up_origin_and_signing), gives the scripts the settings they need, and keeps their temporary files, such as the run lock, inside this test.
set_up_repos() {
  isolate_git
  export GITOPS="$BATS_TEST_TMPDIR/gitops" WEB_REPO="$BATS_TEST_TMPDIR/web"
  export PIPELINE_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig" TMPDIR="$BATS_TEST_TMPDIR/tmp"
  touch "$PIPELINE_KUBECONFIG" && mkdir "$TMPDIR"
  make_web_repo "$WEB_REPO"
  make_gitops_repo "$GITOPS"
  set_up_origin_and_signing
}

# set_up_origin_and_signing: gives the throwaway gitops repo a bare repo as its "origin", standing in for GitHub, and a throwaway ssh signing key, so promote.sh can sign the promoted tag and push it. The bare repo is $BATS_TEST_TMPDIR/origin.git.
set_up_origin_and_signing() {
  git init --quiet --bare "$BATS_TEST_TMPDIR/origin.git"
  git -C "$GITOPS" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  ssh-keygen -q -t ed25519 -N '' -f "$BATS_TEST_TMPDIR/signing_key"
  git -C "$GITOPS" config gpg.format ssh
  git -C "$GITOPS" config user.signingkey "$BATS_TEST_TMPDIR/signing_key.pub"
}

# A full registry fingerprint, as pin-web.sh and the pipeline's fingerprint check expect.
readonly pinned_fingerprint="sha256:ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"

## Values a test depends on, set in its Arrange section

# set_release_set: tags the current commit of the throwaway gitops repo as a release set, with the same message the pipeline writes.
# Use it as: set_release_set "<gitops version>" "<web version>"
set_release_set() {
  local version=$1 web_version=$2
  git -C "$GITOPS" tag -a "release/$version" -m "Release set $version" -m "calendar-notes-gitops: $version" -m "calendar-notes-web: $web_version"
}

# set_rejected: marks a release set of the throwaway gitops repo rejected, with the tag a person makes by hand: rejected/<version> on the same commit, with the reason as its message.
# Use it as: set_rejected "<gitops version>" "<reason>"
set_rejected() {
  local version=$1 reason=$2
  git -C "$GITOPS" tag -a "rejected/$version" -m "$reason" "release/$version^{}"
}

# set_test_branch: makes a test branch from main in the throwaway gitops repo, and commits a pinned web version on it, as the web pipeline does: "Pin web version <version>" with the image line in the message.
# Use it as: set_test_branch "<web version>" "<image line>"
set_test_branch() {
  local version=$1 note=$2
  git -C "$GITOPS" switch --quiet -c "test/web-$version" main
  sed -i.bak -E "s/^([[:space:]]*newTag:[[:space:]]*).*/\1$version/" "$GITOPS/base/kustomization.yaml" && rm "$GITOPS/base/kustomization.yaml.bak"
  git -C "$GITOPS" commit --quiet --all --message "Pin web version $version" --message "$note"
}

# stub_e2e_result: sets the exit code of the end-to-end tests that the mock npm runs: 0 when they pass, 1 when they fail.
# Use it as: stub_e2e_result <code>
stub_e2e_result() {
  local code=$1
  export FAKE_E2E_RESULT="$code"
}

# set_unpinned_fingerprint: rewrites the image entry without its "digest:" line in the throwaway gitops repo's base/kustomization.yaml on the current branch, and commits it, so the web version is pinned without its fingerprint.
set_unpinned_fingerprint() {
  printf 'images:\n- name: localhost:5001/calendar-notes-web\n  newTag: 0.1.0\n' > "$GITOPS/base/kustomization.yaml"
  git -C "$GITOPS" commit --quiet --all --message "Drop the fingerprint"
}
