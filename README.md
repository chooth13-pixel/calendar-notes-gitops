# calendar-notes-gitops

How the web app runs. It holds the cluster's desired state (GitOps).

## Contents
- [Build-time choices](#build-time-choices)
- [GitOps](#gitops)
  - [Setup](#setup)
  - [Desired state](#desired-state)
  - [Pinning an app version](#pinning-an-app-version)
  - [Pipeline](#pipeline)
  - [Health check](#health-check)
- [Observability](#observability)
  - [Metrics](#metrics)
  - [Logs](#logs)
  - [Image scanner](#image-scanner)
  - [Dashboards](#dashboards)

## Build-time choices
- Where it runs: any machine that can run Docker and kind. Docker needs at least 6 GB of memory.
- Tools: kind v0.33.0, kubectl v1.37.2 (client) and Flux v2.10.1. The pipeline also needs Helm 3.8 or newer, which can fill in charts kept in OCI registries, and [Trivy](https://trivy.dev) for the third-party image scan.
- Cluster: kind, a small Kubernetes cluster that runs in Docker, on Kubernetes 1.37. The local image registry runs as a separate container linked to it. The addresses for the real app, the test stack and the dashboards are set when the cluster is created.
- Registry: a container named `calendar-notes-registry`, at `localhost:5001`. Rebuilding the cluster loses its link to the registry, so repeat the link steps below after every rebuild.
- Addresses: the real app is `localhost:8080`, the test stack is `localhost:8081`, and the dashboards are `localhost:8082`. Set in `cluster/kind-config.yaml`, on the local machine only.
- Sync agent: Flux 2.10.1.
- Pipeline: a plain local script in this repo.
- Metrics: Prometheus, from the official Helm chart 29.49.0 (Prometheus v3.16.0), in the real stack only.
- Image scanner: Trivy Operator v0.36.1, from Aqua Security's Helm chart 0.38.1, in the real stack only.
- Dashboards: Grafana 13.3.2, from the Grafana community's Helm chart 14.6.1, in the real stack only.
- Logs: Loki 3.7.10, from the Grafana community's Helm chart 21.6.0, collected by Fluent Bit 5.2.1 from Fluent Bit's Helm chart 0.58.3, in the real stack only.

## GitOps
How the cluster is set up, what it should run, and how a change gets there: the desired state, the pipeline, promotion and the health check.

### Setup
Run these from the root of this repo. The script tests use bats, kept as git submodules in `scripts/tests/`. Clone with `git clone --recurse-submodules <url>`, or fetch them in an existing copy with `git submodule update --init`.

#### 1. Create the cluster
```sh
kind create cluster --config cluster/kind-config.yaml
```

> **Note:** The addresses can't be changed on a running cluster. To add or change one in `cluster/kind-config.yaml`, delete the cluster and create it again, then repeat every setup step below:
> ```sh
> kind delete cluster --name calendar-notes
> kind create cluster --config cluster/kind-config.yaml
> ```
> This loses everything inside the cluster, such as the collector's numbers. The registry runs outside the cluster, so its images stay.

Reference: https://kind.sigs.k8s.io/docs/user/configuration/

#### 2. Create the image registry
```sh
docker run -d --restart=always -p 127.0.0.1:5001:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=true --name calendar-notes-registry registry:3
```

`REGISTRY_STORAGE_DELETE_ENABLED=true` lets the pipeline's image cleanup remove images. Without it, the registry refuses every delete.

If the registry was created without that setting, recreate it with the setting, keeping its images. Rename the old container, start the new one on the old one's storage (`--volumes-from`), then remove the old container. The storage stays, because the new container uses it:
```sh
docker rename calendar-notes-registry calendar-notes-registry-old
docker stop calendar-notes-registry-old
docker run -d --restart=always -p 127.0.0.1:5001:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=true --volumes-from calendar-notes-registry-old --name calendar-notes-registry registry:3
docker rm calendar-notes-registry-old
```
Then repeat step 3, because the new container is not yet linked to the cluster.

Reference: https://hub.docker.com/_/registry

#### 3. Link the registry to the cluster
Repeat this step after every cluster rebuild.

Connect the registry to the kind network:
```sh
docker network connect kind calendar-notes-registry
```

Create the folder that tells the cluster where the registry is:
```sh
docker exec calendar-notes-control-plane mkdir -p /etc/containerd/certs.d/localhost:5001
```

Add the registry's address to it:
```sh
docker exec calendar-notes-control-plane sh -c 'echo "[host.\"http://calendar-notes-registry:5000\"]" > /etc/containerd/certs.d/localhost:5001/hosts.toml'
```

#### 4. Check the registry
From this machine:
```sh
curl -s http://localhost:5001/v2/
```

From inside the cluster:
```sh
docker exec calendar-notes-control-plane curl -s http://calendar-notes-registry:5000/v2/
```

Both checks should print `{}`, which means the registry is up and reachable.

Reaching the registry is not the same as pulling from it, so also check a real pull. This check needs a web image in the registry, so run it once one has been pushed. Ask the cluster to pull the web image, by the same address the desired state uses. Replace `<version>` with the version pinned in `base/kustomization.yaml`:
```sh
docker exec calendar-notes-control-plane crictl pull localhost:5001/calendar-notes-web:<version>
```

The pull should print `Image is up to date for` followed by an image ID. That means the link from step 3 works and the cluster can pull images.

#### 5. Install the sync agent
Flux is the sync agent. It keeps the cluster matching the desired state. This step only installs it. Step 6 tells it what to follow.

Check that the cluster is ready for Flux:
```sh
flux check --pre
```

Install Flux at the pinned version:
```sh
flux install --version=v2.10.1
```

Check that it runs:
```sh
flux check
```

The last check should end with `✔ all checks passed`.

To upgrade Flux later, replace the flux tool with the new version, then run the install command above again with the new version number. It updates Flux in the cluster in place, and the desired state stays as it is.

Reference: https://fluxcd.io/flux/installation/

#### 6. Point the sync agent at the desired state
Flux follows the signed `promoted` tag in this repo on GitHub. The commit the tag points at is the promoted desired state. The files in `sync/` tell Flux where the tag is and what to apply from it: the web app (`sync/apply.yaml`) and the observability stack (`sync/observability.yaml`), as two items, each with its own status.

`promote.sh` signs the tag, so it needs `gpg.format ssh` and `user.signingkey` set in this repo. Flux refuses a `promoted` tag that is unsigned or signed by a key it does not trust, and keeps running what it last applied.

Create a read-only deploy key, so Flux can read this repo:
```sh
flux create secret git calendar-notes-gitops-deploy-key --namespace=flux-system --url=ssh://git@github.com/<owner>/calendar-notes-gitops --ssh-key-algorithm=ed25519
```

It prints a public key. On GitHub, add it under Settings, then Deploy keys, with write access off.

Tell Flux which signing key to trust. Use the public half of the key that signs tags (see `git config user.signingkey`):
```sh
kubectl -n flux-system create secret generic calendar-notes-gitops-signers --from-file=release-signer.sshpub=<signing-key>.pub
```

Tell Flux to follow it:
```sh
kubectl apply -f sync/
```

Then promote the newest release set, made by the first passing run (see Promotion below):
```sh
./scripts/promote.sh release/<version>
```

Check that Flux has applied it:
```sh
flux get all -A
```

The `gitrepository` line and both `kustomization` lines, `calendar-notes-prod` and `calendar-notes-observability`, should show `True` under `READY`. The web app then answers at `localhost:8080`.

`.sourceignore` keeps what Flux fetches to `base/`, `prod/` and `observability/`.

Reference: https://fluxcd.io/flux/components/source/gitrepositories/

#### 7. Give the pipelines their access
The pipelines get their own login, which can only create and wipe the test stack in the `calendar-notes-test` namespace. It can't change the real stack or create namespaces. `cluster/pipeline-access.yaml` sets up the namespace, the login, what it may do, and its long-lived token. The namespace stays; only the stack inside it is created and wiped.

Apply it once, with your admin login:
```sh
kubectl --context kind-calendar-notes apply -f cluster/pipeline-access.yaml
```

Build the pipelines' key file at `<key-file>`. Keep it outside the repo folders, so it can never be committed. First read the cluster's address and certificate, and the login's token:
```sh
server="$(kubectl config view --raw --minify --context kind-calendar-notes -o jsonpath='{.clusters[0].cluster.server}')"
ca="$(kubectl config view --raw --minify --context kind-calendar-notes -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"
token="$(kubectl --context kind-calendar-notes -n calendar-notes-test get secret pipeline-token -o jsonpath='{.data.token}' | base64 -d)"
```

Then write them into the key file, and make it readable by you only:
```sh
kubectl --kubeconfig <key-file> config set-cluster kind-calendar-notes --server="$server"
kubectl --kubeconfig <key-file> config set clusters.kind-calendar-notes.certificate-authority-data "$ca"
kubectl --kubeconfig <key-file> config set-credentials pipeline --token="$token"
kubectl --kubeconfig <key-file> config set-context kind-calendar-notes --cluster=kind-calendar-notes --user=pipeline --namespace=calendar-notes-test
chmod 600 <key-file>
```

Check what the key file can do:
```sh
kubectl --kubeconfig <key-file> --context kind-calendar-notes auth whoami
kubectl --kubeconfig <key-file> --context kind-calendar-notes -n calendar-notes-test auth can-i create deployments
kubectl --kubeconfig <key-file> --context kind-calendar-notes -n calendar-notes auth can-i patch deployments
kubectl --kubeconfig <key-file> --context kind-calendar-notes auth can-i create namespaces
```

The first line should name `system:serviceaccount:calendar-notes-test:pipeline`. The second should say `yes`, and the last two `no`.

Reference: https://kubernetes.io/docs/reference/access-authn-authz/rbac/

### Desired state
The desired state says what should run in the cluster. It is written with Kustomize, which is built into kubectl.

- `base/`: the shared description of the web app (a Deployment and a Service), and the one exact version of each app.
- `prod/`: the real stack. It builds on `base/` and sets two things: the `calendar-notes` namespace, and node port 30080, which is `localhost:8080`. It also adds the web server's log reader (see Metrics).
- `observability/`: the real stack's observability stack: the metrics collector, the image scanner and the dashboards (see Metrics, Image scanner and Dashboards). It uses the namespace that `prod/` creates, and the sync agent applies it as its own item, so a broken observability stack never makes the web app look failed. The test stack has none.
- `test/`: the throwaway test stack. It builds on `base/` and sets two things: the `calendar-notes-test` namespace, and node port 30081, which is `localhost:8081`. Only the pipelines create it, and it is wiped after each run. The `calendar-notes-test` namespace itself stays, and is set up once in Setup step 7. The sync agent never reads it.
- `sync/`: what tells the sync agent to follow the promoted desired state (see Setup step 6).

Each app's version is pinned in `base/kustomization.yaml`, under `images`, so every stack runs the same one. An app is any image named `localhost:5001/calendar-notes-<app>`, such as `calendar-notes-web`; everything else about it, such as its test branch, test image and release set line, follows from that name. Each is always an exact version, never `latest`, with its registry fingerprint beside it (`digest:`), so every stack runs exactly the build that passed, even on a node that holds an older image under the same version. Only `pin.sh` writes these two lines (see Pinning an app version). Stacks build on `base/`, never on each other.

#### Check the desired state
Print the full desired state, the web app and the observability stack:
```sh
kubectl kustomize prod
kubectl kustomize observability
```

Ask the cluster whether it is valid, without changing anything:
```sh
kubectl apply --dry-run=client -k prod
kubectl apply --dry-run=client -k observability
```

Each line of the output should end with `(dry run)`, with no errors.

#### Check the test stack
Print the test stack, and check that it differs from the real stack only in its namespace and node port. The real stack also creates its `calendar-notes` namespace, while the test namespace is set up once in Setup step 7, so the diff also shows the real stack's Namespace and its log reader. The observability stack is in its own folder, so it is not part of the diff:
```sh
kubectl kustomize test
diff <(kubectl kustomize prod) <(kubectl kustomize test)
```

Reference: https://kubectl.docs.kubernetes.io/references/kustomize/kustomization/

#### Run something in the test stack
`test-stack.sh` runs one command inside a fresh test stack. It uses the pipelines' own login, so name their key file (see Setup step 7) in `PIPELINE_KUBECONFIG`:
```sh
PIPELINE_KUBECONFIG=<key-file> ./scripts/test-stack.sh <command> <arguments>
```

It does four things, in order:
1. Wipes any test stack left over from an earlier run that was stopped.
2. Creates the test stack from `test/`, and waits up to 2 minutes for every Deployment in the `calendar-notes-test` namespace to be up, whichever apps it holds. It then waits up to 30 more seconds for `localhost:8081` to answer, because the address starts reaching the app a few seconds after the cluster reports it up.
3. Runs the command.
4. Wipes the test stack, whether the command passed, failed or was stopped with Ctrl-C. The `calendar-notes-test` namespace stays.

The script ends with the command's own result, or with 3 when the test stack could not be wiped or created. It always uses the `kind-calendar-notes` cluster, so another cluster set as the default is never touched. Without `PIPELINE_KUBECONFIG` it stops, rather than use the default login. The pipelines' login can't reach the real stack.

The key file only covers the script's own steps. The command itself runs with your usual settings, so a kubectl call inside it uses your default login, which may be able to change the real stack.

> **Note: tools not on the PATH.** The script finds kubectl on the PATH. To use a copy kept elsewhere, name it in `KUBECTL`:
> ```sh
> KUBECTL=<tools-dir>/kubectl PIPELINE_KUBECONFIG=<key-file> ./scripts/test-stack.sh <command> <arguments>
> ```

### Pinning an app version
`pin.sh` writes a new version of an app into this repo as a test version. It serves every app: an app's pipeline, such as `calendar-notes-web`'s, calls it after it pushes its image and test image, with the app's name, the version, the image's registry fingerprint and the image lines, so only this repo writes its own desired state. It can also be run by hand, from any folder:
```sh
KUSTOMIZE=<tools-dir>/kustomize ./scripts/pin.sh <app> <version> <fingerprint> "<image lines>"
```

- It needs git and the standalone [Kustomize](https://kubectl.docs.kubernetes.io/references/kustomize/) v5 or later, because `kubectl kustomize` can't edit. `KUSTOMIZE` names a copy that is not on the PATH; a run started by an app's pipeline takes it from this copy's own git config when it is not set, so set it once with `git config pipeline.kustomize <tools-dir>/kustomize`.
- It refuses when this folder has no `main`, has uncommitted changes, or already has the `test/<app>-<version>` branch, when the app's name is not lowercase letters, digits and dashes, and when the fingerprint is not `sha256:` with 64 hex characters.
- It makes `test/<app>-<version>` from `main`, sets the image with `kustomize edit set image localhost:5001/calendar-notes-<app>:<version>@<fingerprint>`, which writes that app's `newTag:` and `digest:` and leaves other apps alone, and commits `Pin <app> version <version>` with the image lines, which image cleanup reads: one for the image and one for the test image, each starting with a label built from the app's name, such as `Web image:` and `Web e2e image:`, followed by either `<fingerprint> (for cleanup purpose)` for a new image or `Existing image reused (no cleanup needed)`. The commit starts the pipeline (see Starting on a test branch).
- If a step fails before the commit, the folder goes back to the branch it was on and the test branch is deleted.

Ask the registry for a version's fingerprint:
```sh
curl -sI -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' 'http://localhost:5001/v2/calendar-notes-<app>/manifests/<version>' | grep -i docker-content-digest
```

### Pipeline
`pipeline.sh` is this repo's pipeline. It starts on its own on a test branch (see Starting on a test branch below), and can also be run by hand, from any folder, with a test branch checked out. The integration run needs the pipelines' key file (see Setup step 7) in `PIPELINE_KUBECONFIG`:
```sh
PIPELINE_KUBECONFIG=<key-file> ./scripts/pipeline.sh
```

> **Note: tools not on the PATH.** The pipeline finds kubectl, docker, helm and trivy on the PATH. To use copies kept elsewhere, name them in `KUBECTL`, `DOCKER`, `HELM` and `TRIVY`:
> ```sh
> KUBECTL=<tools-dir>/kubectl DOCKER=<tools-dir>/docker HELM=<tools-dir>/helm TRIVY=<tools-dir>/trivy PIPELINE_KUBECONFIG=<key-file> ./scripts/pipeline.sh
> ```

Its script conventions are in [SCRIPTS.md](SCRIPTS.md).

Stages run fastest first, and a failing step stops the run with a `FAILED` line naming the stage and step. Today it has six stages:

- **Branch check:** the run claims the lock (see below), and is on a test branch, everything is committed, and `main` has not moved past it. Any other branch, such as `dev`, is refused. Uncommitted or untracked files are refused too, because the stages test the files on disk but the release set is recorded on the commit. If `main` has moved since the branch began, bring the branch up to date with `main` and run again, because the two changes were never tested together.
- **Desired-state check:** every app is pinned with its own full registry fingerprint (a `digest: sha256:<64 hex characters>` line in its entry in `base/kustomization.yaml`), or the run stops and names each app without one; then the real stack's web app (`prod/`), its observability stack (`observability/`) and the test stack (`test/`) all build with Kustomize. `base/` is built as part of the web app and the test stack. It needs no cluster.
- **Third-party image scan:** every image the real stack names, other than the app images, is scanned with Trivy for known security problems, including the images inside the Prometheus chart. See Third-party image scan below. It needs Helm, Trivy and the internet.
- **Integration run:** every pinned app's end-to-end tests run, one app at a time, each in a fresh test stack through `test-stack.sh`, which always wipes it. They come from the app's test image, `localhost:5001/calendar-notes-<app>-e2e`, at the same version as the app's `newTag`, so the tests always match the app. Docker starts it on this machine, on the cluster's Docker network (`kind`), and passes it the test stack's address there (`http://calendar-notes-control-plane:30081`), because `localhost` inside a container is the container itself. Each test gets a fresh browser profile, so browser storage starts empty. It needs Docker. The first app whose tests fail stops the run.
- **Release set:** a release set records this repo's next version with each app's version, and `main` moves forward to the commit. The folder then switches to `main`, which holds the same commit, so no file changes, and the test branch is deleted. A failed run never gets here, so it makes no version or release set, leaves `main` alone and keeps its test branch. A re-run of a commit that already has a release set makes no new one.
- **Image cleanup:** removes the image and test image of each app version whose tests failed in this run from the local registry, unless a release set names it. Then it frees their disk space with the registry's garbage collect. See Image cleanup below. It needs curl and Docker only when it removes an image.

Runs go one at a time. A run takes a lock folder in the system's temp folder as its first step, and a run that finds another one going fails at once and changes nothing. A lock left by a run that is no longer running, such as after a crash, is cleared by the next run. The lock is removed when the run ends: pass, fail or Ctrl-C. A run that held the lock always runs image cleanup first, even when an earlier stage failed or it was stopped.

A passing run ends with `Pipeline passed`. A run that failed or was stopped ends with `Pipeline failed or was stopped`, printed after image cleanup, so image cleanup's own `PASSED: Image cleanup` line just above it is only that stage's result.

A run's output shows only in the terminal that started it, and is not kept once that terminal is closed. The `calendar-notes-web` pipeline works the same way; see that repo's README.

#### Script tests
`./scripts/script-tests.sh` tests `pipeline.sh`, `promote.sh` and `pin.sh` themselves, with no cluster, Docker, registry or GitHub. It shows each test file's passed and failed counts, followed by only its failed tests, with why they failed, and last the total. `./scripts/script-tests.sh --formatter tap` lists every test. Without the bats submodules, it skips them with a warning and passes. The pipeline does not run them, so run them by hand after changing a script. The tests follow [TESTS.md](TESTS.md).

- **Behavioral tests** (`scripts/tests/pipeline-run.bats`, `scripts/tests/promote-run.bats` and `scripts/tests/pin-run.bats`) run each whole script in a throwaway gitops repo. Mock tools in `scripts/tests/fakes/` take the place of `kubectl`, `flux`, `docker`, `curl`, `kustomize`, `helm` and `trivy`: they record each call and pass. The mock `docker` plays a test image, whose tests pass or fail as each test sets. The mock `helm` fills in each chart with one third-party image, so the image scan has one to scan, the mock `kubectl` builds the real stack as one HelmRelease, to match the one chart the throwaway repo holds, and the mock `trivy` finds nothing. The real `test-stack.sh` runs too. The pipeline tests check the happy path of a run on a test branch: the release set names the web version, `main` moves forward to the tested commit, the test branch is deleted, the test stack waits for every Deployment, and the web test image runs against the test stack; and that image cleanup removes the image and new e2e image of a web version whose end-to-end tests failed, and removes nothing when the tests pass. The pin tests check the test branch, the commit and the kustomize call, and that a refused or failed pin leaves nothing behind. The promotion tests give the throwaway gitops repo a bare repo as its `origin`, standing in for GitHub, and a throwaway signing key. They check that the `promoted` tag on `origin` is a signed tag on the release set's commit, that the local `promoted` tag moves to it, and that the sync agent fetches the git source; and that a rejected release set is refused, with nothing pushed.

The mocks come first on each test's own `PATH` only, so a test never reaches the real tools or cluster. Bats, `bats-support` and `bats-assert` are pinned git submodules in `scripts/tests/bats/` and `scripts/tests/test_helper/`. To move to a newer bats, check out its new tag in the submodule and commit the change.

#### Bats submodules installation
The submodules were added once, with these commands from the repo root. A fresh clone doesn't need them: `git clone --recurse-submodules` or `git submodule update --init` fetches them.
```sh
git submodule add https://github.com/bats-core/bats-core.git scripts/tests/bats
git submodule add https://github.com/bats-core/bats-support.git scripts/tests/test_helper/bats-support
git submodule add https://github.com/bats-core/bats-assert.git scripts/tests/test_helper/bats-assert
```
Each one is then pinned to a release tag, by checking out the tag in the submodule and committing the change.

#### Third-party image scan
Each app's image and test image are scanned in the app's own pipeline, so this stage scans the other images a release set can bring into the real stack. It lists them from two places:

- The real stack's own files in `prod/` and `observability/`, built with Kustomize, such as the log reader in `prod/log-reader-patch.yaml`.
- Every chart in `observability/`, filled in by Helm with the same settings file the sync agent gives it. Only the parts the settings switch on are listed. Each chart has three files: `<name>-chart.yaml`, where the sync agent finds it, `<name>.yaml`, its HelmRelease, and `<name>-values.yaml`, its settings. An OCI source, such as `observability/metrics-chart.yaml`, names the chart and its version itself; a Helm repository, such as `observability/scanner-chart.yaml`, holds many charts, so the HelmRelease names the chart and its pinned version.

The stage first checks that the observability stack holds as many HelmReleases as `observability/` has `<name>-chart.yaml` files, and fails if not, so a chart added without its three files can't skip the scan. An image added to the real stack's files or to a chart later is picked up on its own. The sync agent's own images and the cluster's system images are installed outside the desired state, so they are not scanned here; the image scanner in the cluster covers them (see Image scanner).

Each image is scanned twice. The first pass shows unknown, low and medium findings, and never stops the run. The second stops the run on high and critical findings, whether or not a fix exists, after every image has been scanned, so one run shows all of them. An image that can't be fetched or scanned stops the run too. The first scan downloads Trivy's list of known problems, so it takes longer.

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

Before an allow list entry ends, check whether a newer image or chart version has the fix. If one does, update to it and remove the entry. If not, review the finding again and move its date.

References: https://trivy.dev/latest/docs/supply-chain/vex/file/ and https://trivy.dev/latest/docs/configuration/filtering/
Reference: https://trivy.dev/latest/docs/configuration/filtering/

#### Starting on a test branch
Git hooks in `.githooks/` start the pipeline on their own whenever a test branch changes: a commit, a merge (fast-forward or not) or a rebase. The command waits for the run and shows its output. A change on any other branch starts nothing. A commit on `main`, including a merge commit, is refused, because `main` only moves when a run passes. Switch the hooks on once in each copy of the repo:
```sh
git config core.hooksPath .githooks
```

The hooks are plain `sh` scripts, so they work wherever git does. To check that they are on, `git config --get core.hooksPath` should print `.githooks`.

A run started by a hook takes `PIPELINE_KUBECONFIG`, `KUBECTL` and `HELM` from this copy's own git config when they are not already set, so it works whichever terminal or app makes the commit. Set them once. They stay in `.git/config`, which is never committed:
```sh
git config pipeline.kubeconfig <key-file>
```

> **Note: tools not on the PATH.** A run finds kubectl and helm on the PATH. To use copies kept elsewhere, set them once in git config too:
> ```sh
> git config pipeline.kubectl <tools-dir>/kubectl
> git config pipeline.helm <tools-dir>/helm
> ```

A fast-forward of `main`, such as `git merge <branch>` on `main` when `main` is only behind, makes no commit, so it is not refused. Only the pipeline should move `main`.

#### Test branches
Every change reaches `main` through a test branch, named `test/<name>`:

- **Test version:** each app's pipeline, such as `calendar-notes-web`'s, makes a `test/<app>-<version>` branch for each new version through `pin.sh`, in this repo's folder, and its commit starts a run. `pin.sh` refuses one while this folder has uncommitted changes.
- **Config change:** when the work is ready, make a `test/config-<name>` branch from it. Each commit on it starts a run.

`main` only moves when a run on a test branch passes, and only forward. So every commit on `main` has passed, and `main` matches the newest release set. A change is tested with the versions on `main`.

#### Versions and release sets
- **Version:** `VERSION` holds the major and minor number, such as `0.1`, which is changed by hand. Each passing run gets the next patch number, one higher than the newest release set. A version is never reused.
- **Release set:** an annotated tag, `release/<major>.<minor>.<patch>`, on the commit that passed. Its name carries this repo's version, and its message names the `calendar-notes-gitops` version and each app's version that passed together, one `calendar-notes-<name>: <version>` line each. Older sets have the same lines, so every set reads the same way. It is the only record of the version.

To list the release sets, newest first, with what each one holds:
```sh
git tag --list 'release/*' --sort=-version:refname -n5
```

#### Promotion
`promote.sh` makes a release set the new desired state, so it becomes what runs in the real stack. It is the only way to change the real stack, and it starts no pipeline run. Run it from `main`, so the newest copy of the script, with all its checks, does the promotion. Name the release set to promote, whether the newest one or an earlier one for a rollback. The folder stays where it is:
```sh
./scripts/promote.sh release/<version>
```

The newest release set is the first one this lists (see Versions and release sets above):
```sh
git tag --list 'release/*' --sort=-version:refname
```

To go back to an earlier release set, see Rollback below.

> **Note: tools not on the PATH.** The script finds flux and kubectl on the PATH. To use copies kept elsewhere, name them in `FLUX` and `KUBECTL`:
> ```sh
> FLUX=<tools-dir>/flux KUBECTL=<tools-dir>/kubectl ./scripts/promote.sh release/<version>
> ```

The script uses the admin login to the real cluster, the `kind-calendar-notes` context. Its steps, in order:

- **Release set:** the named release set is a `release/*` tag from `0.2` on. Anything else, such as a typo, a branch name or no name at all, is refused. Older release sets are retired, because their web images are gone from the registry. A release set marked rejected is refused, and its reason is shown (see Reject a release set below).
- **What's live:** the commit the real stack last applied, read from the cluster and named by its release set. The local `promoted` git tag should be on the same commit. If it isn't, a warning says so.
- **Confirm:** shows the release set running now and the one to promote, with their versions, and asks y/N. Anything else stops the promotion with nothing changed.
- **Sign and push:** needs a signing key (`gpg.format ssh` and `user.signingkey` set in this repo). The local `promoted` git tag moves to the release set as a signed tag, and only that tag is pushed to GitHub, which also uploads its commit if GitHub does not have it. The `release/*` and `rejected/*` tags stay local. Uncommitted changes in this folder never get in. `.sourceignore` keeps what Flux fetches to `base/`, `prod/` and `observability/`. If the push fails, the local tag has already moved, and the script says to push it by hand with `git push -f origin refs/tags/promoted`.
- **Sync:** Flux fetches the `promoted` tag and applies its commit now, and the script waits up to 3 minutes until Flux has applied it and the web app is up.

A passing promotion ends with `Promotion passed`.

Only `promote.sh` should move `promoted`. A `promoted` tag pushed another way must still be signed with a trusted key, or Flux refuses it and keeps running what it last applied.

To see what is live:
```sh
git tag --points-at promoted
```

#### Rollback
A rollback promotes an earlier release set again, and the sync agent applies it. Roll back when the health check fails after a promotion (see Health check below), or when the live version misbehaves. It starts no pipeline run, because the release set was already tested, and the app keeps the same address.

1. Find the release set to go back to: the newest one below the live set in the list of release sets that isn't rejected. Release sets below `0.2` are retired, and rejected ones are skipped; `promote.sh` refuses both.
   ```sh
   git tag --points-at promoted
   git tag --list 'release/*' --sort=-version:refname
   git tag --list 'rejected/*' -n1
   ```
2. Promote it by name, from `main`:
   ```sh
   ./scripts/promote.sh release/<version>
   ```
3. Check the cluster's status again (see Check the cluster's status below).
4. Judge the release set you rolled back from. If its web version was at fault, reject it (see Reject a release set below). If its config was at fault, leave it unmarked, so a config fix is tested with that web version, which `main` still holds.

#### Reject a release set
Reject a release set after a rollback, when its web version was at fault. A rejected release set stays in the list of release sets as a record, but `promote.sh` refuses it, so it is never chosen for a rollback. The mark is a second annotated tag, `rejected/<version>`, on the same commit as `release/<version>`, with the reason as its message:
```sh
git tag -a rejected/<version> -m "<reason>" 'release/<version>^{}'
```

Then set the web version on `main` back by hand to a good one, through a config change on a test branch, so later changes aren't tested with the faulty one. `pin.sh` does this, with the app's name and the good version and its fingerprint as named in that version's own release set (see Pinning an app version). Until then, every run tests with the faulty web version.

To list the rejected release sets with their reasons:
```sh
git tag --list 'rejected/*' -n1
```

To undo a mark made by mistake:
```sh
git tag -d rejected/<version>
```

#### Image cleanup
Image cleanup only touches the app images, `calendar-notes-<app>`, and their test images, `calendar-notes-<app>-e2e`. Anything else in the registry is never removed. A test image stays as long as its app image does. Every version a release set names is always kept, because a rollback may pick any release set.

It removes only the app versions this run tested, and only when their tests failed. Every other version stays, including older versions that never got a release set. A passing run, a test stack that could not be made, a refused run or a stopped run removes nothing.

Two versions can share one image: Docker's build cache gives a commit that leaves a built image unchanged the same image as an earlier version, and removing an image removes every version on it. This goes for test images too, such as when only the app changed. So each app's pipeline asks the registry before each push, and records in each test version's "Pin <app> version <version>" commit whether its image and test image are new (see the `calendar-notes-web` README, Test version). Image cleanup removes the failed image by the fingerprint (digest) on the `<App> image:` line of that commit, such as `Web image:`, and its test image by the one on the `<App> e2e image:` line. An image whose line says `Existing image reused (no cleanup needed)`, or that has no such line, such as a test version from before this wording, stays. When the removal fails, the stage fails and the disk space is not freed. A failed cleanup does not undo a release set already recorded. An image that a failed cleanup could not remove stays, and is not tried again by a later run.

Garbage collect removes only the layers that no image points to. It runs while no other `calendar-notes-gitops` run can start, but a `calendar-notes-web` push at the same moment could lose layers. If a pushed image then fails to pull, build a new version.

### Health check
After each sync, a health check confirms the web app is up. It has two parts:

- `base/deployment.yaml` has a readiness probe. Every 10 seconds, the cluster asks the web app for its front page. The app counts as up only while it answers. Three missed answers in a row mark it as down.
- `sync/apply.yaml` and `sync/observability.yaml` both have `wait: true`. After each sync, Flux waits up to 2 minutes for the web app, and separately for the metrics collector and the image scanner, to be up, and reports each result as its own status. A broken observability stack never makes the web app's item fail.

The check only reports. Nothing restarts or rolls back the app automatically.

#### Check the cluster's status
```sh
flux get kustomizations -A
```

`True` under `READY` means the last sync was applied and the web app is up. `False` means the check failed, and the `MESSAGE` column says why.

Flux runs the check again at each sync, which is every 10 minutes or whenever the promoted tag moves. To run it now:
```sh
flux reconcile kustomization calendar-notes-prod --with-source
flux reconcile kustomization calendar-notes-observability --with-source
```

See whether the app is up right now:
```sh
kubectl -n calendar-notes get pods
```

`1/1` under `READY` means the app answers. `0/1` means it doesn't.

Reference: https://fluxcd.io/flux/components/kustomize/kustomizations/#health-checks

## Observability
What runs beside the web app to watch it, in the real stack only: the metrics collector, the log store with its collector, the image scanner and the dashboards. They live in `observability/`, which the sync agent applies as its own item. The web app itself runs in the browser and sends nothing out, so what happens after the page loads shows only in the browser's own developer tools.

### Metrics
The metrics collector is Prometheus. It gathers numbers over time from the cluster, the sync agent and the web server. It runs in the real stack only, so the test stack stays small and fast.

- `observability/metrics-chart.yaml` tells the sync agent where the official Prometheus Helm chart is, pinned to one exact chart version. The chart version also pins the images it runs.
- `observability/metrics.yaml` installs the chart, with the settings in `observability/metrics-values.yaml`. Kustomize turns that file into a ConfigMap whose name carries a hash of the file, and `observability/kustomizeconfig.yaml` writes that name into the HelmRelease, so a settings change reaches the chart at once. The pipeline gives the same file to Helm for the third-party image scan. Only the Prometheus server and kube-state-metrics run: the chart's alert, push gateway and node collectors are switched off. The server's memory is capped at 512 MiB, and it keeps 3 days of numbers, at most 1.5 GB, on a 2 GiB disk in the cluster. Rebuilding the cluster loses them.
- The cluster's basic health is memory use and restarts. Memory use comes from the chart's default scrape jobs, which read it from the cluster. Restart counts come from kube-state-metrics, which turns each pod's state in all namespaces into numbers. Its memory is capped at 64 MiB.
- The sync agent's numbers are sync results and how long syncs take. Flux's own pods report how long each sync takes, and the chart's default scrape jobs read them. kube-state-metrics turns each Flux item into one `gotk_resource_info` number, with its ready state and revision, following Flux's monitoring guide. It covers three of the item types this repo uses: Kustomization, HelmRelease and OCIRepository. The image scanner's HelmRepository is not covered.
- The web server's numbers are requests, errors and response times. nginx sends one structured event per request, a JSON object, over syslog to a log reader, [Fluent Bit](https://fluentbit.io), which runs as a second container in the web pod, in the real stack only. `prod/log-reader.yaml` holds its settings, and `prod/log-reader-patch.yaml` adds it to the pod, pinned to one exact version, with its memory capped at 64 MiB. It removes the syslog header, reads the event's fields with a JSON parser, and turns them into numbers with its `log_to_metrics` filter. It serves the numbers on port 4040, which the web service does not open. Its field names must match the `event` format in the web repo's `nginx.conf`. The log store gets the same events from the web server's console output, through the log collector (see Logs). The patch also gives the web pod the `prometheus.io/scrape` and `prometheus.io/port` annotations, so the chart's default `kubernetes-pods` scrape job collects these numbers.
- It has no address outside the cluster.

It is delivered like the web app: committed on a test branch, recorded in a release set, and promoted. The pipeline only checks that `observability/` builds, so a mistake in its settings shows up after promotion, not in the test stack. It shows in the `calendar-notes-observability` item's status, while the web app's item stays ready, and is fixed with a new change, not a rollback.

To update it, change `ref.tag` in `observability/metrics-chart.yaml` to a newer chart version.

#### Check the metrics collector
See whether the sync agent installed it:
```sh
flux get helmreleases -n calendar-notes
```

`True` under `READY` means it is installed and running.

Open it by hand. This links `localhost:9090` to it until you stop the command:
```sh
kubectl -n calendar-notes port-forward svc/prometheus-server 9090:80
```

Then open `localhost:9090` and go to Status, then Target health. The `prometheus` target should show `UP`.

Reference: https://fluxcd.io/flux/components/helm/helmreleases/

#### Check the cluster's health
With the collector open as above, go to Query and run these.

Memory use of each pod in `calendar-notes`, in bytes:
```
sum by (pod) (container_memory_working_set_bytes{namespace="calendar-notes", container!=""})
```

Restarts of each container in `calendar-notes`:
```
kube_pod_container_status_restarts_total{namespace="calendar-notes"}
```

Why each container last stopped, such as `OOMKilled` (it ran out of memory) or `Error`:
```
kube_pod_container_status_last_terminated_reason{namespace="calendar-notes"} == 1
```

A restart count belongs to one pod. A new release starts new pods, whose counts start at zero, so it does not raise the count.

To see a restart counted, stop the web app inside its pod. Kubernetes starts it again in the same pod, and its count goes up by one within a minute:
```sh
kubectl -n calendar-notes exec deploy/calendar-notes-web -c web -- kill 1
```

Deleting the pod does not count as a restart, because it is replaced by a new pod.

Reference: https://github.com/kubernetes/kube-state-metrics/blob/main/docs/metrics/workload/pod-metrics.md

#### Check the sync agent
With the collector open as above, go to Query and run these.

The state of each Flux item. `ready` is `True` when its last sync worked, `False` when it failed and `Unknown` while it runs. `revision` is what it last applied:
```
gotk_resource_info
```

How long syncs take, in seconds, on average over the last 10 minutes, for each item:
```
sum by (kind, name) (rate(gotk_reconcile_duration_seconds_sum[10m])) / sum by (kind, name) (rate(gotk_reconcile_duration_seconds_count[10m]))
```

After a promotion, the `calendar-notes-prod` and `calendar-notes-observability` Kustomizations' `revision` changes to the new commit, and their `ready` stays `True`.

To see a failed sync, add a throwaway Kustomization that reads a folder missing from the promoted desired state. The real stack keeps syncing:
```sh
kubectl -n flux-system apply -f - <<'EOF'
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata:
  name: failure-check
spec:
  interval: 1m
  prune: false
  path: ./missing
  sourceRef:
    kind: GitRepository
    name: calendar-notes-gitops
EOF
```

Within two minutes, `gotk_resource_info{name="failure-check"}` shows `ready="False"`. Then delete it:
```sh
kubectl -n flux-system delete kustomization failure-check
```

Reference: https://fluxcd.io/flux/monitoring/metrics/

#### Check the web server's numbers
Link `localhost:4040` to the log reader until you stop the command:
```sh
kubectl -n calendar-notes port-forward deploy/calendar-notes-web 4040:4040
```

Then open `localhost:4040/metrics`. It shows:

- `nginx_http_requests_total`: requests, counted by method and status code. Errors are the `4xx` and `5xx` counts.
- `nginx_http_response_time_seconds`: response times, grouped into time ranges.

A line that is not a valid event is dropped, so if requests stop showing up while the app is in use, the formats in `nginx.conf` and `prod/log-reader.yaml` no longer match. The numbers appear only after the first request since the log reader started.

The health check's requests are left out by nginx, so with no visitors the counts stay still.

`localhost:8080/metrics` shows the app's own page, not these numbers: the web service only opens port 80.

With the collector open as in "Check the metrics collector", go to Status, then Target health. Under `kubernetes-pods`, the web pod's port 4040 should show `UP`. Then go to Query and run these.

Requests per second over the last 5 minutes, for each status code:
```
sum by (status) (rate(nginx_http_requests_total[5m]))
```

Errors, the `4xx` and `5xx` requests, as a share of all requests over the last 5 minutes:
```
sum(rate(nginx_http_requests_total{status=~"4..|5.."}[5m])) / sum(rate(nginx_http_requests_total[5m]))
```

Response time in seconds that 95% of requests stay under, over the last 5 minutes:
```
histogram_quantile(0.95, sum by (le) (rate(nginx_http_response_time_seconds_bucket[5m])))
```

A made-up page address gets the app, not an error, so a page reload always works. To see an error counted, ask for a missing built file, which gets a `404`:
```sh
curl -s -o /dev/null -w '%{http_code}\n' localhost:8080/assets/missing.js
```

Within a minute, `nginx_http_requests_total{status="404"}` goes up by one.

Reference: https://docs.fluentbit.io/manual/data-pipeline/filters/log_to_metrics

### Logs
The log store is [Loki](https://grafana.com/oss/loki/), and the log collector is [Fluent Bit](https://fluentbit.io). One collector runs on each node, reads what every container in the cluster writes, and sends it to the log store: the web server, the observability stack, the sync agent and the cluster's own parts. The pipelines' output is not sent there; it stays with each run. They run in the real stack only.

- `observability/logs-chart.yaml` tells the sync agent where the Grafana community's Helm repository is, and `observability/logs.yaml` installs the `loki` chart from it, pinned to one exact chart version, which also pins its image. `observability/logs-values.yaml` holds its settings, read the same way as the metrics collector's.
- Loki runs as one process (monolithic mode), with its data on a 2 GiB disk in the cluster. Rebuilding the cluster loses the entries.
- Log rotation: entries older than 3 days are removed, the same window as the collector's numbers. Loki has no size limit of its own, so the 2 GiB disk is the cap; at this setup's log volume, 3 days stay well under it. If the disk ever fills, Loki stops taking new entries until old ones are removed.
- Its memory is capped at 1 GiB, with Go's own limit (`GOMEMLIMIT`) a little under it.
- Left out to save memory and images: the gateway, the caches, the canary, the chart's test pod and the rules sidecar. Grafana talks to Loki directly.
- `observability/log-collector-chart.yaml` tells the sync agent where Fluent Bit's Helm repository is, and `observability/log-collector.yaml` installs the `fluent-bit` chart from it. `observability/log-collector-values.yaml` holds its settings. It uses the same Fluent Bit image as the web server's log reader, so both share one version and one set of reviewed scan findings. Its memory is capped at 128 MiB.
- Each entry is labelled with where it came from: `namespace`, `pod` and `container`. The line itself keeps the format its program wrote, such as JSON from the sync agent or `key=value` pairs from Grafana and Prometheus; Loki reads either when searching.
- Grafana's Loki plugin is switched on, so its known finding is on the pipeline's allow list (`.trivyignore.yaml`), not a "not affected" statement.

To update the log store, change `version` in `observability/logs.yaml`. To update the collector, change `version` in `observability/log-collector.yaml` and the image `tag` in `observability/log-collector-values.yaml`, keeping it the same as `prod/log-reader-patch.yaml`.

#### Check the logs
See whether the sync agent installed them:
```sh
flux get helmreleases -n calendar-notes
```

`True` under `READY` for `loki` and `fluent-bit` means both are installed and running.

Searching is for the admin: viewers see logs on dashboard views. Sign in as `admin` (see Check the dashboards), go to Explore, and pick `Loki` as the data source. Then search, for example:

```
{namespace="calendar-notes", container="web"}
```

shows the web server's lines, and

```
{namespace="flux-system"}
```

shows only the sync agent's. Each line shows its `namespace`, `pod` and `container` labels.

The web server writes each request as a JSON event, so its fields can be searched. For example,

```
{namespace="calendar-notes", container="web"} | json | status="404"
```

shows only the requests that got a 404. The other fields are `time`, `method`, `path`, `bytes` and `request_time`.

Reference: https://grafana.com/docs/loki/latest/operations/storage/retention/

### Image scanner
The image scanner is [Trivy Operator](https://aquasecurity.github.io/trivy-operator/). It keeps checking every image running in the cluster for known security problems: the app's, the metrics stack's, its own, the sync agent's and the cluster's system parts. It catches problems found after an image passed the pipeline's scan, without waiting for a new run. Its findings stop nothing: they are read by hand. It runs in the real stack only.

- `observability/scanner-chart.yaml` tells the sync agent where Aqua Security's Helm repository is, and `observability/scanner.yaml` installs the `trivy-operator` chart from it, pinned to one exact chart version, which also pins its images. The chart's own item types, such as VulnerabilityReport, are created with it.
- `observability/scanner-values.yaml` holds its settings, read the same way as the metrics collector's. Only image scanning is on: its settings, access rules, secrets and compliance checks are switched off to save memory.
- Each scan job starts on the node from the image it scans and reads its root folder (Trivy's `rootfs` mode), so no image is fetched from a registry. The web image's `localhost:5001` address only works for the node, not from inside a pod. `rootfs` mode reads compiled programs and system packages, as the pipeline's image scan does; `filesystem` mode is for source folders and skips compiled programs, so it would miss every Go library finding. Both need Trivy to run as root in the scan jobs.
- One scan job runs at a time. A shared Trivy server keeps the list of known problems on a 2 GiB disk in the cluster, so the jobs don't each download it. Each image is scanned again after 24 hours.
- Memory caps: 256 MiB for the scanner, 500 MB for each scan job and 1 GiB for the shared server.
- The chart pins Trivy 0.76.1, and `observability/scanner-values.yaml` raises it to 0.76.2, a patch release with updated libraries. When the chart version is raised, check whether the chart's own Trivy is newer, and drop the override if so.
- It reports each image's findings as a VulnerabilityReport, and serves the counts per image as numbers on port 8080. Its pod has the `prometheus.io/scrape` and `prometheus.io/port` annotations, so the collector's default `kubernetes-pods` scrape job gathers them.
- It shows every finding, including those on the pipeline's allow list and in its VEX file, because those only decide what stops a pipeline run.
- Some ratings show as UNKNOWN in its reports although Trivy rates them, for example HIGH. Trivy Operator v0.32.0 and newer rebuild each rating from the source Trivy names for it, and when Trivy takes a rating from another vendor it names no source, so the rating is lost (upstream issues https://github.com/aquasecurity/trivy-operator/issues/3022 and https://github.com/aquasecurity/trivy-operator/issues/3147). This hits most Go library and Alpine package findings. The findings themselves, with their IDs and versions, are all there. Read UNKNOWN as "check its rating with the pipeline's scan or `trivy image`" until a fixed release is out.

To update it, change `version` in `observability/scanner.yaml` to a newer chart version.

#### Check the image scanner
See whether the sync agent installed it:
```sh
flux get helmreleases -n calendar-notes
```

`True` under `READY` for `trivy-operator` means it is installed and running.

List the findings report of every running image. The first round of scans takes a few minutes, one image at a time:
```sh
kubectl get vulnerabilityreports --all-namespaces --output wide
```

Each row is one container's image, with its counts of critical, high, medium and low findings. The sync agent's images are in `flux-system`, and the cluster's own parts are in `kube-system` and `local-path-storage`.

With the collector open as in "Check the metrics collector", go to Query and run this. It shows the findings per image and severity:
```
sum by (namespace, image_repository, image_tag, severity) (trivy_image_vulnerabilities)
```

Reference: https://aquasecurity.github.io/trivy-operator/latest/

### Dashboards
The dashboards are [Grafana](https://grafana.com/oss/grafana/). They show the metrics collector's numbers at `localhost:8082`, which only the local machine can reach. They run in the real stack only.

- `observability/dashboards-chart.yaml` tells the sync agent where the Grafana community's Helm repository is, and `observability/dashboards.yaml` installs the `grafana` chart from it, pinned to one exact chart version, which also pins its image.
- `observability/dashboards-values.yaml` holds its settings, read the same way as the metrics collector's. The pipeline gives the same file to Helm for the third-party image scan.
- No login: visitors see the dashboards as viewers (Grafana's Viewer role), who can't change anything. `auth.anonymous.org_role` sets that role.
- Its data sources are the metrics collector and the log store, read through the `prometheus-server` and `loki` services inside the cluster. It is set in the settings file, not in the browser. Each has a fixed uid, `prometheus` and `loki`, which the views use.
- Four views, in the Calendar Notes folder, each one JSON file in `observability/dashboards/`:
  - Web server: requests per second by status, the share of errors (`4xx` and `5xx`), response time (typical and slowest 5%), and its recent request events from the log store. The boxes at the top narrow the events by method, path or status, each a regular expression, or by any text in the event.
  - Sync agent: each item's ready state, last applied revision and sync time, in one row for the web app (`calendar-notes-prod`) and one for the observability stack (`calendar-notes-observability` and the charts it installs).
  - Cluster: memory use and restarts of each pod, and why each container last stopped, for the namespaces picked at the top.
  - Image findings: the image scanner's findings for each running image, counted by severity.
- Kustomize turns the view files into the `grafana-dashboards` ConfigMap, and `dashboardsConfigMaps` in the settings mounts it as a folder that Grafana reads at start-up and checks again every 30 seconds. Its name has no hash, because the settings file names it, so a changed view updates it in place. The views can't be changed in the browser.
- To add a view, add its JSON file to `observability/dashboards/` and to the `grafana-dashboards` list in `observability/kustomization.yaml`. Give it a fixed `uid`, and name its data source by uid. A view can be built in the browser as the admin, then saved with Export, Export as JSON, but the copy in the browser is lost on restart.
- No disk: everything Grafana shows comes from the repo's files, so a restart brings it all back. Changes made in the browser are lost on restart. Grafana keeps no numbers itself; they stay with the collector.
- Grafana's bundled data source plugins that aren't used here (PostgreSQL, Pyroscope, Jaeger, MSSQL, MySQL, OpenTSDB and Tempo) are never loaded (`disable_plugins`). Their known findings are "not affected" statements in `vex.openvex.json`. To use one, remove it from `disable_plugins` and remove its statements, so the pipeline's scan checks it again.
- It doesn't check for updates or send usage reports, because the stack works offline.
- Its memory is capped at 512 MiB, Grafana's own minimum. With less, it starts too slowly to pass its liveness check, and the cluster keeps restarting it.

To update it, change `version` in `observability/dashboards.yaml` to a newer chart version.

#### Check the dashboards
See whether the sync agent installed it:
```sh
flux get helmreleases -n calendar-notes
```

`True` under `READY` for `grafana` means it is installed and running.

Open `localhost:8082` in a browser. The home page opens with no login.

Viewers can't see the data source settings, so check the link to the collector as the admin. The chart makes a random admin password and keeps it in the `grafana` secret:
```sh
kubectl -n calendar-notes get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d
```

Sign in as `admin` with it, go to Connections, Data sources, open `Prometheus`, and select Test. A success message means the dashboards can read the collector's numbers.

Still signed in, go to Connections, Add new connection, and search for MySQL or Tempo. None of the seven disabled plugins should be offered.

Go to Dashboards, then the Calendar Notes folder. It holds the four views: Web server, Sync agent, Cluster and Image findings. To see that they come back by themselves, restart Grafana, wait until its pod is ready, and open them again:
```sh
kubectl -n calendar-notes rollout restart deployment grafana
kubectl -n calendar-notes rollout status deployment grafana
```

Reference: https://grafana.com/docs/grafana/latest/setup-grafana/configure-access/configure-authentication/grafana/#anonymous-authentication
