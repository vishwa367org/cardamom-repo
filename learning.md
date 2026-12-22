# Lessons from the Cardamom and RegalCinema Dev rollout

This retrospective records what failed during the first Azure Dev rollout, how we identified the cause, what we changed, and what verified the fix. It covers the infrastructure repository and the [RegalCinema application repository](https://github.com/vishwa367/regalcinema-frontend/tree/develop). See the [README](README.md) for the execution flow and the [implementation guide](implementation.md) to build the project from scratch.

## Outcome

Cardamom provisioned the Dev VM and container registry using Terraform and Azure Blob state. RegalCinema built and scanned the frontend, pushed it to ACR, and deployed an immutable image digest. The rollback test restored a previously healthy digest, skipped rebuilding the image, and left the public homepage returning HTTP 200. Backend login, bookings, and payments were outside the frontend smoke test.

| Where the failure appeared | Root cause | What verified the fix |
| --- | --- | --- |
| Terraform backend initialization | The Azure federated credential used a legacy GitHub subject, while Actions issued an immutable subject | The rerun authenticated, imported one resource group, and created nine resources |
| Container smoke test | The first HTTP request hit nginx while it was starting and got a TCP reset | The build and smoke test passed with bounded retries |
| Dev container vulnerability scan | The base image contained Alpine packages with fixed versions available | The patched image passed the same high/critical gate in CI and CD |
| Azure VM deployment | Cloud-init could not fetch Ubuntu packages over HTTP, so Docker was absent | HTTPS package installation brought Docker up and a later workflow deployed by digest |
| Manual rollback control | The workflow lived on `develop`, so GitHub did not offer a normal manual run button | A run-specific retry restored the prior digest without building or pushing a new image |

## 1. Azure OIDC trust failed before Terraform could read state

**Symptom.** `terraform init` failed while listing state blobs. Azure returned `401 invalid_client` with `AADSTS700213`, saying that no federated identity record matched the presented assertion. Terraform had not reached plan or apply. [Terraform Dev run](https://github.com/vishwa367org/cardamom-repo/actions/runs/51135399422)

**Cause.** The Azure credential matched `repo:OWNER/REPO:environment:dev`. GitHub issued `repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:dev`. The issuer and audience were already correct. The owner and repository IDs in the subject changed the string Azure had to match.

**Fix.** We read the presented subject from the failure log and verified the GitHub owner and repository IDs. We updated the federated credential for each identity to that repository's exact immutable `dev` subject. We kept separate Azure identities for Cardamom and RegalCinema, then reran the infrastructure job. Terraform authenticated, imported the pre-created Dev resource group, and added nine resources.

**Learning.** Diagnose `AADSTS700213` at the trust boundary before changing Blob Storage permissions or Terraform. Compare issuer, audience, and subject character for character, including the environment suffix. If Entra accepts the token and storage then returns `403`, inspect container-scoped data-plane access such as `Storage Blob Data Contributor`. A Terraform syntax check with `init -backend=false` can pass while live federation or backend access still fails. [GitHub OpenID Connect reference](https://docs.github.com/en/actions/reference/security/oidc) · [AzureRM backend authentication](https://developer.hashicorp.com/terraform/language/backend/azurerm)

## 2. The image built, but the first container smoke test failed

**Symptom.** Docker built the image, but the smoke test stopped immediately with `curl: (56) Recv failure: Connection reset by peer`. The test already retried connection refusals. [Initial application CI run](https://github.com/vishwa367/regalcinema-frontend/actions/runs/51134377454/job/157913251762)

**Cause.** A started Docker container does not imply an HTTP server is ready. During startup the connection can be accepted and then reset. `--retry-connrefused` did not cover the observed reset.

**Fix.** We kept the HTTP success check and switched the probe to bounded `--retry-all-errors` with a one-second delay. We applied equivalent retry behavior to the VM's candidate and cutover health checks. The temporary CI container is removed when the job exits. The updated build and smoke test passed on the application pull request. [Application pull request](https://github.com/vishwa367/regalcinema-frontend/pull/1)

**Learning.** Give a new service a small readiness window and still fail if the expected HTTP request never succeeds. Separate image build, process start, and application readiness. A successful homepage request only proves the frontend can be served. Verify cross-origin API access and authenticated behavior separately when those are in scope.

## 3. Trivy blocked the first Dev image

**Symptom.** The first application CD run stopped at the image scan with nine high-severity findings and zero critical findings. The log identified Alpine runtime packages, including BusyBox-related packages with fixed versions available. The failed scan stopped publication and VM deployment. [First Dev deployment scan](https://github.com/vishwa367/regalcinema-frontend/actions/runs/51136409007/job/157920347187)

**Fix.** We added `apk upgrade --no-cache` to the final nginx Alpine stage and moved a high/critical runtime scan into application CI as well. We kept the CD gate. The patched image passed the pull-request scan, and the subsequent Dev workflow passed the scan and published the image to ACR. [Runtime patch pull request](https://github.com/vishwa367/regalcinema-frontend/pull/2)

**Learning.** A frontend image includes runtime OS packages even when the application is static. Fix the affected layer and rescan the final artifact. Scanning in CI gives the author feedback before merge. Scanning again before push evaluates the image that will actually be published. The npm lockfile constrains JavaScript dependencies. The base-image tags and Alpine package repositories may still change between builds, so the ACR digest identifies exactly what was deployed.

## 4. The VM existed, but cloud-init had never installed Docker

**Symptom.** Terraform created the VM and ACR. The deployment workflow pushed its image but failed after Azure Run Command returned `status: error` and never printed the expected `Deployment healthy` line. Azure's outer result still said `Enable succeeded`. [Failed VM deployment job](https://github.com/vishwa367/regalcinema-frontend/actions/runs/51137048872/job/157922561283)

**Evidence.** We checked `cloud-init status --long`, Docker's service status and installed packages, and the tail of `/var/log/cloud-init-output.log` through Run Command. The VM could not connect to `azure.archive.ubuntu.com` over HTTP on port 80. The apt index fetch timed out, the `docker.io` install failed, and systemd reported that `docker.service` did not exist.

**Fix on the existing VM.** We verified connectivity to the official Ubuntu archive and security endpoints over HTTPS, switched the VM's apt sources to HTTPS, refreshed package metadata, and installed Docker, curl, and jq. We enabled Docker and verified the daemon was active. This repaired the VM in place.

**Fix in the repositories.** Cardamom now uses the official HTTPS mirrors in [cloud-init.yaml](modules/azure_virtual_machine/cloud-init.yaml). The Terraform VM module ignores changes to first-boot custom data on existing VMs, so changing bootstrap instructions did not recreate the repaired VM. RegalCinema now waits for cloud-init to finish and explicitly checks the prerequisites and Docker service. A recorded cloud-init error is reported, while the readiness checks decide whether a repaired VM can deploy. [HTTPS bootstrap fix](https://github.com/vishwa367org/cardamom-repo/pull/2) · [Docker readiness fix](https://github.com/vishwa367/regalcinema-frontend/pull/3)

**Verification.** The follow-up Terraform run reported zero additions, changes, or destructions. The follow-up application run logged a healthy image digest, and the public homepage returned HTTP 200. [Terraform follow-up](https://github.com/vishwa367org/cardamom-repo/actions/runs/51138158098) · [Healthy deployment](https://github.com/vishwa367/regalcinema-frontend/actions/runs/51138220544)

**Learning.** Treat Azure resource creation, guest bootstrap completion, Docker readiness, and HTTP readiness as distinct states. A Run Command wrapper can report success for executing the script even when the inner deployment fails. Require a health marker tied to the requested digest. Cloud-init is first-boot configuration in this setup. An edit changes future VM builds, while an existing VM needs an explicit, verified repair for a guest configuration issue.

## 5. Manual rollback needed a trigger that worked from develop

**Finding.** Deploy Dev was published on `develop`. The expected **Run workflow** button was unavailable because the workflow was absent from the default branch. Automatic cutover recovery already handled a failed replacement, but restoring an earlier registry image still needed a reliable operator path.

**Fix.** We added `DEV_ROLLBACK_REQUEST` as a GitHub `dev` environment variable containing `<RUN_ID>:sha256:<DIGEST>`. The workflow honors it only when the run ID matches and the run is a retry. A valid rollback digest skips the build and scan steps for that retry and goes straight to pulling the existing registry image. New runs retain their build and scan gates. The VM health-checks the pulled image as usual. [Rollback workflow change](https://github.com/vishwa367/regalcinema-frontend/pull/4)

**Verification.** A normal first attempt built and deployed a new image. We then reran the single deployment job with a previously healthy digest. The build and scan were skipped, the VM reported the exact requested digest as healthy, and the homepage still returned HTTP 200. We cleared the test variable afterward. [Verified rollback job](https://github.com/vishwa367/regalcinema-frontend/actions/runs/51139029260/job/157931352433)

**Learning.** Test how the intended operator actually triggers rollback, including which branch hosts the workflow. Scope a rollback request to one run, keep successful image digests available in ACR, and verify the exact digest after the retry. Rebuilding an older commit can produce a different image when a base tag or package repository has changed. [GitHub workflow dispatch event](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_dispatch)

## 6. Setup and publishing gotchas

- **Local access and Chrome access were different.** The available GitHub CLI credentials belonged to another account, and the configured local commit hook could not contact its scanning service from the session. Chrome's file chooser needed an additional extension permission. We created and edited files in GitHub's browser editor on feature branches, then merged through the required checks. Keep repository access, permission to change files, and the branch merge requirements separate when diagnosing publishing errors.
- **The lockfile needed a reproducible source.** An initial local npm lockfile attempt was blocked by its remote-package policy for an optional package. The application lockfile was generated in GitHub Actions from the repository's package manifest and committed through the browser editor. The Docker build then used `npm ci`. Dependency resolution, package installation, and a successful production build are separate checks.
- **Require a real CI check.** In GitHub's ruleset picker, choose the observed job from **GitHub Actions** after its first run. Require `Terraform validate` and `Application build` in their respective repositories. On a new repository, seed each check before turning on the requirement so it can be selected and reported.
- **Use the correct Azure principal at each boundary.** The infrastructure identity manages Terraform state and Dev resources. The application identity pushes images and invokes Run Command only on the Dev VM. The VM's system identity pulls from ACR. Azure uses the client ID to authenticate an identity and the principal ID for role assignments. Grant permissions at the smallest scope and allow time for propagation.
- **Match the registry permission mode to the roles.** This deployment uses ACR's RBAC Registry Permissions mode with `AcrPull` and `AcrPush`. A registry using RBAC with ABAC repository permissions requires the applicable repository-scoped roles instead. [ACR role guidance](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-roles)
- **Removing a password from the current file leaves prior history intact.** The old VM password field was removed from the Dev configuration and the VM now uses key-only authentication. If a public historical credential was ever in use, treat it as exposed and rotate it. Keep passwords and private keys out of public commits, logs, and workflow variables.
- **A Dev endpoint has a narrower verification scope than a production release.** We verified the HTTP frontend and digest deployment. Production would need its own environment, approval path, HTTPS endpoint, and application-level checks against the intended backing services.

## Checks to repeat on the next rollout

1. Confirm `develop` is the only branch allowed to use each `dev` environment, and confirm the paired GitHub Actions checks are required.
2. Compare the actual OIDC subject to the Azure credential and verify scoped state, registry, and VM permissions.
3. Check the Terraform plan before accepting any unexpected replacement or deletion. Confirm the state backend and import target belong to the intended subscription.
4. Check cloud-init and Docker on a new VM before its first application deploy. Verify the private candidate and the public HTTP cutover independently.
5. Read the scan result and the final deployment digest from the run. Keep per-environment records of the last healthy digest and the source commit SHA.
6. Test the rollback trigger, check that it skips publication, verify the restored digest and HTTP response, then clear the request.
