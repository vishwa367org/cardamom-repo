# Manually deploy RegalCinema through Azure Portal

This guide builds a fresh Azure Dev environment for the [RegalCinema frontend](https://github.com/vishwa367/regalcinema-frontend/tree/develop). Create the Azure resources in the portal, run an on-demand image build in Azure Cloud Shell, and deploy the image to the VM with Azure Run Command. This path uses your Azure sign-in for operator actions and the VM's managed identity for registry pulls. [implementation.md](implementation.md) covers the Terraform and GitHub Actions version.

Use a new resource group for this lab. The examples use `cardamom-manual-dev-rg` and `frontend-vm-manual` to distinguish the resources from the existing automated Dev deployment. Keep the same names throughout your own run. Review Azure pricing and your subscription's quota before creating resources. Azure charges may continue while resources remain provisioned.

## 1. Plan the resources and access

| Item | Example or choice |
| --- | --- |
| Subscription and region | Your Dev subscription and a region that supports the selected VM size, such as Central US |
| Resource group | `cardamom-manual-dev-rg` |
| VNet and subnet | `cardamom-manual-vnet` with `10.20.0.0/16` and `frontend` with `10.20.1.0/24` |
| VM and image | `frontend-vm-manual` running Ubuntu Server 24.04 LTS on x64 |
| VM access | SSH public key for account creation, Azure Run Command for administration |
| Public IP and NSG | Standard static IPv4 and an inbound TCP 80 rule scoped to your public IPv4 `/32` |
| Container registry | A globally unique alphanumeric name, Basic SKU, RBAC Registry Permissions mode |
| Image repository | `regalcinema-frontend` |

Your Azure account needs permission to create resources in the lab group, assign Azure roles at the registry scope, queue ACR quick builds, and invoke Run Command on the VM. If different people hold these permissions, coordinate the handoffs before you begin. Prepare an SSH public key, or generate a key pair in the VM wizard and store the private key securely.

~~~mermaid
flowchart TD
    RG["Create a dedicated resource group"] --> VNET["Create VNet, subnet and NSG"]
    RG --> ACR["Create Azure Container Registry"]
    VNET --> VM["Create Ubuntu VM and public IP"]
    VM --> MI["Enable system-assigned identity"]
    MI --> ROLE["Assign AcrPull at the registry"]
    ACR --> ROLE
    VM --> BOOT["Verify Docker and VM readiness"]
    ROLE --> READY["Ready for the application"]
    BOOT --> READY
~~~

## 2. Create the resource group, VNet, and network rules

1. Sign in to [Azure Portal](https://portal.azure.com/) and select the intended directory and subscription. Search for **Resource groups**, select **Create**, enter the lab resource group and region, then select **Review + create → Create**.
2. Search for **Virtual networks** and start **Create**. Select the lab group and region. On **IP addresses**, set the VNet address space to `10.20.0.0/16`. Add the `frontend` subnet at `10.20.1.0/24`. Remove or rename the wizard's default subnet if it overlaps. Review and create the VNet.
3. Search for **Network security groups** and create `frontend-manual-nsg` in the lab group and region. Open it and select **Inbound security rules → Add**.
4. Add `Allow-Dev-HTTP` with priority `1000`. Set **Source** to **IP Addresses** and enter your current public IPv4 in CIDR notation, such as `203.0.113.10/32` with your actual address substituted. Use **Source port ranges** `*`, **Destination** `Any`, **Destination port ranges** `80`, **Protocol** `TCP`, and **Action** `Allow`. Apply this NSG to the VM NIC in the VM wizard. Leave SSH and RDP closed to the internet.
5. In **Public IP addresses**, create a **Standard**, **Static**, IPv4 address named `frontend-manual-ip` in the same region and group. Where the wizard offers an availability zone choice, choose one compatible with the VM. You can also create the equivalent IP from the VM's **Networking** tab. Use a public IP attached to the NIC or another explicit outbound path so the VM can reach Ubuntu HTTPS mirrors and the registry.

The HTTP rule limits access to the source address you entered. If you switch networks or connect to a VPN, check your current egress address before debugging the container. Use this HTTP endpoint for the lab homepage check. Configure a TLS endpoint and hostname before exposing a real sign-in flow. [Azure network security groups](https://learn.microsoft.com/en-us/azure/virtual-network/network-security-groups-overview)

## 3. Create and bootstrap the Linux VM

1. Search for **Virtual machines** and select **Create → Azure virtual machine**. Choose the lab group and region, name the VM `frontend-vm-manual`, and select **Ubuntu Server 24.04 LTS** with the x64 architecture. Pick a general-purpose VM size available within your quota and budget. Keep the image and image-build architecture the same.
2. Select **SSH public key** under **Administrator account**, enter an admin username, and provide the public key. Choose **None** for public inbound ports on the **Basics** tab. If the portal generates a key pair, download it when prompted and protect the private key.
3. In **Networking**, select the lab VNet and `frontend` subnet. Select `frontend-manual-ip` for the public IP. Use the existing `frontend-manual-nsg` as the NIC's advanced network security group. Confirm the wizard does not add SSH or other inbound rules.
4. In **Advanced → Custom data**, paste the contents of [cloud-init.yaml](modules/azure_virtual_machine/cloud-init.yaml), starting with `#cloud-config`. This sets the Ubuntu HTTPS package mirrors, installs Docker, curl, and jq, and enables Docker at boot.
5. Select **Review + create**. Check the region, VM size, public IP, and NSG, then select **Create**. After Azure reports the deployment succeeded, open the VM and record its public IP from **Overview**.
6. In the VM menu, open **Identity → System assigned**. Set **Status** to **On**, select **Save**, and confirm. Record the VM name and verify the identity's object ID is populated.
7. Open **Operations → Run command → RunShellScript**. Paste the commands below and run them. Wait for cloud-init and check that Docker is active before building or deploying the application.

~~~bash
cloud-init status --wait
systemctl is-active docker
docker version --format '{{.Server.Version}}'
command -v curl jq
~~~

Azure resource deployment can finish before guest bootstrap. If cloud-init fails, read `cloud-init status --long` and the last few lines of `/var/log/cloud-init-output.log`. Check HTTPS connectivity and package installation before retrying deployment. Run Command executes a script and returns its output through the VM agent. [Azure custom data and cloud-init](https://learn.microsoft.com/en-us/azure/virtual-machines/custom-data) · [Linux VM Run Command](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/run-command)

## 4. Create the registry and grant pull access

1. Search for **Container registries** and select **Create**. Pick the lab group and region and enter a globally unique name. Choose **Basic**. In the registry's permission-mode setting, select **RBAC Registry Permissions** to use the `AcrPull` role in this guide. Leave the **Admin user** disabled.
2. For this lab, keep the registry endpoint reachable from Azure-hosted ACR Tasks and from the VM. Registry access remains authenticated. A private registry endpoint or a restricted firewall requires a matching build and network design.
3. Select **Review + create → Create**. Open the registry and copy its **Login server** from **Overview**. Use that value, including any DNS name suffix configured for the registry.
4. Open the registry's **Access control (IAM) → Add → Add role assignment**. Search for **AcrPull**. On **Members**, choose **Managed identity → Select members**. Select the subscription, choose **Virtual machine**, and select `frontend-vm-manual`. Review the scope and assignment, then select **Review + assign**.
5. Confirm the assignment in the registry's **Role assignments** list. Allow time for propagation. For the operator running the build, verify permission to queue ACR quick builds and read the resulting image metadata. The **Container Registry Tasks Contributor** role includes quick-build scheduling. Use scoped registry data-plane permissions such as `AcrPull` for reading the image and scanning it. [Azure Container Registry roles](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-roles)

## 5. Build the image from Azure Cloud Shell

Open **Cloud Shell** from the portal toolbar and select **Bash**. In a new shell, confirm the active subscription with `az account show` and select the intended subscription if needed. Clone the public application repository into the Cloud Shell session. Use your fork and approved source commit for a real rollout. The [application Dockerfile](https://github.com/vishwa367/regalcinema-frontend/blob/develop/Dockerfile) installs the dependencies from a lockfile and serves the built frontend with nginx.

Run the following from Cloud Shell, substituting your values. ACR Tasks builds and pushes the candidate in Azure. There is no local Docker daemon prerequisite for this build path. The commit SHA is a useful tag for finding the build. Record the digest for deployment. [ACR Tasks quickstart](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-quickstart-task-cli)

~~~bash
set -euo pipefail
az account set --subscription '<your-subscription-name-or-id>'
RG='cardamom-manual-dev-rg'
VM='frontend-vm-manual'
ACR='<your-registry-name>'
REPOSITORY='regalcinema-frontend'

git clone --branch develop https://github.com/vishwa367/regalcinema-frontend.git
cd regalcinema-frontend
# For a controlled rollout, check out the reviewed commit before building.
TAG=$(git rev-parse HEAD)
LOGIN_SERVER=$(az acr show --name "$ACR" --resource-group "$RG" --query loginServer -o tsv)

az acr build --registry "$ACR" --file Dockerfile \
  --image "$REPOSITORY:$TAG" --platform linux/amd64 .

DIGEST=$(az acr repository show --name "$ACR" \
  --image "$REPOSITORY:$TAG" --query digest -o tsv)
[[ "$DIGEST" =~ ^sha256:[a-f0-9]{64}$ ]]
IMAGE="$LOGIN_SERVER/$REPOSITORY@$DIGEST"
printf 'Commit: %s\nImage: %s\n' "$TAG" "$IMAGE"
~~~

The current frontend supports optional `VITE_AUTH_API`, `VITE_CATALOG_API`, `VITE_WALLET_API`, and `VITE_BOOKING_API` build arguments. Pass any overrides using `--build-arg NAME=value` on `az acr build`. These URLs become part of the browser bundle. Use only public configuration in these arguments and verify that the APIs allow requests from your Dev origin.

### Scan the exact candidate before deploying

The quick build has already published the candidate to ACR. Keep it out of the VM until an approved registry or container scan of the **resolved digest** has cleared high and critical findings. For example, if an approved Trivy CLI is installed in Cloud Shell, use the following remote scan. This authenticates without a Docker daemon. Run it with shell tracing off and keep the temporary access token out of terminal output and saved files. [ACR authentication without Docker](https://learn.microsoft.com/en-us/azure/container-registry/container-registry-authentication#az-acr-login-with---expose-token) · [Trivy private registry authentication](https://trivy.dev/latest/docs/advanced/private-registries/)

~~~bash
(
  set -euo pipefail
  set +x
  TOKEN=$(az acr login --name "$ACR" --expose-token --query accessToken -o tsv)
  TRIVY_USERNAME=00000000-0000-0000-0000-000000000000 \
    TRIVY_PASSWORD="$TOKEN" \
    trivy image --image-src remote --severity HIGH,CRITICAL --exit-code 1 "$IMAGE"
)
~~~

If the report blocks the image, update the affected runtime packages or base image, then build and scan the new digest. Use the digest that passed the scan in the next step.

## 6. Deploy by digest and verify the site

~~~mermaid
sequenceDiagram
    participant O as Operator in Azure Portal
    participant A as Azure Container Registry
    participant S as Image scanner
    participant V as Azure VM
    O->>A: Start quick build for reviewed source
    A-->>O: Return the candidate image digest
    O->>S: Check the exact candidate digest
    S-->>O: Return the scan verdict
    alt Scan passes
        O->>V: Run deployment script with exact digest
        V->>A: Pull by digest using the VM identity
        V->>V: Smoke-test candidate on loopback
        V->>V: Switch public container and check HTTP
        V-->>O: Return deployment health marker
    else Scan blocks the candidate
        O->>O: Patch the image and rebuild
    end
~~~

From the same Cloud Shell checkout, run the project's [deployment script](https://github.com/vishwa367/regalcinema-frontend/blob/develop/scripts/deploy-dev.sh) on the VM. The first argument is the full immutable image reference. The second argument is the registry hostname. The script uses the VM's managed identity to authenticate to ACR. It tests a candidate on a loopback port, then publishes the public container on port 80. If public cutover fails, it attempts to restore the previous container when one exists.

~~~bash
output=$(az vm run-command invoke --resource-group "$RG" --name "$VM" \
  --command-id RunShellScript --scripts @scripts/deploy-dev.sh \
  --parameters "$IMAGE" "$LOGIN_SERVER" --query 'value[].message' -o tsv)
printf '%s\n' "$output"
grep -Fqx "Deployment healthy: $IMAGE" <<< "$output"
~~~

You can also run the script from **frontend-vm-manual → Operations → Run command → RunShellScript**. Paste the reviewed script with its shebang on the first line. Insert `set -- 'FULL_IMAGE_BY_DIGEST' 'REGISTRY_LOGIN_SERVER'` immediately after the shebang, using the values printed by Cloud Shell. Select **Run**. Look for the health marker with the same digest. Azure's outer command status alone does not establish application health.

In the portal, use **RunShellScript** to verify the daemon, container, and loopback response:

~~~bash
systemctl is-active docker
docker ps --filter name=regalcinema-frontend
curl --fail --silent --show-error http://127.0.0.1/ -o /dev/null
~~~

From the browser on the network allowed by the NSG, open `http://<VM_PUBLIC_IP>/` and check that the RegalCinema homepage loads. Test API-backed flows separately if you have configured the intended backend services. Record the source SHA, image digest, registry hostname, VM name, and successful validation result.

## 7. Roll back or remove the lab

**Rollback.** Open the registry in the portal and navigate to **Repositories → regalcinema-frontend**. Locate the previously verified image manifest and copy its digest. In Cloud Shell, set `IMAGE` using the same registry and repository plus the earlier digest. Rerun the deployment command from step 6. Confirm the exact earlier digest in the health marker and verify the public homepage. Keep at least one known-good manifest in ACR so it is available when needed. A rollback pulls an existing image and requires no rebuild.

~~~mermaid
flowchart LR
    H["Select last healthy ACR digest"] --> Q["Confirm digest still exists"]
    Q --> R["Rerun VM deployment with that digest"]
    R --> C{"Digest marker and HTTP check pass?"}
    C -->|Yes| S["Record restored version"]
    C -->|No| F["Inspect Run Command and container logs"]
~~~

**Cleanup.** When the lab is no longer needed, open the dedicated manual resource group and review every resource. Deleting it removes the VM, registry images, and network resources in that group. Keep any artifacts you still need and delete only the lab group when ready. Cloud Shell storage, if created in a separate resource group, is managed separately. Portal-created resources have no Terraform state in this walkthrough. Import them deliberately if you later bring them under Terraform management.

## Quick troubleshooting

| Symptom | First check |
| --- | --- |
| Portal won't create a VM | Check the subscription quota, requested VM size, selected image architecture, and public IP or zone compatibility. |
| Docker service is missing | Read the cloud-init output and check egress to the Ubuntu HTTPS mirrors. Azure can finish VM creation before packages are installed. |
| Quick build won't queue | Check ACR Tasks permission, registry policy, build context, and whether the intended registry endpoint is reachable by the build agent. |
| Registry pull returns unauthorized | Verify the VM identity is on, `AcrPull` targets that VM at the registry scope, RBAC mode matches the role, and role propagation has completed. |
| Run Command reports success but the site is unavailable | Find the exact health marker, then check container logs and loopback HTTP. The command transport can succeed even if the script has failed. |
| Loopback works but public HTTP fails | Check the public IP association, NSG attachment and TCP 80 rule, and your actual public egress IP. |

For the failure evidence from the original rollout, see [learning.md](learning.md). For the automated infrastructure and deployment flows, see [README.md](README.md) and [implementation.md](implementation.md).
