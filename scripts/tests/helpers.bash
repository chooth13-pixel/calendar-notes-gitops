# Shared setup for the script tests: the bats helpers, the mock tools, and throwaway repos.

# "run --separate-stderr" needs bats 1.5.0 or newer.
bats_require_minimum_version 1.5.0

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

# use_fakes: puts the mock tools in scripts/tests/fakes first on this test's PATH, so the scripts call them instead of the real kubectl, flux, docker, curl, trivy and kustomize. Each call is written to a log file. The change ends with the test.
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

# make_gitops_repo: makes a throwaway gitops repo with a copy of the five scripts, and small base/, prod/ and test/ folders pinning web version 0.1.0 with a fingerprint, on main with one commit.
# Use it as: make_gitops_repo "<folder>"
make_gitops_repo() {
  local dir=$1 source="$BATS_TEST_DIRNAME/../.."
  git init --quiet --initial-branch=main "$dir"
  mkdir "$dir/scripts"
  cp "$source/scripts/pipeline.sh" "$source/scripts/promote.sh" "$source/scripts/test-stack.sh" "$source/scripts/pin.sh" "$source/scripts/main-check.sh" "$dir/scripts/"
  mkdir "$dir/base" "$dir/prod" "$dir/test"
  printf 'images:\n- digest: %s\n  name: localhost:5001/calendar-notes-web\n  newTag: 0.1.0\n' "$pinned_fingerprint" > "$dir/base/kustomization.yaml"
  printf 'resources:\n  - ../base\n' | tee "$dir/prod/kustomization.yaml" > "$dir/test/kustomization.yaml"
  mkdir "$dir/.githooks" && printf '#!/usr/bin/env bash\necho "start-pipeline on $(git branch --show-current)" >> "$FAKE_LOG"\n' > "$dir/.githooks/start-pipeline" && chmod +x "$dir/.githooks/start-pipeline"
  git -C "$dir" add --all && git -C "$dir" commit --quiet --message "Start"
}

# set_up_repos: makes the throwaway gitops repo, gives it a bare origin and a signing key (see set_up_origin_and_signing), gives the scripts the settings they need, and keeps their temporary files, such as the run lock, inside this test.
set_up_repos() {
  isolate_git
  export GITOPS="$BATS_TEST_TMPDIR/gitops"
  export PIPELINE_KUBECONFIG="$BATS_TEST_TMPDIR/kubeconfig" TMPDIR="$BATS_TEST_TMPDIR/tmp"
  touch "$PIPELINE_KUBECONFIG" && mkdir "$TMPDIR"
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

# stub_e2e_result: sets the exit code of the end-to-end tests that the mock docker runs from a test image: 0 when they pass, 1 when they fail.
# Use it as: stub_e2e_result <code>
stub_e2e_result() {
  local code=$1
  export FAKE_E2E_RESULT="$code"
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
