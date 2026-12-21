# calendar-notes-gitops

Part of Calendar Notes, with its docs in [`calendar-notes`](https://github.com/chooth13-pixel/calendar-notes) and its sibling repos [`calendar-notes-web`](https://github.com/chooth13-pixel/calendar-notes-web), [`calendar-notes-infra`](https://github.com/chooth13-pixel/calendar-notes-infra) and [`calendar-notes-platform`](https://github.com/chooth13-pixel/calendar-notes-platform).

Calendar Notes is a date-only calendar web app: each event is a note on a day, with no times. It keeps its events in the browser and opens even when the server is off. This repo says what runs in its cluster (GitOps): the desired state, written with Kustomize, and a local pipeline that tests every change in a throwaway test stack before `main` moves. Nothing goes live until a signed tag names it, so the cluster only ever runs a set of versions that passed together.

```mermaid
flowchart TD
  app["An app's pipeline pushes a new version"] --> pin["pin.sh pins it on a test branch"]
  config["A config change on a test branch"] --> run
  pin --> run["pipeline.sh: checks, image scan, end-to-end tests and load-time budget in a fresh test stack"]
  run -- "passes" --> set["A release set records the versions; main moves forward"]
  run -- "fails" --> stop(["main stays put; the version is freed"])
  set -. "by hand" .-> promote["promote.sh moves the signed live tag"]
  promote --> flux["Flux applies the live commit to the real stack"]
  flux --> health(["Health check: the web app is up"])
```

- **Every change is tested before `main` moves:** these checks run in a test stack that is wiped after each run:
  - script tests
  - a Kustomize build
  - a scan of every image the real stack names, the app images included
  - each app's end-to-end tests
  - a load-time budget
- **Only the tested build runs:** each app is pinned to an exact version and its registry fingerprint, and a release set records which versions passed together.
- **Going live is one signed step:** `promote.sh` moves a signed `live` tag, the sync agent refuses one it can't trust, and a rollback is promoting an earlier release set.
- **Runs on one machine:** the cluster, the image registry and every pipeline run locally with Docker and kind; nothing runs in the cloud.

How this pipeline joins the app's own is in [How a change reaches the live app](https://github.com/chooth13-pixel/calendar-notes/blob/main/explanation/architecture.md#how-a-change-reaches-the-live-app). What phase 1 taught, across all the repos, is on the [lessons page](https://github.com/chooth13-pixel/calendar-notes/blob/main/explanation/lessons/01-offline.md).

## Contents

- [Where it lives](#where-it-lives)
- [Checks](#checks)
- [Build-time choices](#build-time-choices)
- [Setup](#setup)
  - [1. Build the platform](#1-build-the-platform)
  - [2. Set up promotion signing](#2-set-up-promotion-signing)
  - [3. Promote the first release set](#3-promote-the-first-release-set)
- [Desired state](#desired-state)
  - [Check the desired state](#check-the-desired-state)
  - [Check the test stack](#check-the-test-stack)
  - [Run something in the test stack](#run-something-in-the-test-stack)
- [Pinning an app version](#pinning-an-app-version)
- [Pipeline](#pipeline)
  - [Script tests](#script-tests)
  - [Bats submodules installation](#bats-submodules-installation)
  - [Image scan](#image-scan)
  - [Scan review](#scan-review)
  - [Troubleshooting: Pipeline failure due to a scan finding](#troubleshooting-pipeline-failure-due-to-a-scan-finding)
  - [Load-time budget](#load-time-budget)
  - [Starting on a test branch](#starting-on-a-test-branch)
  - [Test branches](#test-branches)
  - [Versions and release sets](#versions-and-release-sets)
  - [Promotion](#promotion)
  - [Rollback](#rollback)
  - [Reject a web version](#reject-a-web-version)
  - [Image cleanup](#image-cleanup)
- [Commit messages](#commit-messages)
  - [Changelog](#changelog)
- [Health check](#health-check)
  - [Check the cluster's status](#check-the-clusters-status)
- [Observability](#observability)
  - [Log reader](#log-reader)
- [License](#license)

## Where it lives

| Folder or file | What it holds | Details |
|---|---|---|
| `base/` | The shared description of the web app, and each app's pinned version and fingerprint | [Desired state](#desired-state) |
| `prod/` | The real stack: its namespace, its route to the proxy, and the web server's log reader | [Desired state](#desired-state), [Log reader](#log-reader) |
| `test/` | The throwaway test stack | [Desired state](#desired-state) |
| `scripts/` | `pipeline.sh`, `pin.sh`, `promote.sh`, `test-stack.sh`, `main-check.sh`, `scan-review.sh`, `exceptions.sh`, `commit-message.sh`, `shell-checks.sh`, `secret-scan.sh` and the test runner, `script-tests.sh`, with the registry helpers, image list and scan steps they share in `scripts/lib/` | Each script's own header, and [SCRIPTS.md](SCRIPTS.md) |
| `scripts/tests/` | The script tests (`*.bats`), their shared setup (`helpers.bash`), the mock tools (`fakes/`), and bats with its helpers as pinned git submodules (`bats/` and `test_helper/`) | [Script tests](#script-tests), [TESTS.md](TESTS.md) |
| `.githooks/` | The hooks that start the pipeline on a test branch and check commit messages | [Starting on a test branch](#starting-on-a-test-branch) |
| `lighthouse/` | The Lighthouse image and the load-time budget | [Load-time budget](#load-time-budget) |
| `vex.openvex.json`, `.trivyignore.yaml`, `security/` | Reviewed scan findings, and the scan review's decisions file | [Image scan](#image-scan), [Scan review](#scan-review) |
| `cliff.toml`, `CHANGELOG.md` | The changelog and how it is built | [Changelog](#changelog) |

## Checks

From the passing `pipeline.sh` run that recorded `release/1.0.41`, in the order the stages run:

```
PASSED: Branch check (0s)
PASSED: Desired-state check (48s)
PASSED: Image scan (7s)
PASSED: Integration run (31s)
PASSED: Release set (0s)
PASSED: Image cleanup (0s)
Pipeline passed (86s).
```

The Desired-state check includes the script tests, and the Integration run holds the web app's end-to-end tests and its load-time budget (see [Pipeline](#pipeline)).

## Build-time choices

- Where it runs: any machine that can run Docker and kind. Docker needs at least 6 GB of memory.
- Tools:
  - kubectl v1.37.2 (client)
  - Flux v2.10.1
  - [yq](https://github.com/mikefarah/yq) v4.55.1, which reads the YAML that Kustomize builds

  The pipeline also needs [Trivy](https://trivy.dev) for the image scan.
- Cluster: kind, a small Kubernetes cluster that runs in Docker, on Kubernetes 1.37, built by `calendar-notes-infra`. The local image registry runs as a separate container linked to it.
- Registry: a container named `calendar-notes-registry`, at `localhost:5001`, set up and linked to the cluster by `calendar-notes-infra`.
- Addresses:
  - the real app is `https://localhost:8080`
  - the test stack is `https://localhost:8081`
  - the dashboards are `localhost:8082`

  Both stacks are reached through the https proxy that `calendar-notes-platform` installs, with its self-signed certificate. Set by `calendar-notes-infra`, on the local machine only.
- Sync agent: Flux 2.10.1, installed by `calendar-notes-infra`.
- Pipeline: a plain local script in this repo.
- Observability: these are in `calendar-notes-platform` (see [Observability](#observability)):
  - the metrics collector
  - the logs
  - the image scanner
  - the dashboards

## Setup

Run these from the root of this repo. The script tests use bats, kept as git submodules in `scripts/tests/`. Clone with `git clone --recurse-submodules <url>`, or fetch them in an existing copy with `git submodule update --init`.

### 1. Build the platform

This repo says what runs in the cluster, not how the cluster is built. The platform is built by `calendar-notes-infra`, with Terraform:

- the cluster with its three addresses
- the local image registry and its link to the cluster
- the sync agent with its secrets
- what it follows in this repo
- the pipelines' own login with their key file

Follow its README first. Then install the shared services with `calendar-notes-platform`, whose README also makes the https certificate: both stacks' routes need its proxy, so the real app and a pipeline run here need it too.

Once it is built, the sync agent follows the signed `live` tag in this repo on GitHub. The commit the tag points at is the promoted desired state. It applies one item from it: the web app (`prod/`). `.sourceignore` keeps what it fetches to `base/` and `prod/`.

Reference: https://fluxcd.io/flux/components/source/gitrepositories/

### 2. Set up promotion signing

`promote.sh` signs the `live` tag, so it needs `gpg.format ssh` and `user.signingkey` set in this repo. The sync agent refuses a `live` tag that is unsigned or signed by a key it does not trust, and keeps running what it last applied. The public half of this key is the one `calendar-notes-infra` gives the sync agent to trust.

### 3. Promote the first release set

Promote the newest release set, made by the first passing run (see [Promotion](#promotion)):

```sh
./scripts/promote.sh release/<version>
```

Check that Flux has applied it:

```sh
flux get all -A
```

The `gitrepository` line and the `calendar-notes-prod` `kustomization` line should show `True` under `READY`. The web app then answers at `https://localhost:8080`.

> **Note: moving from the plain http address.** Older setups served the real app at `http://localhost:8080`, from node port 30080 on the web service. Browser data is tied to the full address, so events saved there don't show at `https://localhost:8080`. Export them in the app first, then promote the release set that adds the real stack's route, which frees node port 30080, then run `calendar-notes-platform`'s pipeline, which gives that port to the proxy, and import the file at the new address. The app is unreachable between the promotion and the end of that run.

## Desired state

The desired state says what should run in the cluster. It is written with Kustomize, which is built into kubectl. Stacks build on `base/`, never on each other.

- `base/`: the shared description of the web app, a Deployment and a Service that stays inside the cluster, and the one exact version of each app. Each stack is reached from outside only through the proxy.
- `prod/`: the real stack, in the `calendar-notes` namespace, with a route to the proxy's `websecure-live` entrance, `https://localhost:8080`, and the web server's [log reader](#log-reader). This address must never change: browser data is tied to it.
- `test/`: the throwaway test stack, in the `calendar-notes-test` namespace, with a route to the proxy's `websecure-test` entrance, `https://localhost:8081`. Only the pipelines create it, and it is wiped after each run. The namespace itself stays, set up by `calendar-notes-infra`, and the sync agent never reads it.

Each app's version is pinned in `base/kustomization.yaml`, under `images`, so every stack runs the same one. An app is any image named `localhost:5001/calendar-notes-<app>`, such as `calendar-notes-web`; everything else about it, such as its test branch, test image and release set line, follows from that name. Each is always an exact version, never `latest`, with its registry fingerprint beside it (`digest:`), so every stack runs exactly the build that passed, even on a node that holds an older image under the same version. Only `pin.sh` writes these two lines (see [Pinning an app version](#pinning-an-app-version)).

### Check the desired state

Print the full desired state:

```sh
kubectl kustomize prod
```

Ask the cluster whether it is valid, without changing anything:

```sh
kubectl apply --dry-run=client -k prod
```

Each line of the output should end with `(dry run)`, with no errors.

### Check the test stack

Print the test stack, and check that it differs from the real stack only in its namespace and its route. The diff also shows the real stack's Namespace and its log reader, as only the real stack creates its namespace:

```sh
kubectl kustomize test
diff <(kubectl kustomize prod) <(kubectl kustomize test)
```

Reference: https://kubectl.docs.kubernetes.io/references/kustomize/kustomization/

### Run something in the test stack

`test-stack.sh` runs one command inside a fresh test stack, and always wipes it afterwards, even after a failure or Ctrl-C. Its steps and exit codes are in the script's own header. It uses the pipelines' own login, so name their key file, made by `calendar-notes-infra`, in `PIPELINE_KUBECONFIG`, and the https certificate the proxy serves (`calendar-notes.crt`, never its key) in `PIPELINE_CERTIFICATE`:

```sh
PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/test-stack.sh <command> <arguments>
```

It always uses the `kind-calendar-notes` cluster, so another cluster set as the default is never touched, and it stops when either setting is missing, rather than use the default login. The key file only covers the script's own steps: the command itself runs with your usual settings, so a kubectl call inside it uses your default login, which may be able to change the real stack.

> **Note: tools not on the PATH.** The script finds kubectl on the PATH. To use a copy kept elsewhere, name it in `KUBECTL`:
>
> ```sh
> KUBECTL=<tools-dir>/kubectl PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/test-stack.sh <command> <arguments>
> ```

## Pinning an app version

`pin.sh` writes a new version of an app into this repo as a test version and starts its pipeline run, so only this repo writes its own desired state. It serves every app: an app's pipeline, such as `calendar-notes-web`'s, calls it after it pushes its image and test image. Its steps, exit codes and the `--check` form, which an app's pipeline calls before it builds anything, are in the script's own header.

```mermaid
flowchart TD
  call["An app's pipeline hands over the app's name, the version, the image's fingerprint and the image lines"] --> ready{"Ready: no test branch for this version yet, and main-check.sh finds this folder clean"}
  ready -- "no" --> refused(["Refused: no pin is made"])
  ready -- "yes" --> branch["Make the test branch test/app-version from main, and switch to it"]
  branch --> setimage["Pin: kustomize edit set image writes the app's newTag and digest in base/"]
  setimage --> commit["Commit such as 'chore: pin web version 0.2.1', with the image lines, hooks off"]
  commit --> run["Start the pipeline on the test branch, and wait for it"]
  branch & setimage & commit -- "fails" --> undo(["Undone: back to the branch it was on, test branch deleted"])
  run -- "passes" --> passed(["Passed: main holds the pin"])
  run -- "fails, in any way" --> back(["Failed: back on main, test branch deleted, version freed for the app to send again"])
```

A folder with uncommitted changes refuses every pin, so commit or put away unfinished work before an app's run. After a failed run, the run's output shows what failed, as its branch is gone.

The image lines tell [image cleanup](#image-cleanup) whether each image is new: one line for the image and one for the test image, each starting with a label built from the app's name, such as `Web image:` and `Web e2e image:`, followed by either `<fingerprint> (for cleanup purpose)` or `Existing image reused (no cleanup needed)`.

To run it by hand, from any folder:

```sh
KUSTOMIZE=<tools-dir>/kustomize ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
```

It needs the standalone [Kustomize](https://kubectl.docs.kubernetes.io/references/kustomize/) v5 or later, because `kubectl kustomize` can't edit. A run started by an app's pipeline takes it from this copy's own git config when `KUSTOMIZE` is not set, so set it once with `git config pipeline.kustomize <tools-dir>/kustomize`.

Ask the registry for a version's fingerprint:

```sh
curl -sI -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' 'http://localhost:5001/v2/calendar-notes-<app>/manifests/<version>' | grep -i docker-content-digest
```

## Pipeline

`pipeline.sh` is this repo's pipeline. It starts on its own on a test branch (see [Starting on a test branch](#starting-on-a-test-branch)), and can also be run by hand, from any folder, with a test branch checked out. The integration run needs the pipelines' key file, made by `calendar-notes-infra`, in `PIPELINE_KUBECONFIG`, and the https certificate (`calendar-notes.crt`, never its key) in `PIPELINE_CERTIFICATE`; it stops at its settings check when either is missing:

```sh
PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/pipeline.sh
```

The Desired-state check also needs [ShellCheck](https://github.com/koalaman/shellcheck#installing) 0.12 and [shfmt](https://github.com/mvdan/sh#shfmt) 3.15, to lint the shell scripts and check their layout (see [SCRIPTS.md](SCRIPTS.md)), and [gitleaks](https://github.com/gitleaks/gitleaks#installing) 8.30, to scan every commit for keys, tokens and passwords.

> **Note: tools not on the PATH.** The pipeline finds these tools on the PATH:
>
> - kubectl
> - docker
> - trivy
> - yq
> - shellcheck
> - shfmt
> - gitleaks
>
> To use copies kept elsewhere, name them in these variables:
>
> - `KUBECTL`
> - `DOCKER`
> - `TRIVY`
> - `YQ`
> - `SHELLCHECK`
> - `SHFMT`
> - `GITLEAKS`
>
> For example:
>
> ```sh
> KUBECTL=<tools-dir>/kubectl DOCKER=<tools-dir>/docker TRIVY=<tools-dir>/trivy YQ=<tools-dir>/yq SHELLCHECK=<tools-dir>/shellcheck SHFMT=<tools-dir>/shfmt GITLEAKS=<tools-dir>/gitleaks PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/pipeline.sh
> ```

Each stage's details and the exit codes are in the script's own header, and its script conventions in [SCRIPTS.md](SCRIPTS.md).

```mermaid
flowchart TD
  pin["An app's new version, pinned by pin.sh"] --> check
  config["A finished config change from dev, by hand"] --> start(["Commit, merge or rebase on a test/* branch"])
  start --> check{"Branch check"}
  check -- "another run going, other branch, uncommitted file, or main moved past it" --> refused(["Refused: nothing else runs"])
  check -- "ok" --> desired["Desired-state check"]
  desired --> scan["Image scan"]
  scan --> integration["Integration run: each app's end-to-end tests, then the web load-time budget, each in a fresh test stack"]
  integration --> release["Release set: record it, move main forward, delete the test branch"]
  release --> cleanup["Image cleanup"]
  cleanup --> passed(["Passed: the folder is on main"])
  desired & scan & integration & release -- "fails" --> cleanupFailed["Image cleanup"]
  cleanupFailed --> failed(["Failed: the branch is kept, main stays put"])
  passed -. "by hand" .-> promote["Promote the release set"]
```

Stages run fastest first, and a failing step stops the run with a `FAILED` line naming the stage and step.

| Stage | What runs | What stops the run |
|---|---|---|
| Branch check | Claims the run's lock, then checks that the run is on a test branch, that every file is committed, that `main` has not moved since the branch began, and that every commit on the branch has a typed message (see [Commit messages](#commit-messages)) | Another run going; any other branch, such as `dev`; an uncommitted or untracked file, because the stages test the files on disk but the release set is recorded on the commit; `main` having moved, because the two changes were never tested together (bring the branch up to date, which starts a fresh run); or a message without a type |
| Desired-state check | The shell checks, ShellCheck and shfmt (see [SCRIPTS.md](SCRIPTS.md)), a gitleaks scan of every commit for secrets, the [script tests](#script-tests), the scan exceptions against the decisions file (see [Scan review](#scan-review)), a check that every app is pinned with its full registry fingerprint, then a Kustomize build of `prod/` and `test/` | A ShellCheck finding, a badly laid out script, ShellCheck or shfmt not found, a commit holding a key, token or password, gitleaks not found, a failing script test or missing bats submodules, exception files that don't match the decisions file, an app pinned without a fingerprint, or a stack that doesn't build |
| Image scan | Trivy on each pinned app image and its test image, then every other image the real stack names, then a build and scan of the Lighthouse image (see [Image scan](#image-scan)) | A high or critical finding that isn't marked as reviewed, or an image that can't be fetched or scanned |
| Integration run | Each app's end-to-end tests from its test image, one app at a time, then the web app's [load-time budget](#load-time-budget), each in a fresh test stack through `test-stack.sh` | The first app whose tests fail, a number over its budget, or a test stack that doesn't come up |
| Release set | Records a release set when an app or its config changed (see [Versions and release sets](#versions-and-release-sets)), commits its [changelog](#changelog) section, moves `main` forward, switches the folder to `main` and deletes the test branch | `main` can't be moved forward |
| Image cleanup | Runs after every run that held the lock, even a failed or stopped one: frees a failed test version's images, then frees the disk space and restarts the registry (see [Image cleanup](#image-cleanup)) | A removal that fails |

A lock left by a run that is no longer running, such as after a crash, is cleared by the next run. A run that failed or was stopped ends with `Pipeline failed or was stopped`, printed after image cleanup, so image cleanup's own `PASSED: Image cleanup` line just above it is only that stage's result.

A run's output shows only in the terminal that started it, and is not kept once that terminal is closed. The `calendar-notes-web` pipeline works the same way.

### Script tests

`./scripts/script-tests.sh` tests these scripts themselves, with no cluster, Docker, registry or GitHub:

- `pipeline.sh`
- `promote.sh`
- `pin.sh`
- `main-check.sh`
- `scan-review.sh`
- `exceptions.sh`

It needs yq. It shows each test file's passed and failed counts, then only its failed tests with why they failed, and last the total; `./scripts/script-tests.sh --formatter tap` lists every test. The pipeline runs them in its Desired-state check, so a failing script test stops the run. Without the bats submodules, a run by hand skips them with a warning and passes, but a pipeline run fails, naming how to fetch them.

The behavioral tests, `scripts/tests/*-run.bats`, `scripts/tests/scan-review.bats` and `scripts/tests/exceptions.bats`, run each whole script in a throwaway gitops repo. Mock tools in `scripts/tests/fakes/` take the place of these tools:

- `kubectl`
- `flux`
- `docker`
- `curl`
- `kustomize`
- `trivy`
- `git-cliff`

They come first on each test's own `PATH` only, so a test never reaches the real tools or cluster. The promotion tests give the throwaway repo a bare repo as its `origin`, standing in for GitHub, and a throwaway signing key. What each test checks is in its name. The tests follow [TESTS.md](TESTS.md).

Bats, `bats-support` and `bats-assert` are pinned git submodules in `scripts/tests/bats/` and `scripts/tests/test_helper/`. To move to a newer bats, check out its new tag in the submodule and commit the change.

### Bats submodules installation

The submodules were added once, with these commands from the repo root. A fresh clone doesn't need them: `git clone --recurse-submodules` or `git submodule update --init` fetches them.

```sh
git submodule add https://github.com/bats-core/bats-core.git scripts/tests/bats
git submodule add https://github.com/bats-core/bats-support.git scripts/tests/test_helper/bats-support
git submodule add https://github.com/bats-core/bats-assert.git scripts/tests/test_helper/bats-assert
```

Each one is then pinned to a release tag, by checking out the tag in the submodule and committing the change.

### Image scan

This stage scans every image a release set can bring into the real stack: each pinned app image and its test image, by their version, always read from the local image registry so Trivy names them by their registry address, as the VEX statements do, then the third-party images, such as the log reader. A finding in a test version's app image fails the run like failed end-to-end tests, so the app's run fails and its version is freed (see [Image cleanup](#image-cleanup)). Before the cleanup removes the images, the run keeps the report of each app image or test image whose scan failed in `security/failed-scans/`, which git ignores, for the scan review; each run clears the reports of the run before. It lists them from the real stack's own files in `prod/`, so an image added there later is picked up on its own. The observability stack's images are scanned by `calendar-notes-platform`'s own pipeline. The sync agent's and the cluster's own images are installed outside the desired state; the image scanner in the cluster covers them.

Only high and critical findings are shown, whether or not a fix exists, and any of them stops the run, after every image has been scanned, so one run shows all of them. Lower findings are left to the image scanner in the cluster. The first scan downloads Trivy's list of known problems, so it takes longer.

A reviewed high or critical finding with no fixed image yet can be let through in one of two ways, depending on whether its risky code runs here. Both files are written from the scan review's decisions file by `./scripts/exceptions.sh` (see [Scan review](#scan-review)), so they aren't edited by hand.

**Not affected:** the risky code never runs here, such as an SSH flaw in a program that runs no SSH server. These are statements in `vex.openvex.json`, an [OpenVEX](https://openvex.dev) document, with the status `not_affected`, a standard justification such as `vulnerable_code_not_in_execute_path`, and the reason in `impact_statement`. Each statement names the image as its product and the vulnerable package, at its exact version, as a subcomponent. So it only covers that image, and it stops matching by itself when the package version changes, which brings the finding back for a fresh review. It has no end date:

```json
{
  "vulnerability": { "name": "CVE-2026-12345" },
  "products": [
    {
      "@id": "pkg:oci/prometheus?repository_url=quay.io/prometheus/prometheus",
      "subcomponents": [{ "@id": "pkg:golang/golang.org/x/net@v0.61.0" }]
    }
  ],
  "status": "not_affected",
  "justification": "vulnerable_code_not_in_execute_path",
  "impact_statement": "Only reachable through a feature this program does not use."
}
```

A statement that doesn't match leaves the finding in place, so a mistake shows up as a stopped run.

**Accepted for now:** the risky code does run here, but the risk is accepted until a fixed image exists. These go on the allow list, `.trivyignore.yaml`. Each entry names:

- the finding's ID
- why it is accepted
- where it was found
- the date its skip ends

For a program's own libraries, that is the file in the image, under `paths` (the first column of Trivy's findings, such as `bin/prometheus`); for a system package, it is the package and its exact version, under `purls` (such as `pkg:deb/debian/libzstd1@1.5.7%2Bdfsg-1`). The same ID in another file still stops the run, and after the end date the finding stops the run again:

```yaml
vulnerabilities:
  - id: CVE-2026-12345
    statement: Reachable only from inside the cluster. No fixed release yet.
    paths:
      - bin/prometheus
    expired_at: 2026-12-31
```

Before an allow list entry ends, check whether a newer image has the fix. If one does, update to it, and the next scan review drops the entry. If not, review the finding again and move its date in the decisions file.

References: https://trivy.dev/latest/docs/supply-chain/vex/file/ and https://trivy.dev/latest/docs/configuration/filtering/

### Scan review
A scan review decides on every high and critical finding again, at least before the first accepted one's end date. It needs kubectl, yq and Trivy, but no cluster:
```sh
./scripts/scan-review.sh
```
It scans the same images as the pipeline, or takes an app image's or test image's kept report in place of its pinned version after a failed run, with no allow list or VEX file, so nothing is hidden, and updates the decisions file, `security/exceptions.yaml`, which is committed. It holds one entry per finding, grouped by image, with these fields:

- its title
- its description
- its packages
- its files
- its severity
- its fixed versions

A new finding comes in as `undecided`; a decided one keeps its decision until its packages or files change, when it is `undecided` again with its reason kept and its earlier action in `previous_action`; a finding that is gone is dropped. Its head comment explains each field and action.

The run prints what it added, reopened and dropped, and how many entries are kept and still undecided. For each undecided entry, fill in:

- its impact
- its risk
- its action
- its reason

Then write the exception files from the decisions file, and commit all three:
```sh
./scripts/exceptions.sh
```
Only two actions write an exception: `not-affected` a VEX statement, and `accept` an allow list entry; the others leave the finding to stop the run until its fix lands. The Desired-state check runs `./scripts/exceptions.sh --check`, which stops the run, showing the differences, when the exception files don't match the decisions file. Each script's header says the rest.

### Troubleshooting: Pipeline failure due to a scan finding
A run that stops at "Scan the images, high and critical findings" names each finding with its image and package. If a newer image has the fix, update to it. Otherwise, let the finding through with a decision in `security/exceptions.yaml`, not by editing `.trivyignore.yaml` or `vex.openvex.json`, which the Desired-state check refuses:
1. Run `./scripts/scan-review.sh`, which adds the finding as an `undecided` entry with its packages and files filled in. To scan only the one image, copy an existing entry instead, and take its package IDs from `trivy image --format json <image>` (each finding's `PkgIdentifier.PURL`, without the part from `?`).
2. Fill in these, with a justification for `not-affected` or an end date for `accept`:
   - its impact
   - its risk
   - its action
   - its reason
3. Run `./scripts/exceptions.sh`, then commit the decisions file and both exception files.

### Load-time budget

After the end-to-end tests pass, the integration run checks how fast the web app loads, so a slower first load can't slip in unnoticed. Lighthouse loads the page 3 times in a fresh test stack, on its default phone-like slow network with a slowed processor, and judges each number on the middle result, so one slow run on a busy machine doesn't fail the run. A number over its limit fails the run, naming that number.

| Number                                     | Lighthouse name                | Limit              |
| ------------------------------------------ | ------------------------------ | ------------------ |
| Time until the first text or image shows   | `first-contentful-paint`       | 1.8 s (`1800`)     |
| Time until the largest text or image shows | `largest-contentful-paint`     | 2.5 s (`2500`)     |
| Total size downloaded on the first load    | `total-byte-weight`            | 150 KiB (`153600`) |
| Size of the scripts downloaded             | `resource-summary:script:size` | 120 KiB (`122880`) |

The two times are Google's "good" marks for these measures. The script limit is about 15% over the web app's script when it was set, so normal features fit but a heavy new library stops the run. Both sizes are measured compressed, as nginx sends the files. To change a limit, edit its `maxNumericValue` in `lighthouse/web.json`: milliseconds for the times, bytes for the sizes. Nothing is uploaded.

The Lighthouse image is built from `lighthouse/Dockerfile` on this machine and never pushed, because the public Lighthouse CI image sits on an older Debian with many high findings and no fix. It is rebuilt once a day to pick up Debian's newest fixes, and its scan stops the run only on findings with a fix. To move to a newer Lighthouse CI, change its version in the Dockerfile.

Reference: https://github.com/GoogleChrome/lighthouse-ci/blob/main/docs/configuration.md

### Starting on a test branch

Git hooks in `.githooks/` start the pipeline on their own whenever a test branch changes: a commit, a merge (fast-forward or not) or a rebase. A pin made by `pin.sh` is the one exception: its commit skips the hooks, and `pin.sh` starts the run itself. The command waits for the run and shows its output. A change on any other branch starts nothing. A commit on `main`, including a merge commit, is refused, because `main` only moves when a run passes. Switch the hooks on once in each copy of the repo:

```sh
git config core.hooksPath .githooks
git config branch.main.mergeoptions --no-ff
```

The hooks are plain `sh` scripts, so they work wherever git does. To check that they are on, `git config --get core.hooksPath` should print `.githooks`.

A run started by a hook takes these settings from this copy's own git config when they are not already set, so it works whichever terminal or app makes the commit:

- `PIPELINE_KUBECONFIG`
- `PIPELINE_CERTIFICATE`
- `KUBECTL`
- `YQ`
- `SHELLCHECK`
- `SHFMT`
- `GITLEAKS`

Set them once. They stay in `.git/config`, which is never committed:

```sh
git config pipeline.kubeconfig <key-file>
git config pipeline.certificate <cert-dir>/calendar-notes.crt
```

> **Note: tools not on the PATH.** A run finds these tools on the PATH:
>
> - kubectl
> - yq
> - shellcheck
> - shfmt
> - gitleaks
>
> To use copies kept elsewhere, set them once in git config too:
>
> ```sh
> git config pipeline.kubectl <tools-dir>/kubectl
> git config pipeline.yq <tools-dir>/yq
> git config pipeline.shellcheck <tools-dir>/shellcheck
> git config pipeline.shfmt <tools-dir>/shfmt
> git config pipeline.gitleaks <tools-dir>/gitleaks
> ```

`branch.main.mergeoptions --no-ff` makes every merge on `main` a merge commit, even when `main` is only behind, so the hooks refuse it too. Only the pipeline moves `main`.

### Test branches

Every change reaches `main` through a test branch, named `test/<name>`:

- **Test version:** each app's pipeline makes a `test/<app>-<version>` branch for each new version through `pin.sh`, which starts its run (see [Pinning an app version](#pinning-an-app-version)).
- **Config change:** when the work is ready, make a `test/config-<name>` branch from it. Each commit on it starts a run.

`main` only moves when a run on a test branch passes, and only forward. So every commit on `main` has passed, and the app on `main` matches the newest release set; `main` can be ahead of it with pipeline, script or doc changes. A change is tested with the versions on `main`.

### Versions and release sets

- **Release set:** an annotated tag on the commit that passed, recorded only when the app differs from `main`: a pinned app version, or the config in `base/`, `prod/` or `test/`. A change to anything else, such as the pipeline, the scripts or the docs, deploys nothing, so it records no release set. This repo has no version of its own.
- **Name:** the pinned web version, such as `release/1.0.3`. An app config change with the same web version adds a config count, such as `release/1.0.3+config.2`, one higher than the highest one recorded for that web version. In semver, the part after `+` is a build label, which version order ignores, so release sets are ordered by when they were recorded. A name is never reused.
- **Message:** each app's version that passed together, one `calendar-notes-<name>: <version>` line each. It is the only record of the versions.

> **Note: older release sets.** Sets up to `release/0.2.55` were named after this repo's own version, which a `VERSION` file held, and their message has a `calendar-notes-gitops: <version>` line too. They read the same way otherwise.

To list the release sets, newest first, with what each one holds:

```sh
git tag --list 'release/*' --sort=-creatordate -n5
```

### Promotion

`promote.sh` makes a release set the new desired state, so it becomes what runs in the real stack. It is the only way to change the real stack, and it starts no pipeline run. Run it from `main`, so the newest copy of the script, with all its checks, does the promotion; the folder stays where it is. Each step's details are in the script's own header.

```sh
./scripts/promote.sh release/<version>
```

The newest release set is the first one this lists. To go back to an earlier one, see [Rollback](#rollback).

```sh
git tag --list 'release/*' --sort=-creatordate
```

> **Note: tools not on the PATH.** The script finds flux, kubectl and yq on the PATH. To use copies kept elsewhere, name them in `FLUX`, `KUBECTL` and `YQ`:
>
> ```sh
> FLUX=<tools-dir>/flux KUBECTL=<tools-dir>/kubectl YQ=<tools-dir>/yq ./scripts/promote.sh release/<version>
> ```

```mermaid
flowchart TD
  start["promote.sh with a release set's name, from main"] --> set{"Release set: a release/* tag from release/0.2.21 on, with no rejected web version"}
  set -- "no" --> refused(["Refused: nothing changes"])
  set -- "yes" --> live{"What's live: read from the cluster; the web major is not below the live one"}
  live -- "lower major" --> refused
  live -- "ok" --> confirm{"Confirm: shows the live set and the new one, asks y/N"}
  confirm -- "anything but y" --> refused
  confirm -- "y" --> push["Sign and push: move the local live tag to the set, signed, and push only that tag"]
  push --> sync["Sync: Flux applies the commit; wait up to 3 minutes for the web app to be up"]
  sync -- "fails" --> putback(["Failed: nothing recorded; names the set that was live before, to promote again"])
  sync -- "up" --> record["Record the promotion as promoted/n"]
  record --> after["After a new web major: remove older-major web images. After a rollback: ask y/N to pin its web version on main through pin.sh"]
  after --> passed(["Promotion passed"])
```

- **Admin login:** it uses the admin login to the real cluster, the `kind-calendar-notes` context, and a signing key (see [2. Set up promotion signing](#2-set-up-promotion-signing)).
- **A web major is one-way:** the browser refuses an older major, as its storage version is lower, so no rollback can go back past a new major.
- **Only `live` leaves this machine:** the `release/*`, `rejected/*` and `promoted/*` tags stay local, and uncommitted changes never get in. The moving `live` tag keeps no history, so the `promoted/<n>` tags are what name the set that was live before.
- **When the push fails:** the local tag has already moved, so push it by hand with `git push -f origin refs/tags/live`.
- **When the sync fails:** the `live` tag on GitHub already names the new set, so Flux keeps trying it. Promote the set the run names again, then find the cause before promoting the new set once more.
- **Only `promote.sh` should move `live`:** a `live` tag pushed another way must still be signed with a trusted key, or Flux refuses it and keeps running what it last applied.

> **Note: moving from the old `promoted` tag.** Older setups followed a tag named `promoted`. Before the first promotion with this script, put a signed `live` tag on the commit `promoted` points at and push it, apply the `calendar-notes-infra` change that makes the sync agent follow `live`, then delete `promoted` locally and on GitHub. git can't make `promoted/<n>` while a `promoted` tag exists.
>
> ```sh
> git tag -s live 'promoted^{commit}' -m "Promote <release set>"
> git push origin refs/tags/live
> git tag -d promoted
> git push origin :refs/tags/promoted
> ```

To see what is live, and the promotions before it, newest first:

```sh
git tag --points-at live
git tag --list 'promoted/*' --sort=-version:refname -n1
```

### Rollback

A rollback promotes an earlier release set again, and the sync agent applies it. Roll back when the health check fails after a promotion (see [Health check](#health-check)), or when the live version misbehaves. It starts no pipeline run, because the release set was already tested, and the app keeps the same address.

1. Find the release set to go back to: the set that was live before, which `promote.sh` shows as "Live before", from the `promoted/<n>` tags. It is the last set that ran in the real stack, so it is known to work; a newer set that was never promoted may hold the same faulty web version. A set below the live web major, a retired set and a set with a rejected web version are refused.
   ```sh
   git tag --list 'promoted/*' --sort=-version:refname -n1
   ```
2. Promote it by name, from `main`:
   ```sh
   ./scripts/promote.sh release/<version>
   ```
3. Check the cluster's status again (see [Check the cluster's status](#check-the-clusters-status)).
4. Judge the release set you rolled back from. If its web version was at fault, reject that web version (see [Reject a web version](#reject-a-web-version)), and answer y when `promote.sh` offers to pin the promoted web version on `main`. If its config was at fault, leave it unmarked and answer n, so a config fix is tested with that web version, which `main` still holds.

### Reject a web version

Reject a web version after a rollback, when it was at fault. The mark covers every release set that holds that web version, so `promote.sh` refuses them all, and none is chosen for a rollback; the release sets stay in the list as a record. A config fault gets no mark: it is fixed forward. The mark is an annotated tag, `rejected/<web version>`, with the reason as its message, on the commit of the set rolled back from:

```sh
git tag -a rejected/<web version> -m "<reason>" 'release/<release set rolled back from>^{}'
```

Then set the web version on `main` back to a good one, so later changes aren't tested with the faulty one. `promote.sh` offers this after a rollback. To do it later, run `pin.sh` by hand, with the app's name and the good version and its fingerprint as named in that version's own release set (see [Pinning an app version](#pinning-an-app-version)). Until then, every run tests with the faulty web version.

To list the rejected web versions with their reasons:

```sh
git tag --list 'rejected/*' -n1
```

To undo a mark made by mistake:

```sh
git tag -d rejected/<web version>
```

### Image cleanup

Image cleanup frees app versions in the local registry so an app's pipeline can build them again, and keeps every version a rollback may need. It only touches the app images, `calendar-notes-<app>`, and their test images, `calendar-notes-<app>-e2e`; anything else in the registry is never removed. The pipeline's cleanup stage is described in `pipeline.sh`'s header, and both it and `promote.sh` reach the registry through `scripts/lib/registry.sh`.

- **What goes:** only the app versions a run tested and that failed: their tests failed, or, on a test version's branch, the run failed or was stopped at any stage. A passing run, a refused run, and a failed config or pipeline change remove nothing. The pipeline ends with 3 whenever it frees a version. After a new web major is promoted, `promote.sh` removes every older-major web image and test image, as no rollback can go back past it.
- **What stays:** every version a release set names, and older versions that never got one.
- **Shared images:** Docker's build cache can give two versions one image, and removing an image removes every version on it. So each app's pipeline records in the pin commit's image lines whether each image is new (see [Pinning an app version](#pinning-an-app-version)). A reused image stays, and only the failed version's name is removed. An image with no such line, from older pins, stays with its name.
- **Failed removals:** a removal that fails fails the stage, and the disk space is not freed. It does not undo a release set already recorded, and a later run does not try that image again.
- **Local test images:** to run an app's tests, Docker fetches its test image from the registry onto this machine. The cleanup stage removes that local copy after every run, whether it passed, failed or was stopped, and names any copy Docker can't remove. A copy that was already on this machine before the run, such as one an app's pipeline just built, stays, and that pipeline removes its own name. The registry keeps every image.
- **Registry restart:** after the garbage collect frees the disk space, the registry is restarted, because the running registry still remembers the removed layers: without the restart, a later push of the same image would skip uploading them, and the image would then fail to pull. A `calendar-notes-web` push at that same moment could lose layers or fail; if a pushed image then fails to pull, build a new version.

## Commit messages

Every commit message follows [Conventional Commits](https://www.conventionalcommits.org/): a type, then `: ` and a short summary, such as `feat: add the week view`. A scope in brackets and a `!` for a breaking change are optional, such as `fix(form): keep the date on edit` or `feat!: drop the old storage`. Only the first line is checked; the body below it is free.

| Type                                                      | Use it for                                                                       | Changelog heading |
| --------------------------------------------------------- | -------------------------------------------------------------------------------- | ----------------- |
| `fix(security)`                                           | A security fix                                                                   | Security          |
| `feat`                                                    | A new feature                                                                    | Added             |
| `fix`                                                     | A bug fix                                                                        | Fixed             |
| `refactor`, `perf`                                        | A code change that adds no feature and fixes no bug, or one that makes it faster | Changed           |
| `docs`, `test`, `ci`, `chore`, `build`, `style`, `revert` | Docs, tests, the pipeline and other upkeep                                       | Other             |

`scripts/commit-message.sh` holds the rule. The `commit-msg` hook refuses a message without a type as you commit, and the pipeline's branch check refuses a test branch holding one, which also catches commits made with the hooks off. Git's own merge messages, which start with `Merge `, are let through. To check a branch before its run: `./scripts/commit-message.sh --range main..HEAD`.

### Changelog

`CHANGELOG.md` gets a section for each release set, such as `release/1.0.2 (2026-12-06)`. A pass that records no release set adds none, and its commits go in the next section, newest first. The pipeline writes it as its last step before `main` moves: [git-cliff](https://git-cliff.org/) builds it from the commit messages since the last changelog commit, grouped under the headings above, as `cliff.toml` sets out. The pipeline commits it as `docs: changelog for <name>` with the hooks off, so it starts no run, and `main` then moves forward to that commit, right after the tested one. A failed run adds no section.

The pipeline needs git-cliff 2.14 or later. Download it from its [releases page](https://github.com/orhun/git-cliff/releases) and point this copy at it once; the setting stays in `.git/config`, which is never committed:

```sh
git config pipeline.gitCliff <tools-dir>/git-cliff
```

A run started by a hook takes `CLIFF` from that setting when it is not already set. Without either, the pipeline uses the git-cliff on the PATH.

## Health check

After each sync, a health check confirms the web app is up. It has two parts:

- `base/deployment.yaml` has a readiness probe. Every 10 seconds, the cluster asks the web app for its front page. The app counts as up only while it answers. Three missed answers in a row mark it as down.
- The sync item, set up by `calendar-notes-infra`, has `wait: true`. After each sync, Flux waits up to 2 minutes for the web app to be up, and reports the result as its status.

The check only reports. Nothing restarts or rolls back the app automatically.

### Check the cluster's status

```sh
flux get kustomizations -A
```

`True` under `READY` means the last sync was applied and the web app is up. `False` means the check failed, and the `MESSAGE` column says why.

Flux runs the check again at each sync, which is every 10 minutes or whenever the live tag moves. To run it now:

```sh
flux reconcile kustomization calendar-notes-prod --with-source
```

See whether the app is up right now:

```sh
kubectl -n calendar-notes get pods
```

`1/1` under `READY` means the app answers. `0/1` means it doesn't.

Reference: https://fluxcd.io/flux/components/kustomize/kustomizations/#health-checks

## Observability

The observability stack, the metrics collector, the log store with its collector, the image scanner and the dashboards, has its own repo, `calendar-notes-platform`, with its own pipeline, which installs it in the real stack with Helm. It is never part of a release set, and promoting a release set leaves it as it is. Its README says how to check each part.

### Log reader

One part of it lives here, because it runs inside the web pod: the web server's log reader, [Fluent Bit](https://fluentbit.io), in the real stack only. It turns nginx's request events into numbers, requests, errors and response times, for the metrics collector. Its settings are in `prod/log-reader.yaml`, and `prod/log-reader-patch.yaml` adds it to the pod, pinned to one exact version, with the annotations the metrics collector's scrape job reads. Its field names must match the `event` format in the web repo's `nginx.conf`.

It uses the same Fluent Bit image as the log collector in `calendar-notes-platform`, so both share one version and one set of reviewed scan findings: its decisions are in both repos' `security/exceptions.yaml`, which write the "not affected" statements in each `vex.openvex.json`. To update it, change the image tag in `prod/log-reader-patch.yaml` and in the platform's `observability/log-collector-values.yaml` together.

To check its numbers, see the `calendar-notes-platform` README, Check the web server's numbers.

## License

MIT, see [LICENSE](LICENSE).
