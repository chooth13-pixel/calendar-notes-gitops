# Test conventions

Every test in this repo follows these conventions. Today that means the script tests (bats) in `script-tests/`.

- **Arrange, act, assert:** each test's body has three sections, in this order, each opened by a comment: `Arrange` sets up what the test needs, `Act` does the one thing under test, and `Assert` checks the result. When the shared setup already arranges everything, the `Arrange` comment says so.
- **Values set in the test:** shared setup, such as bats' `setup`, builds only the common ground, such as the stand-in tools and throwaway repos. Each test sets the values it depends on in its own `Arrange`, with shared helper functions such as `set_release_set 0.2.4 0.2.0` or `stub_e2e_result 0`, even when they match the stand-ins' defaults.
- **One act per test:** a test checks one action. Two actions to check are two tests.
- **Gherkin names:** a test's name reads "given <starting state>, when <action>, then <expected result>", in plain words, as one sentence.
- **Shared tests for cases that differ only in values:** such cases are one parameterized test, and each case's values fill in its Gherkin name, so every case still reads as its own sentence.

For example, in bats:

```bash
@test "given a test branch pinning web 0.2.1, when the pipeline runs, then main moves forward to the tested commit" {
  # Arrange
  set_release_set 0.2.4 0.2.0
  set_test_branch 0.2.1 "Image: sha256:feed"
  stub_e2e_result 0
  tested=$(git -C "$GITOPS" rev-parse HEAD)

  # Act
  run "$GITOPS/pipeline.sh"

  # Assert
  run git -C "$GITOPS" rev-parse main
  assert_output "$tested"
}
```
