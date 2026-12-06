# Test conventions

Every test in this repo follows these conventions. Today that means the script tests (bats) in `scripts/tests/`.

## Layout

- `scripts/` holds the scripts: `pipeline.sh`, `promote.sh`, `pin.sh`, `main-check.sh`, `test-stack.sh` and the test runner, `script-tests.sh`. `scripts/lib/` holds helpers that several scripts load, such as `registry.sh`.
- `scripts/tests/` holds the script tests: the test files (`*.bats`), their shared setup (`helpers.bash`), the mock tools (`fakes/`), and bats with its helpers as pinned git submodules (`bats/` and `test_helper/`).

## Conventions

- **Arrange, act, assert:** each test's body has three sections, in this order, each opened by a comment: `Arrange` sets up what the test needs, `Act` does the one thing under test, and `Assert` checks the result. When the shared setup already arranges everything, the `Arrange` comment says so.
- **Values set in the test:** shared setup, such as bats' `setup`, builds only the common ground, such as the mock tools and throwaway repos. Each test sets the values it depends on in its own `Arrange`, with shared helper functions such as `set_release_set 0.2.4 0.2.0` or `stub_e2e_result 0`, even when they match the mocks' defaults.
- **One act per test:** a test checks one action. Two actions to check are two tests.
- **Gherkin names:** a test's name reads "given <starting state>, when <action>, then <expected result>", in plain words, as one sentence. The starting state is only what holds before the action. Something that happens during the action, such as the end-to-end tests failing or a tool failing, joins the action with "and": "when the pipeline runs and the end-to-end tests fail". Several expected results are joined with "and" too.
- **Gherkin comment (bats):** above each `@test`, a comment gives the same name with one part per line: `# GIVEN`, `# WHEN` and `# THEN`, each followed by an `# AND` line for every extra part joined with "and" in the name. The comment and the name always say the same thing, so a change to one is made to both.
- **Grouped by feature (bats):** tests are grouped by the feature they check, each group opened by a `# Feature: <name>` comment and a blank line, such as `# Feature: Image cleanup`. A test belongs to one group.
- **Shared tests for cases that differ only in values:** such cases are one parameterized test, and each case's values fill in its Gherkin name, so every case still reads as its own sentence.

For example, in bats:

```bash
# GIVEN a new release web 0.2.1
# WHEN the pipeline runs
# AND the end-to-end tests fail
# THEN image cleanup removes its image from the registry
@test "given a new release web 0.2.1, when the pipeline runs and the end-to-end tests fail, then image cleanup removes its image from the registry" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Web image: sha256:feed (for cleanup purpose)"
  stub_e2e_result 1

  # Act
  run "$GITOPS/scripts/pipeline.sh"

  # Assert
  run grep --fixed-strings --line-regexp "curl -sf -X DELETE http://localhost:5001/v2/calendar-notes-web/manifests/sha256:feed" "$FAKE_LOG"
  assert_success
}
```
