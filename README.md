# Cardamom Dev infrastructure

Cardamom provisions the Azure Dev environment for [RegalCinema Frontend](https://github.com/vishwa367/regalcinema-frontend/tree/develop). This repository owns the Terraform configuration for the network, Linux VM, container registry, and registry pull permission. The companion RegalCinema repository owns the application, container build, and deployment workflow.

Start with the [from-scratch implementation guide](implementation.md) for prerequisites, Azure bootstrap commands, GitHub variables, role assignments, and troubleshooting.

## Gitflow and CI gates

```mermaid
flowchart LR
    F["Feature branch from develop"] --> PR["Pull request into develop"]
    PR --> CHECK{"Required checks pass?"}
    CHECK -->|No| FIX["Fix and push to the feature branch"]
    FIX --> PR
    CHECK -->|Yes| D["Merge into develop"]
    D --> I["Cardamom runs Terraform Dev"]
    D --> A["RegalCinema runs Deploy Dev"]
```

Each repository runs its own side of the diagram when its `develop` branch changes. Cardamom requires **Terraform validate**. RegalCinema requires **Application build**, which includes a Docker build, a Trivy scan, and an HTTP smoke test. Branch rules also require pull requests and block force pushes and deletions on `main` and `develop`. The GitHub `dev` environments accept deployments only from `develop`.

Feature branches start from `develop`. The CI workflows also cover release and hotfix branches. A future release can be cut from `develop`, promoted through preprod, and merged into `main` once approved. Preprod and production deployment workflows are future work.

## Azure architecture and access

```mermaid
flowchart TB
    subgraph GH["GitHub Actions"]
        INF["Cardamom Terraform Dev"]
        APP["RegalCinema Deploy Dev"]
    end
    subgraph BOOT["Azure bootstrap resource group"]
        IID["Infrastructure workload identity"]
        AID["Application workload identity"]
        STATE["Private Azure Blob state"]
    end
    subgraph DEV["Azure Dev workload resource group"]
        NET["VNet, subnet, NIC, NSG and public IP"]
        VM["Ubuntu VM with Docker"]
        ACR["Azure Container Registry"]
    end
    INF -->|OIDC| IID
    APP -->|OIDC| AID
    IID -->|Reads, writes and locks state| STATE
    IID -->|Provisions| NET
    IID -->|Provisions| VM
    IID -->|Provisions| ACR
    NET -->|Connects and secures| VM
    AID -->|Publishes scanned image| ACR
    AID -->|Invokes Azure Run Command| VM
    VM -->|Pulls by digest with managed identity| ACR
    B["Browser"] -->|Dev HTTP endpoint| NET
```

The bootstrap resource group holds the state storage and two GitHub workload identities. The infrastructure identity manages the Dev resource group and the state container. The application identity can push to the Dev registry and invoke Run Command on the Dev VM. The VM's system-assigned identity has `AcrPull`. GitHub exchanges short-lived OIDC tokens for Azure access, and the VM uses its own identity to pull the image.

## Execution flow

### 1. Provision or update the infrastructure

1. **Validate the pull request.** [Terraform CI](.github/workflows/terraform-ci.yml) initializes the Dev configuration with its backend disabled and runs Terraform validation. This check needs no Azure deployment credentials.
2. **Initialize the remote state.** After the merge, [Terraform Dev](.github/workflows/terraform-dev.yml) authenticates via OIDC and initializes the AzureRM backend. Blob storage holds `dev.tfstate` and provides a state lock. The workflow serializes Dev applies.
3. **Plan and apply.** Terraform imports the pre-created Dev resource group on the first run, then creates or updates the network, VM, and ACR. The plan is saved and applied in the same job. Terraform grants `AcrPull` to the VM identity and reports the VM resource ID and registry hostname.
4. **Bootstrap the VM.** Cloud-init installs Docker, curl, and jq from Ubuntu HTTPS mirrors. The Dev NSG exposes the application's HTTP port. Application deployment uses Azure Run Command.

Run the initial Cardamom deployment before merging the application setup. The application workflow needs the registry and VM IDs, plus its scoped Azure role assignments. On subsequent changes, the two repositories can run independently against the existing Dev resources.

### 2. Build and deploy the frontend

```mermaid
sequenceDiagram
    participant GH as RegalCinema Actions
    participant ACR as Azure Container Registry
    participant VM as Dev VM
    GH->>GH: Build locked image and scan runtime
    GH->>ACR: Push image tagged with the Git commit SHA
    ACR-->>GH: Resolve immutable image digest
    GH->>VM: Run deployment script with image digest
    VM->>ACR: Authenticate with managed identity and pull digest
    VM->>VM: Start candidate and check loopback HTTP
    alt Candidate is healthy
        VM->>VM: Switch public container and check HTTP
        alt Public check passes
            VM-->>GH: Report healthy deployed digest
        else Public check fails
            VM->>VM: Restore previous container when available
            VM-->>GH: Report deployment failure
        end
    else Candidate fails
        VM-->>GH: Fail before public cutover
    end
```

[Deploy Dev](https://github.com/vishwa367/regalcinema-frontend/blob/develop/.github/workflows/cd-dev.yml) builds the frontend from `package-lock.json` and scans the runtime image before publishing. The commit SHA provides traceability. The VM receives the image's `@sha256:…` reference so the deployment is tied to the exact scanned image. To verify the deployment, find `Deployment healthy` and the digest in GitHub Actions, then open the VM's public IP and confirm the RegalCinema homepage loads. A homepage check does not test the external auth, catalog, wallet, or booking APIs.

### 3. Roll back a deployed image

The deployment script keeps the previous container during cutover and restores it if the public health check fails. To manually restore an older healthy image, take its digest from a successful deployment log, set `DEV_ROLLBACK_REQUEST` in the RegalCinema `dev` environment to `<RUN_ID>:sha256:<DIGEST>`, and rerun the corresponding **Deploy Dev** job. The retry pulls the specified image without rebuilding it. Verify the logged digest and the public endpoint, then clear the variable. See the [rollback instructions](implementation.md#9-roll-back-to-a-known-good-image) for the full procedure.

## Where to look

| Path | What it contains |
| --- | --- |
| [environment/dev/](environment/dev/) | Dev settings, AzureRM provider and backend, module wiring, resource-group import, ACR pull assignment, and outputs. |
| [modules/](modules/) | Reusable Terraform modules for the Azure resources. |
| [VM cloud-init](modules/azure_virtual_machine/cloud-init.yaml) | First-boot Docker and deployment tool setup. |
| [.github/workflows/](.github/workflows/) | Terraform validation and Dev deployment workflows. |
| [implementation.md](implementation.md) | Step-by-step build guide, permissions, verification, rollback, and common failures. |
