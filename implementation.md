# Build the Cardamom and RegalCinema Dev platform from scratch

This guide starts with a GitHub account, an Azure subscription, and two repositories. By the end, a pull request merged into `develop` provisions Dev infrastructure or deploys a scanned RegalCinema image, depending on which repository changed. You can also redeploy a previously healthy image by its digest.

The examples use the existing repository names. Choose new Azure resource names for a fresh installation and substitute your own GitHub owner, repository, and Azure IDs. Azure Storage and ACR names must be globally unique. The running project uses Central US. Check that your chosen region offers the VM size and that your subscription has quota.

## 1. Understand the two pipelines

| Repository | Trigger | Result |
| --- | --- | --- |
| [Cardamom](https://github.com/vishwa367org/cardamom-repo/tree/develop) | Pull request or feature, release, or hotfix branch push | Terraform initializes with the backend disabled and validates the configuration. |
| Cardamom | Push to `develop`, normally from a merged pull request | GitHub exchanges an OIDC token with Azure. Terraform takes the state lock, plans, and applies the Dev stack. |
| [RegalCinema](https://github.com/vishwa367/regalcinema-frontend/tree/develop) | Pull request or feature, release, or hotfix branch push | GitHub builds the locked frontend image, scans it, and smoke-tests the container. |
| RegalCinema | Push to `develop`, normally from a merged pull request | GitHub builds and scans an image, pushes it to ACR, resolves its digest, and invokes the Dev VM's deployment script. |

~~~text
Cardamom PR -> Terraform CI -> develop -> Terraform Dev -> Dev VM + ACR
RegalCinema PR -> Application CI -> develop -> Deploy Dev -> ACR -> Dev VM -> HTTP health check
~~~

Azure Blob Storage holds Terraform state separately from the workload. The VM pulls from ACR using its own managed identity. GitHub uses two separate deployment identities. These three identities serve different purposes and receive different roles.

## 2. Prepare the repositories and branches

1. Create an infrastructure repository with `main` as its default branch. For the application, fork [the upstream frontend](https://github.com/devopsinsiders/regalcinema-frontend) into your account or create a repository from your own application code.
2. Create `develop` from `main` in both repositories. Create setup branches such as `feature/gitflow-dev` from `develop`.
3. Enable GitHub Actions on both repositories. Forks may prompt you to enable workflows.
4. In **Settings → Rulesets**, target `main` and `develop`. Require pull requests, block force pushes, and restrict branch deletion. Once the first CI jobs have reported, require `Terraform validate` in Cardamom and `Application build` in RegalCinema. Choose the GitHub Actions source in the picker.
5. In each repository, open **Settings → Environments** and create `dev`. Under **Deployment branches and tags**, select **Selected branches and tags** and add a branch rule for `develop`. Verify the rule is present before attaching Azure credentials.

For everyday work, branch `feature/*` from `develop` and open a pull request back into `develop`. When a release process is introduced, cut `release/*` from `develop`, stabilize it, merge it into `main`, tag the approved commit, and merge the release fixes back into `develop`. Cut `hotfix/*` from the affected release branch or `main` and carry the fix back into `develop`. The current workflows cover Dev and run validation on release and hotfix branches. Preprod and production require their own state, identities, environment rules, and promotion workflows.

## 3. Bootstrap Azure before Terraform runs

Use Azure Portal with an account that can create resources and make the required role assignments. Azure CLI equivalents are included for repeatable setup. In Cloud Shell, confirm the selected subscription and tenant with `az account show` before issuing create commands. Register `Microsoft.Network`, `Microsoft.Compute`, `Microsoft.ContainerRegistry`, `Microsoft.ManagedIdentity`, and `Microsoft.Storage` if they are missing. The Terraform identity does not register providers.

Create two resource groups in the subscription you intend to use:

| Purpose | Example | Why it exists |
| --- | --- | --- |
| Bootstrap | `cardamom-state-rg` | Holds the private state storage and the GitHub workload identities. |
| Workload | `cardamom-rg` | Holds the Dev VM, network, and registry. Create it first so infrastructure permissions can be scoped to this resource group. Cardamom imports it on the initial apply. |

Create a Standard LRS StorageV2 account in the bootstrap group. Require HTTPS and TLS 1.2 or later, disable public blob access and shared-key access, and enable blob versioning and soft delete. Create a private blob container named `tfstate`. The current backend uses `dev.tfstate` as the blob key. GitHub-hosted runners must be able to reach the storage endpoint. If your storage policy requires private endpoints, plan runner connectivity before switching off public network access.

~~~bash
LOCATION=centralus
STATE_RG=cardamom-state-rg
DEV_RG=cardamom-rg
STATE_ACCOUNT=<globally-unique-storage-name>

az group create --name "$STATE_RG" --location "$LOCATION"
az group create --name "$DEV_RG" --location "$LOCATION"
az storage account create --name "$STATE_ACCOUNT" --resource-group "$STATE_RG" \
  --location "$LOCATION" --sku Standard_LRS --kind StorageV2 \
  --allow-blob-public-access false --allow-shared-key-access false \
  --https-only true --min-tls-version TLS1_2
az storage account blob-service-properties update --account-name "$STATE_ACCOUNT" \
  --resource-group "$STATE_RG" --enable-versioning true \
  --enable-delete-retention true --delete-retention-days 7
az storage container-rm create --resource-group "$STATE_RG" \
  --storage-account "$STATE_ACCOUNT" --name tfstate --public-access off
~~~

Replace angle-bracket placeholders before running the commands. Treat state as sensitive, even when the source repository is public. Keep state files, plan files, and private keys out of Git. [AzureRM backend reference](https://developer.hashicorp.com/terraform/language/backend/azurerm)

## 4. Create GitHub-to-Azure OIDC trust

In the bootstrap resource group, create two **user-assigned managed identities** named `github-cardamom-infra` and `github-regalcinema-app`. Record each **client ID** for GitHub and its **principal ID** for Azure role assignments. Configure a federated credential on each identity using the values below.

| Field | Value |
| --- | --- |
| Issuer | `https://token.actions.githubusercontent.com` |
| Audience | `api://AzureADTokenExchange` |
| Subject for a repo with immutable subject claims | `repo:OWNER@OWNER_ID/REPO@REPO_ID:environment:dev` |
| Subject for a repo with legacy subject claims | `repo:OWNER/REPO:environment:dev` |

Use the exact form your repository emits. New repositories use immutable owner and repository IDs. Use numeric IDs from the GitHub repository record, paired with the matching owner and repository names. The two repositories have different subjects. On an `AADSTS700213` error, Azure prints the presented subject in the job log. Compare it character for character against the configured subject, including `environment:dev`. [GitHub OIDC reference](https://docs.github.com/en/actions/reference/security/oidc)

~~~bash
az identity create --resource-group "$STATE_RG" --name github-cardamom-infra
az identity create --resource-group "$STATE_RG" --name github-regalcinema-app

INFRA_SUBJECT='repo:OWNER@OWNER_ID/INFRA_REPO@INFRA_REPO_ID:environment:dev'
APP_SUBJECT='repo:OWNER@OWNER_ID/APP_REPO@APP_REPO_ID:environment:dev'

az identity federated-credential create --resource-group "$STATE_RG" \
  --identity-name github-cardamom-infra --name github-dev \
  --issuer https://token.actions.githubusercontent.com \
  --audiences api://AzureADTokenExchange --subject "$INFRA_SUBJECT"
az identity federated-credential create --resource-group "$STATE_RG" \
  --identity-name github-regalcinema-app --name github-dev \
  --issuer https://token.actions.githubusercontent.com \
  --audiences api://AzureADTokenExchange --subject "$APP_SUBJECT"
~~~

Assign the infrastructure identity these roles before its first run:

| Role | Scope | Why |
| --- | --- | --- |
| Contributor | Dev workload resource group | Creates the resources in that group. |
| Storage Blob Data Contributor | `tfstate` container | Reads, writes, and locks the state blob using Entra ID. |
| Role Based Access Control Administrator, conditioned | Dev workload resource group | Allows Terraform to manage role assignments for the VM. Restrict allowed assignment and deletion to `AcrPull` and principal type `ServicePrincipal`. |

Configure the condition in Azure's role-assignment condition editor for both write and delete. For write, match the requested role and principal type. For delete, match the stored role and principal type. Grant application permissions after the VM and ACR exist. [Azure role delegation examples](https://learn.microsoft.com/en-us/azure/role-based-access-control/delegate-role-assignments-examples)

## 5. Assemble the infrastructure repository

Use this repository layout on `develop` as the source for module and workflow files. For a different stack, update filenames and references together.

| File or directory | Responsibility |
| --- | --- |
| [environment/dev/provider.tf](environment/dev/provider.tf) | Pins AzureRM and configures provider features. |
| [environment/dev/backend.tf](environment/dev/backend.tf) | Selects Azure Blob state with OIDC and Entra ID; `init` receives the storage account and container. |
| [environment/dev/main.tf](environment/dev/main.tf) | Connects the resource group, VNet, subnet, public IP, and VM modules. |
| [environment/dev/terraform.tfvars](environment/dev/terraform.tfvars) | Holds public Dev settings including region, names, address spaces, VM size, and admin username. |
| [environment/dev/gitflow.tf](environment/dev/gitflow.tf) | Imports the pre-created resource group, calls the ACR module, grants `AcrPull` to the VM, and emits outputs. |
| [modules/](modules/) | Implements the Azure resources. The VM module configures a system-assigned identity, key-only login, and HTTP access. |
| [modules/azure_virtual_machine/cloud-init.yaml](modules/azure_virtual_machine/cloud-init.yaml) | Installs Docker, curl, and jq at first boot using official Ubuntu HTTPS mirrors. |
| [.github/workflows/terraform-ci.yml](.github/workflows/terraform-ci.yml) | Runs backend-free Terraform initialization and validation. |
| [.github/workflows/terraform-dev.yml](.github/workflows/terraform-dev.yml) | Uses OIDC to initialize remote state, save a plan, and apply it. Serializes Dev runs. |

Use the same resource-group key and name in `terraform.tfvars` and the import. Keep VNet and subnet references consistent and ensure the subnet is part of the VNet's address space. Choose an available VM size compatible with the image and disk controller. Provide an SSH **public** key. The Dev NSG permits HTTP on port 80 and has no public SSH rule. Azure Run Command is used for deployment. Configure the registry in **RBAC Registry Permissions** mode so the `AcrPull` and `AcrPush` roles in this guide apply. The ACR admin account is disabled.

In Cardamom's GitHub `dev` environment, add these **variables**:

| Variable | Value |
| --- | --- |
| `AZURE_CLIENT_ID` | Client ID of `github-cardamom-infra` |
| `AZURE_TENANT_ID` | Azure tenant ID |
| `AZURE_SUBSCRIPTION_ID` | Azure subscription ID |
| `TFSTATE_STORAGE_ACCOUNT` | Bootstrap storage account name |
| `TFSTATE_CONTAINER` | `tfstate` |
| `ACR_NAME` | Globally unique Dev registry name |
| `VM_ADMIN_SSH_PUBLIC_KEY` | Public key line, such as an `ssh-ed25519` key |

Open the infrastructure setup pull request into `develop`. Wait for the required Terraform check. Merge it to start Terraform Dev. In GitHub Actions, inspect the plan, apply result, registry login server, and VM resource ID. For a fresh installation, the expected plan imports the workload resource group and creates the Dev resources. Inspect any unexpected replacement or deletion before proceeding. On an existing deployment, the remote state should already contain the resource group and managed resources.

## 6. Give the application identity only the access it needs

After Terraform creates the registry and VM:

1. In the registry's **Access control (IAM)**, grant the application identity `AcrPush` for image publication and `Reader` for registry discovery. Scope both assignments to the Dev registry.
2. Create a custom Azure role assignable at the Dev resource group with the actions `Microsoft.Compute/virtualMachines/read` and `Microsoft.Compute/virtualMachines/runCommand/action`. Assign that role to the application identity **at the Dev VM scope**. This grants the deployment operation on that VM without granting general resource-group or VM administration.
3. Verify the **VM's system-assigned identity** has `AcrPull` at the registry. Terraform configures this assignment. Allow time for Azure RBAC propagation before the first deployment.

The application identity pushes the image and invokes Run Command. The VM identity pulls the image. The application's pipeline never needs a VM password, a private SSH key, an ACR admin password, or an Azure client secret. [ACR role guidance](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-roles) · [Linux VM Run Command](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/run-command)

## 7. Assemble and configure RegalCinema

1. Commit `package-lock.json` and build dependencies with `npm ci`. The [Dockerfile](https://github.com/vishwa367/regalcinema-frontend/blob/develop/Dockerfile) builds static assets in Node, then copies the output to nginx. Apply the Alpine runtime security updates and exclude local dependencies, build output, and environment files with `.dockerignore`.
2. Add [Application CI](https://github.com/vishwa367/regalcinema-frontend/blob/develop/.github/workflows/ci.yml). It checks the deployment script syntax, builds the Docker image, blocks high or critical findings, and requests the homepage from the running container. The health check retries startup connection resets.
3. Add [Deploy Dev](https://github.com/vishwa367/regalcinema-frontend/blob/develop/.github/workflows/cd-dev.yml) and the [VM deployment script](https://github.com/vishwa367/regalcinema-frontend/blob/develop/scripts/deploy-dev.sh). For a new personal fork, update the `github.repository` condition to your own `OWNER/REPO` while keeping its `develop` guard. The deployment job needs `id-token: write` and `contents: read`. CI needs only `contents: read`.
4. Set the following variables in the application repository's `dev` environment. Keep the Dev branch allowlist enabled.

| Variable | Value |
| --- | --- |
| `AZURE_CLIENT_ID` | Client ID of `github-regalcinema-app` |
| `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` | Azure tenant and subscription IDs |
| `ACR_NAME` | ACR resource name, without the domain |
| `ACR_LOGIN_SERVER` | Registry hostname from Terraform, such as `example.azurecr.io` |
| `AZURE_VM_ID` | Full Azure resource ID of the Dev VM |
| `VITE_AUTH_API`, `VITE_CATALOG_API`, `VITE_WALLET_API`, `VITE_BOOKING_API` | Optional browser-facing endpoint overrides. If empty, the frontend uses its defaults. |

Vite embeds these endpoint values in the generated browser bundle. Use public endpoint URLs and keep tokens and keys out of `VITE_*` variables. Confirm the selected APIs support the Dev site's origin if you intend to test authenticated flows, bookings, or wallet operations. A healthy homepage only confirms the frontend is being served.

## 8. Deploy and verify end to end

1. Open the application pull request into `develop`. Require the build, runtime scan, and smoke test to pass. Merge after Azure resources and permissions are ready.
2. Open **Actions → Deploy Dev**. Check Azure login, image build, security scan, ACR push, and the digest resolution step. The Git commit SHA tags the image for traceability. The VM is given the immutable `registry/repository@sha256:…` reference.
3. The VM script verifies Docker is active, authenticates to ACR with its managed identity, pulls the digest, and starts a candidate container on a loopback port. After the candidate passes its health check, the script replaces the public container. If the public cutover fails, it restores the previous container when available.
4. Look for `Deployment healthy: <image>@sha256:…` in GitHub Actions. In Azure, open the VM or its public IP resource and copy the IP. Verify `http://<DEV_PUBLIC_IP>/` returns the RegalCinema page. Use HTTPS and an appropriate hostname before carrying real user traffic.

~~~bash
curl --fail --silent --show-error --max-time 15 "http://<DEV_PUBLIC_IP>/"
~~~

## 9. Roll back to a known-good image

1. Copy a previous successful `sha256:…` digest from the **Deploy Dev** log. Confirm it still exists in the Dev registry.
2. Open the **Deploy Dev** run you want to retry and copy the numeric run ID from its URL. Choose a run whose workflow includes run-specific rollback support.
3. In GitHub **Settings → Environments → dev**, add the variable `DEV_ROLLBACK_REQUEST` with the value `<RUN_ID>:sha256:<64_HEX_CHARACTERS>`. This setting is scoped to retries of that run ID. New runs from `develop` still build normally.
4. In the selected Actions run, rerun its deployment job. When the only job is `deploy`, GitHub's **Re-run all jobs** control reruns that one job. Verify that the build and scan steps are skipped and the healthy marker contains the exact requested digest.
5. Recheck the public endpoint and clear `DEV_ROLLBACK_REQUEST`. Keep the healthy image digests in ACR according to your rollback retention needs.

## 10. Troubleshoot common failures

| Symptom | Check and fix |
| --- | --- |
| Azure login or backend initialization reports `AADSTS700213` | Compare the presented OIDC subject, issuer, and audience to the credential. Use immutable IDs when GitHub includes them. Check the job references the `dev` environment. |
| Terraform state access returns `403` | Verify `Storage Blob Data Contributor` on the state container, OIDC/Entra backend settings, endpoint reachability, and role propagation. Azure resource Contributor alone does not grant blob data access. |
| Terraform cannot assign `AcrPull` | Check the infrastructure identity's conditional RBAC assignment, Dev scope, and allowed role and principal type. |
| Trivy blocks high or critical findings | Use the scan report to identify the package and applicable fixed version. Refresh the base or install the fixed packages, then rerun CI. Keep the deployment gate in place. |
| Docker is missing or cloud-init reports an error | Check `cloud-init status --long`, `/var/log/cloud-init-output.log`, and `systemctl is-active docker` via Azure Run Command. If the VM cannot reach the HTTP package mirror, use the official HTTPS Ubuntu archives and install Docker, curl, and jq. Cloud-init changes apply at first boot; the module preserves existing VMs when the bootstrap file changes. |
| VM cannot pull an image | Verify the registry permission mode, the VM's system identity, `AcrPull` scope, the exact registry hostname, and that the digest exists. |
| Homepage loads but app operations fail | Check browser console and network requests, Vite endpoint values, upstream API health, and CORS for the actual Dev URL. |

## Completion checklist

- [ ] Both repositories have protected `main` and `develop` branches with their required GitHub Actions check.
- [ ] Both GitHub `dev` environments admit deployments from `develop` only.
- [ ] Terraform uses private, versioned remote state and Azure OIDC.
- [ ] Terraform Dev created the VM and ACR, and the VM has registry pull access.
- [ ] A merged application PR published and deployed a scanned image by digest.
- [ ] The public Dev homepage returns HTTP 200 and the Actions log records the deployed digest.
- [ ] An exact-digest rollback completed, and the temporary rollback request was cleared.
