# calendar-notes-gitops

How the web app runs. It holds the cluster's desired state (GitOps).

## Contents

- [Build-time choices](#build-time-choices)
- [GitOps](#gitops)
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
  - [Third-party image scan](#third-party-image-scan)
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

## Build-time choices

- Where it runs: any machine that can run Docker and kind. Docker needs at least 6 GB of memory.
- Tools: kubectl v1.37.2 (client), Flux v2.10.1, and [yq](https://github.com/mikefarah/yq) v4.55.1, which reads the YAML that Kustomize builds. The pipeline also needs [Trivy](https://trivy.dev) for the third-party image scan.
- Cluster: kind, a small Kubernetes cluster that runs in Docker, on Kubernetes 1.37, built by `calendar-notes-infra`. The local image registry runs as a separate container linked to it.
- Registry: a container named `calendar-notes-registry`, at `localhost:5001`, set up and linked to the cluster by `calendar-notes-infra`.
- Addresses: the real app is `https://localhost:8080`, the test stack is `https://localhost:8081`, and the dashboards are `localhost:8082`. Both stacks are reached through the https proxy that `calendar-notes-platform` installs, with its self-signed certificate. Set by `calendar-notes-infra`, on the local machine only.
- Sync agent: Flux 2.10.1, installed by `calendar-notes-infra`.
- Pipeline: a plain local script in this repo.
- Observability: the metrics collector, the logs, the image scanner and the dashboards are in `calendar-notes-platform` (see Observability).

## GitOps

How the cluster is set up, what it should run, and how a change gets there: the desired state, the pipeline, promotion and the health check.

## Setup

Run these from the root of this repo. The script tests use bats, kept as git submodules in `scripts/tests/`. Clone with `git clone --recurse-submodules <url>`, or fetch them in an existing copy with `git submodule update --init`.

### 1. Build the platform

This repo says what runs in the cluster, not how the cluster is built. The platform is built by `calendar-notes-infra`, with Terraform: the cluster with its three addresses, the local image registry and its link to the cluster, the sync agent with its secrets, what it follows in this repo, and the pipelines' own login with their key file. Follow its README first. Then install the shared services with `calendar-notes-platform`, whose README also makes the https certificate: both stacks' routes need its proxy, so the real app and a pipeline run here need it too.

Once it is built, the sync agent follows the signed `live` tag in this repo on GitHub. The commit the tag points at is the promoted desired state. It applies one item from it: the web app (`prod/`). `.sourceignore` keeps what it fetches to `base/` and `prod/`.

Reference: https://fluxcd.io/flux/components/source/gitrepositories/

### 2. Set up promotion signing

`promote.sh` signs the `live` tag, so it needs `gpg.format ssh` and `user.signingkey` set in this repo. The sync agent refuses a `live` tag that is unsigned or signed by a key it does not trust, and keeps running what it last applied. The public half of this key is the one `calendar-notes-infra` gives the sync agent to trust.

### 3. Promote the first release set

Promote the newest release set, made by the first passing run (see Promotion below):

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

The desired state says what should run in the cluster. It is written with Kustomize, which is built into kubectl.

- `base/`: the shared description of the web app (a Deployment and a Service that stays inside the cluster), and the one exact version of each app. Each stack is reached from outside only through the proxy.
- `prod/`: the real stack. It builds on `base/`, sets the `calendar-notes` namespace, and adds a route (`route.yaml`) to the proxy's shared https Gateway, whose entrance `websecure-live` is `https://localhost:8080`. That entrance takes routes from `calendar-notes` only. This address must never change: browser data is tied to it. It also adds the web server's log reader (see Log reader).
- `test/`: the throwaway test stack. It builds on `base/`, sets the `calendar-notes-test` namespace, and adds a route (`route.yaml`) to the proxy's shared https Gateway, whose entrance `websecure-test` is `https://localhost:8081`. That entrance takes routes from `calendar-notes-test` only. The pipelines' login may create and wipe that route in its namespace only, a right `calendar-notes-infra` gives it. Only the pipelines create it, and it is wiped after each run. The `calendar-notes-test` namespace itself stays, and is set up by `calendar-notes-infra`. The sync agent never reads it.

Each app's version is pinned in `base/kustomization.yaml`, under `images`, so every stack runs the same one. An app is any image named `localhost:5001/calendar-notes-<app>`, such as `calendar-notes-web`; everything else about it, such as its test branch, test image and release set line, follows from that name. Each is always an exact version, never `latest`, with its registry fingerprint beside it (`digest:`), so every stack runs exactly the build that passed, even on a node that holds an older image under the same version. Only `pin.sh` writes these two lines (see Pinning an app version). Stacks build on `base/`, never on each other.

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

Print the test stack, and check that it differs from the real stack only in its namespace, its service type and its route. The real stack also creates its `calendar-notes` namespace, while the test namespace is set up by `calendar-notes-infra`, so the diff also shows the real stack's Namespace and its log reader.:

```sh
kubectl kustomize test
diff <(kubectl kustomize prod) <(kubectl kustomize test)
```

Reference: https://kubectl.docs.kubernetes.io/references/kustomize/kustomization/

### Run something in the test stack

`test-stack.sh` runs one command inside a fresh test stack. It uses the pipelines' own login, so name their key file (made by `calendar-notes-infra`) in `PIPELINE_KUBECONFIG`, and the https certificate the proxy serves (`calendar-notes.crt`, made by hand as `calendar-notes-platform`'s README describes, never its key) in `PIPELINE_CERTIFICATE`:

```sh
PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/test-stack.sh <command> <arguments>
```

It does four things, in order:

1. Wipes any test stack left over from an earlier run that was stopped.
2. Creates the test stack from `test/`, and waits up to 2 minutes for every Deployment in the `calendar-notes-test` namespace to be up, whichever apps it holds. It then waits up to 30 more seconds for `https://localhost:8081` to answer, checking it against the certificate, because the address starts reaching the app a few seconds after the cluster reports it up.
3. Runs the command.
4. Wipes the test stack, whether the command passed, failed or was stopped with Ctrl-C. The `calendar-notes-test` namespace stays.

The script ends with the command's own result, or with 3 when the test stack could not be wiped or created. It always uses the `kind-calendar-notes` cluster, so another cluster set as the default is never touched. Without `PIPELINE_KUBECONFIG` it stops, rather than use the default login, and without `PIPELINE_CERTIFICATE` it stops too. The pipelines' login can't reach the real stack.

The key file only covers the script's own steps. The command itself runs with your usual settings, so a kubectl call inside it uses your default login, which may be able to change the real stack.

> **Note: tools not on the PATH.** The script finds kubectl on the PATH. To use a copy kept elsewhere, name it in `KUBECTL`:
>
> ```sh
> KUBECTL=<tools-dir>/kubectl PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/test-stack.sh <command> <arguments>
> ```

## Pinning an app version

`pin.sh` writes a new version of an app into this repo as a test version. It serves every app: an app's pipeline, such as `calendar-notes-web`'s, calls it after it pushes its image and test image, with the app's name, the version, the image's registry fingerprint and the image lines, so only this repo writes its own desired state. It can also be run by hand, from any folder:

```sh
KUSTOMIZE=<tools-dir>/kustomize ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
```

- It needs git and the standalone [Kustomize](https://kubectl.docs.kubernetes.io/references/kustomize/) v5 or later, because `kubectl kustomize` can't edit. `KUSTOMIZE` names a copy that is not on the PATH; a run started by an app's pipeline takes it from this copy's own git config when it is not set, so set it once with `git config pipeline.kustomize <tools-dir>/kustomize`.
- It refuses when it already has the `test/<app>-<version>` branch, when the app's name is not lowercase letters, digits and dashes, and when the fingerprint is not `sha256:` with 64 hex characters.
- It makes `test/<app>-<version>` from `main`, sets the image with `kustomize edit set image localhost:5001/calendar-notes-<app>:<version>@<fingerprint>`, which writes that app's `newTag:` and `digest:` and leaves other apps alone, and commits `chore: pin <app> version <version>` with the image lines, which image cleanup reads: one for the image and one for the test image, each starting with a label built from the app's name, such as `Web image:` and `Web e2e image:`, followed by either `<fingerprint> (for cleanup purpose)` for a new image or `Existing image reused (no cleanup needed)`. Git hooks are off for that commit, because `pin.sh` starts the pipeline itself.
- It first runs `main-check.sh`, which checks that this folder has a `main` branch and no uncommitted changes, and changes nothing. When the folder has uncommitted changes, `pin.sh` refuses the pin, says why, and ends with 1, so commit or put away unfinished work before an app's run. When the folder passes, `pin.sh` makes the test branch here, switches to it, commits, and starts the pipeline through `.githooks/start-pipeline`, the same way the hooks do, then waits for it. It ends with 0 when the run passes, and 3 when it failed in any way, such as in the app's end-to-end tests or on a stopped cluster, with a `WARNING` line that repeats the run's `FAILED` line. Either way, the run's image cleanup frees the version (see Image cleanup). After a failed run, however it failed, `pin.sh` switches this folder back to `main` and deletes the test branch with its pin, so the app's pipeline can send the same version again; the run's output shows what failed. A run you start yourself on your own test branch leaves the folder on it, to fix and commit again.
- If a step fails before the commit, the folder goes back to the branch it was on, and the test branch is deleted. It then ends with 1.
- `./scripts/pin.sh --check` only runs `main-check.sh` and changes nothing. An app's pipeline calls it before it builds anything, so a folder that can't take a test version stops that run early. It ends with 0 when the folder is ready, and 1 with the reason when not.

Ask the registry for a version's fingerprint:

```sh
curl -sI -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' 'http://localhost:5001/v2/calendar-notes-<app>/manifests/<version>' | grep -i docker-content-digest
```

## Pipeline

`pipeline.sh` is this repo's pipeline. It starts on its own on a test branch (see Starting on a test branch below), and can also be run by hand, from any folder, with a test branch checked out. The integration run needs the pipelines' key file (made by `calendar-notes-infra`) in `PIPELINE_KUBECONFIG`, and the https certificate (`calendar-notes.crt`, never its key) in `PIPELINE_CERTIFICATE`; it stops at its settings check when either is missing:

```sh
PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/pipeline.sh
```

> **Note: tools not on the PATH.** The pipeline finds kubectl, docker, trivy and yq on the PATH. To use copies kept elsewhere, name them in `KUBECTL`, `DOCKER`, `TRIVY` and `YQ`:
>
> ```sh
> KUBECTL=<tools-dir>/kubectl DOCKER=<tools-dir>/docker TRIVY=<tools-dir>/trivy YQ=<tools-dir>/yq PIPELINE_KUBECONFIG=<key-file> PIPELINE_CERTIFICATE=<cert-dir>/calendar-notes.crt ./scripts/pipeline.sh
> ```

Its script conventions are in [SCRIPTS.md](SCRIPTS.md).

```mermaid
flowchart TD
  pin["An app's pipeline pins a new version through pin.sh"] -- "folder clean: pin.sh starts the run" --> check
  pin -. "after a failed run" .-> backtomain(["pin.sh switches the folder back to main, deletes the branch"])
  pin -- "folder has uncommitted changes" --> pinrefused(["Refused: no pin is made"])
  config["A finished config change from dev, by hand"] --> start(["Commit, merge or rebase on a test/* branch"])
  start --> check{"Branch check"}
  check -- "another run going, other branch, uncommitted file, or main moved past it" --> refused(["Refused: nothing else runs"])
  check -- "ok" --> desired["Desired-state check"]
  desired --> scan["Third-party image scan"]
  scan --> integration["Integration run: each app's end-to-end tests, then the web load-time budget, each in a fresh test stack"]
  integration --> release["Release set: record it, move main forward, delete the test branch"]
  release --> cleanup["Image cleanup"]
  cleanup --> passed(["Passed: the folder is on main"])
  desired & scan & integration & release -- "fails" --> cleanupFailed["Image cleanup"]
  cleanupFailed --> failed(["Failed: the branch is kept, main stays put"])
  passed -. "by hand" .-> promote["Promote the release set (see Promotion)"]
```

Stages run fastest first, and a failing step stops the run with a `FAILED` line naming the stage and step. Today it has six stages:

- **Branch check:** the run claims the lock (see below), finds yq, and is on a test branch, everything is committed, `main` has not moved past it, and every commit on the branch has a typed message (see Commit messages). Any other branch, such as `dev`, is refused. Uncommitted or untracked files are refused too, because the stages test the files on disk but the release set is recorded on the commit. If `main` has moved since the branch began, bring the branch up to date with `main` and run again, because the two changes were never tested together.
- **Desired-state check:** the script tests pass (see Script tests below); then every app is pinned with its own full registry fingerprint (a `digest: sha256:<64 hex characters>` line in its entry in `base/kustomization.yaml`), or the run stops and names each app without one; then the real stack's web app (`prod/`) and the test stack (`test/`) both build with Kustomize. `base/` is built as part of the web app and the test stack. It needs no cluster.
- **Third-party image scan:** every image the real stack names, other than the app images, is scanned with Trivy for known security problems, such as the log reader. Then the Lighthouse image the integration run uses is built and scanned (see Load-time budget below). See Third-party image scan below. It needs Trivy and the internet.
- **Integration run:** every pinned app's end-to-end tests run, one app at a time, each in a fresh test stack through `test-stack.sh`, which always wipes it. They come from the app's test image, `localhost:5001/calendar-notes-<app>-e2e`, at the same version as the app's `newTag`, so the tests always match the app. Docker starts it on this machine, on the cluster's Docker network (`kind`), and passes it the test stack's address there (`https://calendar-notes-control-plane:30081`), because `localhost` inside a container is the container itself. Before the tests, the pipeline makes the test browsers' trust store: Chromium's `~/.pki/nssdb` on Linux, holding only the certificate, made with `certutil` in the Lighthouse image. It mounts the store where each test container's browser looks, so the browser trusts the test stack rather than skipping the warning, as service workers need, and the test images need neither the certificate nor a tool to add it. The store goes when the run ends. Each test gets a fresh browser profile, so browser storage starts empty. It needs Docker. The first app whose tests fail stops the run. Then the Lighthouse image checks the web app's load-time budget in another fresh test stack (see Load-time budget below).
- **Release set:** when the app differs from `main`, a release set records each app's version (see Versions and release sets). A pass that changes only the pipeline, the scripts or the docs records none. When a set is recorded, its changelog section is committed (see Changelog). Either way `main` moves forward to the newest commit. The folder then switches to `main`, which holds the same commit, so no file changes, and the test branch is deleted. A failed run never gets here, so it makes no release set, leaves `main` alone and keeps its test branch. A re-run of a commit that already has a release set makes no new one.
- **Image cleanup:** frees each app version whose tests failed in this run, and the test version a failed run was testing, whatever stage failed, unless a release set names it: it removes the version's new image and test image from the local registry, or only the version's name where it reuses an earlier version's image. Then it frees the disk space with the registry's garbage collect, whose log shows only when it fails, and restarts the registry. See Image cleanup below. It needs curl and Docker only when it removes an image or a name.

Runs go one at a time. A run takes a lock folder in the system's temp folder as its first step, and a run that finds another one going fails at once and changes nothing. A lock left by a run that is no longer running, such as after a crash, is cleared by the next run. The lock is removed when the run ends: pass, fail or Ctrl-C. A run that held the lock always runs image cleanup first, even when an earlier stage failed or it was stopped.

A passing run ends with `Pipeline passed`. A run that failed or was stopped ends with `Pipeline failed or was stopped`, printed after image cleanup, so image cleanup's own `PASSED: Image cleanup` line just above it is only that stage's result.

A run's output shows only in the terminal that started it, and is not kept once that terminal is closed. The `calendar-notes-web` pipeline works the same way; see that repo's README.

### Script tests

`./scripts/script-tests.sh` tests `pipeline.sh`, `promote.sh` and `pin.sh` themselves, with no cluster, Docker, registry or GitHub. It needs yq, which the scripts use to read the YAML the mock tools print. It shows each test file's passed and failed counts, followed by only its failed tests, with why they failed, and last the total. `./scripts/script-tests.sh --formatter tap` lists every test. The pipeline runs them first in its Desired-state check, so a failing script test stops the run. Without the bats submodules, a run by hand skips them with a warning and passes, but a pipeline run fails, naming how to fetch them. The tests follow [TESTS.md](TESTS.md).

- **Behavioral tests** (`scripts/tests/pipeline-run.bats`, `scripts/tests/promote-run.bats`, `scripts/tests/pin-run.bats` and `scripts/tests/main-check-run.bats`) run each whole script in a throwaway gitops repo. Mock tools in `scripts/tests/fakes/` take the place of `kubectl`, `flux`, `docker`, `curl`, `kustomize` and `trivy`: they record each call and pass. The mock `docker` plays a test image, whose tests pass or fail as each test sets, and the Lighthouse image, whose load-time budget holds or breaks as each test sets. The mock `kubectl` builds the real stack with one third-party image, so the image scan has one to scan, and the mock `trivy` finds nothing. The real `test-stack.sh` runs too. The pipeline tests check the happy path of a run on a test branch: the release set names the web version, `main` moves forward to the tested commit, the test branch is deleted, the test stack waits for every Deployment, and the web test image runs against the test stack; and that image cleanup removes the image and new e2e image of a web version whose end-to-end tests failed, removes only the names of a failed version that reuses earlier images, frees a test version whose run failed outside its end-to-end tests too, removes nothing when the tests pass or a config change's run fails, and that a failed test version's run ends with 3, and that a broken load-time budget fails the run. The pin tests check the test branch, the commit and the kustomize call, that a clean folder starts the pipeline on the test branch, that a folder with uncommitted changes is refused with its own files untouched, that `--check` only answers whether the folder is ready, that a refused or failed pin leaves nothing behind, and that after any failed run the test branch is deleted. The throwaway repo's `scripts/script-tests.sh` is a mock, so a test run never starts the script tests inside itself. The main-check tests check that a clean folder passes and one with uncommitted changes is refused. The promotion tests give the throwaway gitops repo a bare repo as its `origin`, standing in for GitHub, and a throwaway signing key. They check that the `live` tag on `origin` is a signed tag on the release set's commit, that the local `live` tag moves to it, and that the sync agent fetches the git source; that "Live before" skips repeat promotions of the live set; that a failed sync fails the run, records no promotion and names the set to put back, with the mock `flux` failing the apply when `FAKE_APPLY_RESULT` is set; and that a rejected release set is refused, with nothing pushed.

The mocks come first on each test's own `PATH` only, so a test never reaches the real tools or cluster. Bats, `bats-support` and `bats-assert` are pinned git submodules in `scripts/tests/bats/` and `scripts/tests/test_helper/`. To move to a newer bats, check out its new tag in the submodule and commit the change.

### Bats submodules installation

The submodules were added once, with these commands from the repo root. A fresh clone doesn't need them: `git clone --recurse-submodules` or `git submodule update --init` fetches them.

```sh
git submodule add https://github.com/bats-core/bats-core.git scripts/tests/bats
git submodule add https://github.com/bats-core/bats-support.git scripts/tests/test_helper/bats-support
git submodule add https://github.com/bats-core/bats-assert.git scripts/tests/test_helper/bats-assert
```

Each one is then pinned to a release tag, by checking out the tag in the submodule and committing the change.

### Third-party image scan

Each app's image and test image are scanned in the app's own pipeline, so this stage scans the other images a release set can bring into the real stack. It lists them from the real stack's own files in `prod/`, built with Kustomize, such as the log reader in `prod/log-reader-patch.yaml`. An image added to them later is picked up on its own. The observability stack's images are scanned by `calendar-notes-platform`'s own pipeline, with its own allow list. The sync agent's own images and the cluster's system images are installed outside the desired state, so they are not scanned here; the image scanner in the cluster covers them (see the `calendar-notes-platform` README, Image scanner).

Each image is scanned once, for high and critical findings, whether or not a fix exists. The run stops on any such finding, after every image has been scanned, so one run shows all of them. Unknown, low and medium findings are not shown, so the output holds only what needs action; the image scanner in the cluster records them for running images (see the `calendar-notes-platform` README, Image scanner). An image that can't be fetched or scanned stops the run too. The first scan downloads Trivy's list of known problems, so it takes longer.

A reviewed high or critical finding with no fixed image yet can be let through in one of two ways, depending on whether its risky code runs here.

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

The image product is `pkg:oci/<image name>?repository_url=<registry>/<repository>`, with Docker Hub images under `index.docker.io`. The package is the purl Trivy reports for it, such as `pkg:golang/...`, `pkg:deb/debian/...` or `pkg:apk/alpine/...`. A statement that doesn't match leaves the finding in place, so a mistake shows up as a stopped run.

**Accepted for now:** the risky code does run here, but the risk is accepted until a fixed image exists. These go on the allow list, `.trivyignore.yaml`. Each entry names the finding's ID, why it is accepted, where it was found, and the date its skip ends. For a program's own libraries, that is the file in the image, under `paths` (the first column of Trivy's findings, such as `bin/prometheus`); for a system package, it is the package and its exact version, under `purls` (such as `pkg:deb/debian/libzstd1@1.5.7%2Bdfsg-1`). The same ID in another file still stops the run, and after the end date the finding stops the run again:

```yaml
vulnerabilities:
  - id: CVE-2026-12345
    statement: Reachable only from inside the cluster. No fixed release yet.
    paths:
      - bin/prometheus
    expired_at: 2026-12-31
```

Before an allow list entry ends, check whether a newer image has the fix. If one does, update to it and remove the entry. If not, review the finding again and move its date.

References: https://trivy.dev/latest/docs/supply-chain/vex/file/ and https://trivy.dev/latest/docs/configuration/filtering/
Reference: https://trivy.dev/latest/docs/configuration/filtering/

### Load-time budget

After the end-to-end tests pass, the integration run checks how fast the web app loads, so a slower first load can't slip in unnoticed. It runs after them, so a broken page fails with a clear test message rather than as a missing number. In a fresh test stack, Docker starts the Lighthouse image on the cluster's network, with the `lighthouse/` folder mounted read-only and the run's trust store where its Chromium looks (see Integration run above). Lighthouse loads the page 3 times on its default phone-like slow network, with a slowed processor, and judges each number on the middle of the 3 results, so one slow run on a busy machine doesn't fail the run. The log shows each number's middle result next to its limit. A number over its limit fails the run, naming that number, and a failed run on a test version fails the app's own run too.

| Number                                     | Lighthouse name                | Limit              |
| ------------------------------------------ | ------------------------------ | ------------------ |
| Time until the first text or image shows   | `first-contentful-paint`       | 1.8 s (`1800`)     |
| Time until the largest text or image shows | `largest-contentful-paint`     | 2.5 s (`2500`)     |
| Total size downloaded on the first load    | `total-byte-weight`            | 150 KiB (`153600`) |
| Size of the scripts downloaded             | `resource-summary:script:size` | 120 KiB (`122880`) |

The Lighthouse image is built by the pipeline on this machine, in the Third-party image scan stage, from `lighthouse/Dockerfile`, and is never pushed. It holds only Node, a pinned Lighthouse CI version, Debian's Chromium and NSS's `certutil`, which makes the run's trust store, because the public Lighthouse CI image sits on an older Debian with tools the check never uses, and its scan shows many high findings with no fix. It is rebuilt once a day, so the first run each day picks up Debian's newest fixes, and only the latest build is kept. Its scan stops the run only on high and critical findings with a fix, as the web test image's scan does, because building again picks up a fix. To move to a newer Lighthouse CI, change its version in the Dockerfile.

The two times are Google's "good" marks for these measures. The script limit is about 15% over the web app's script when it was set, so normal features fit but a heavy new library stops the run. Both sizes are measured as nginx sends the files, compressed, so they follow any change to its compression. To change a limit, edit its `maxNumericValue` in `lighthouse/web.json`: milliseconds for the times, bytes for the sizes. `numberOfRuns` there sets how many times the page loads. The reports stay inside the container and go with it; nothing is uploaded.

Reference: https://github.com/GoogleChrome/lighthouse-ci/blob/main/docs/configuration.md

### Starting on a test branch

Git hooks in `.githooks/` start the pipeline on their own whenever a test branch changes: a commit, a merge (fast-forward or not) or a rebase. A pin made by `pin.sh` is the one exception: its commit skips the hooks, and `pin.sh` starts the run itself. The command waits for the run and shows its output. A change on any other branch starts nothing. A commit on `main`, including a merge commit, is refused, because `main` only moves when a run passes. Switch the hooks on once in each copy of the repo:

```sh
git config core.hooksPath .githooks
```

The hooks are plain `sh` scripts, so they work wherever git does. To check that they are on, `git config --get core.hooksPath` should print `.githooks`.

A run started by a hook takes `PIPELINE_KUBECONFIG`, `PIPELINE_CERTIFICATE`, `KUBECTL` and `YQ` from this copy's own git config when they are not already set, so it works whichever terminal or app makes the commit. Set them once. They stay in `.git/config`, which is never committed:

```sh
git config pipeline.kubeconfig <key-file>
git config pipeline.certificate <cert-dir>/calendar-notes.crt
```

> **Note: tools not on the PATH.** A run finds kubectl and yq on the PATH. To use copies kept elsewhere, set them once in git config too:
>
> ```sh
> git config pipeline.kubectl <tools-dir>/kubectl
> git config pipeline.yq <tools-dir>/yq
> ```

A fast-forward of `main`, such as `git merge <branch>` on `main` when `main` is only behind, makes no commit, so it is not refused. Only the pipeline should move `main`.

### Test branches

Every change reaches `main` through a test branch, named `test/<name>`:

- **Test version:** each app's pipeline, such as `calendar-notes-web`'s, makes a `test/<app>-<version>` branch for each new version through `pin.sh`, which starts its run. While this folder has uncommitted changes, `pin.sh` refuses the pin (see Pinning an app version).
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

`promote.sh` makes a release set the new desired state, so it becomes what runs in the real stack. It is the only way to change the real stack, and it starts no pipeline run. Run it from `main`, so the newest copy of the script, with all its checks, does the promotion. Name the release set to promote, whether the newest one or an earlier one for a rollback. The folder stays where it is:

```sh
./scripts/promote.sh release/<version>
```

The newest release set is the first one this lists (see Versions and release sets above):

```sh
git tag --list 'release/*' --sort=-creatordate
```

To go back to an earlier release set, see Rollback below.

> **Note: tools not on the PATH.** The script finds flux, kubectl and yq on the PATH. To use copies kept elsewhere, name them in `FLUX`, `KUBECTL` and `YQ`:
>
> ```sh
> FLUX=<tools-dir>/flux KUBECTL=<tools-dir>/kubectl YQ=<tools-dir>/yq ./scripts/promote.sh release/<version>
> ```

The script uses the admin login to the real cluster, the `kind-calendar-notes` context. Its steps, in order:

- **Release set:** yq is there, and the named release set is a `release/*` tag from `release/0.2.21` on. Anything else, such as a typo, a branch name or no name at all, is refused. Older release sets are retired: sets before `0.2` have no web image left in the registry, and sets from `0.2.0` to `0.2.20` carry rejected marks on the set itself, from before a mark named a web version. A release set that holds a rejected web version is refused, and the reason is shown (see Reject a web version below).
- **What's live:** the commit the real stack last applied, read from the cluster and named by its release set, and the set that was live before it: the newest `promoted/<n>` record on a commit other than the live one. Records on the live commit are skipped, as promoting the live set again, such as to put it back after a failed sync, records it once more. The local `live` git tag should be on the live commit. If it isn't, a warning says so. A release set whose web major is below the live set's is refused, because a web major is one-way: the browser refuses an older major, as its storage version is lower.
- **Confirm:** shows the release set running now and the one to promote, with their versions, and asks y/N. Anything else stops the promotion with nothing changed. When the release set brings a new web major, a warning first says that every older-major web image and test image will be removed, and that no rollback can go back past it.
- **Sign and push:** needs a signing key (`gpg.format ssh` and `user.signingkey` set in this repo). The local `live` git tag moves to the release set as a signed tag, and only that tag is pushed to GitHub, which also uploads its commit if GitHub does not have it. The `release/*`, `rejected/*` and `promoted/*` tags stay local. Uncommitted changes in this folder never get in. `.sourceignore` keeps what Flux fetches to `base/` and `prod/`. If the push fails, the local tag has already moved, and the script says to push it by hand with `git push -f origin refs/tags/live`.
- **Sync:** Flux fetches the `live` tag and applies its commit now, and the script waits up to 3 minutes until Flux has applied it and the web app is up. The promotion is then recorded as a local annotated tag, `promoted/<n>`, one higher than the last, on the promoted commit, with the release set's name as its message. The moving `live` tag keeps no history, so this record is what names the set that was live before. When a Sync step fails, the run fails and records nothing, but the `live` tag on GitHub already names the new set, so Flux keeps trying it. The run names the set that was live before this promotion and the command to put it back, such as `./scripts/promote.sh release/1.0.3`; promote that set again, then find the cause before promoting the new set once more.
- **Older images:** only after a new web major. Every web image and web test image with an older major is removed from the local registry, then the disk space is freed (see Image cleanup below).
- **Rollback:** only after promoting a set older than the live one. It asks y/N whether to pin the promoted web version on `main` through `pin.sh`, with the fingerprint recorded in that release set, so later changes aren't tested with the web version rolled back from. Answering y starts that pin's pipeline run.

A passing promotion ends with `Promotion passed`.

Only `promote.sh` should move `live`. A `live` tag pushed another way must still be signed with a trusted key, or Flux refuses it and keeps running what it last applied.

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

A rollback promotes an earlier release set again, and the sync agent applies it. Roll back when the health check fails after a promotion (see Health check below), or when the live version misbehaves. It starts no pipeline run, because the release set was already tested, and the app keeps the same address.

1. Find the release set to go back to: the set that was live before, which `promote.sh` shows as "Live before", from the `promoted/<n>` tags. It is the last set that ran in the real stack, so it is known to work; a newer set that was never promoted may hold the same faulty web version. A set below the live web major, a retired set and a set with a rejected web version are refused.
   ```sh
   git tag --list 'promoted/*' --sort=-version:refname -n1
   ```
2. Promote it by name, from `main`:
   ```sh
   ./scripts/promote.sh release/<version>
   ```
3. Check the cluster's status again (see Check the cluster's status below).
4. Judge the release set you rolled back from. If its web version was at fault, reject that web version (see Reject a web version below), and answer y when `promote.sh` offers to pin the promoted web version on `main`. If its config was at fault, leave it unmarked and answer n, so a config fix is tested with that web version, which `main` still holds.

### Reject a web version

Reject a web version after a rollback, when it was at fault. The mark covers every release set that holds that web version, so `promote.sh` refuses them all, and none is chosen for a rollback; the release sets stay in the list as a record. A config fault gets no mark: it is fixed forward. The mark is an annotated tag, `rejected/<web version>`, with the reason as its message, on the commit of the set rolled back from:

```sh
git tag -a rejected/<web version> -m "<reason>" 'release/<release set rolled back from>^{}'
```

Then set the web version on `main` back to a good one, so later changes aren't tested with the faulty one. `promote.sh` offers this after a rollback. To do it later, `pin.sh` does it by hand, with the app's name and the good version and its fingerprint as named in that version's own release set (see Pinning an app version). Until then, every run tests with the faulty web version.

To list the rejected web versions with their reasons:

```sh
git tag --list 'rejected/*' -n1
```

To undo a mark made by mistake:

```sh
git tag -d rejected/<web version>
```

### Image cleanup

Image cleanup only touches the app images, `calendar-notes-<app>`, and their test images, `calendar-notes-<app>-e2e`. Anything else in the registry is never removed. A test image stays as long as its app image does. Every version a release set names is kept, because a rollback may pick any release set, until a new web major is promoted: then every older-major web image and test image is removed, as no rollback can go back past it.

The pipeline removes only the app versions its run tested, and only when their tests failed, or, on a test version's branch, when the run failed or was stopped at any stage, so the app's pipeline can build that version again. Every other version stays, including older versions that never got a release set. A passing run, a run refused because another is going, and a failed config or pipeline change remove nothing. The pipeline ends with 3 whenever it frees a version.

Two versions can share one image: Docker's build cache gives a commit that leaves a built image unchanged the same image as an earlier version, and removing an image removes every version on it. This goes for test images too, such as when only the app changed. So each app's pipeline asks the registry before each push, and records in each test version's "chore: pin <app> version <version>" commit (or "Pin <app> version <version>", in pins from before commit messages had a type) whether its image and test image are new (see the `calendar-notes-web` README, Test version). Image cleanup removes the failed image by the fingerprint (digest) on the `<App> image:` line of that commit, such as `Web image:`, and its test image by the one on the `<App> e2e image:` line. An image whose line says `Existing image reused (no cleanup needed)` stays, as an earlier version names it too, and only the failed version's name is removed, so the app's pipeline can use that version again. An image with no such line, such as a test version from before this wording, stays with its name. When the removal fails, the stage fails and the disk space is not freed. A failed cleanup does not undo a release set already recorded. An image that a failed cleanup could not remove stays, and is not tried again by a later run.

After a new web major is promoted, `promote.sh` removes every web image and web test image with an older major: it asks the registry for each version's fingerprint and removes each image once, as several versions can share one. When a removal fails, it tries the rest, then the step fails; the promotion itself has already passed.

Both the pipeline and `promote.sh` reach the registry through the shared helpers in `scripts/lib/registry.sh`.

Garbage collect removes only the layers that no image points to. Right after it works, the registry is restarted, because the running registry still remembers the removed layers: without the restart, a later push of the same image would skip uploading them, and the image would then fail to pull, as those layers are gone. Garbage collect and the restart run while no other `calendar-notes-gitops` run can start, but a `calendar-notes-web` push at the same moment could lose layers or fail. If a pushed image then fails to pull, build a new version.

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

One part of it lives here, because it runs inside the web pod: the web server's log reader. It gives the metrics collector the web server's numbers: requests, errors and response times. nginx sends one structured event per request, a JSON object, over syslog to a log reader, [Fluent Bit](https://fluentbit.io), which runs as a second container in the web pod, in the real stack only. `prod/log-reader.yaml` holds its settings, and `prod/log-reader-patch.yaml` adds it to the pod, pinned to one exact version, with its memory capped at 64 MiB. It removes the syslog header, reads the event's fields with a JSON parser, and turns them into numbers with its `log_to_metrics` filter. It serves the numbers on port 4040, which the web service does not open. Its field names must match the `event` format in the web repo's `nginx.conf`. The log store gets the same events from the web server's console output, through the log collector. The patch also gives the web pod the `prometheus.io/scrape` and `prometheus.io/port` annotations, so the metrics collector's default `kubernetes-pods` scrape job collects these numbers.

It uses the same Fluent Bit image as the log collector in `calendar-notes-platform`, so both share one version and one set of reviewed scan findings: its "not affected" statements are in both repos' `vex.openvex.json`. To update it, change the image tag in `prod/log-reader-patch.yaml` and in the platform's `observability/log-collector-values.yaml` together.

To check its numbers, see the `calendar-notes-platform` README, Check the web server's numbers.
