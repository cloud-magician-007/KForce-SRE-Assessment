# M4: Network isolation

The Function App is taken off the internet: public network access is disabled and it is reachable
only through a private endpoint in its own virtual network. A Web App on a separate network reaches
it over VNet peering, with private DNS resolving the Function App's normal name to the private IP.
The Web App's Development Tools (Kudu) prove it.

## Requirements traceability

| # | Requirement | Implementation | Verified by |
|---|---|---|---|
| 1 | Function App on a private network | Private endpoint `pe-func-sre-lab-eus-01` in `vnet-func-sre-lab-eus-01` / `snet-pe` ([network.tf](../../infra/terraform/network.tf)) | Checks 2, 3 |
| 2 | Disable public access for the Function App | `public_network_access_enabled = false` ([function_app.tf](../../infra/terraform/function_app.tf)) | Checks 1, 7 |
| 3 | Create a Web App | `app-sre-lab-eus-01` on plan `asp-web-sre-lab-eus-01` (Windows, B1) ([web_app.tf](../../infra/terraform/web_app.tf)) | Check 6 |
| 4 | Web App outbound traffic on a network/subnet separate from the Function App's private network | Outbound VNet integration on `snet-web-outbound` in a second network, `vnet-web-sre-lab-eus-01` | Check 6 |
| 5 | Network configuration so the Web App can reach the Function App privately | VNet peering both ways; central `privatelink.azurewebsites.net` zone linked to both networks, with records written by the private endpoint | Checks 3, 4, 5, 8 to 11 |
| 6 | Use the Web App's Development Tools to validate | Kudu walkthrough below; the same commands automated through the Kudu API | Checks 8 to 11 |
| 7 | Resources and configuration via IaC | Terraform, same configuration and state as M1 to M3 | Runbook |
| 8 | Update the design diagram | Below | - |
| 9 | PowerShell for gaps | Not needed for deployment; PowerShell validates (`Test-Milestone4.ps1`) | - |

## Architecture

The full design after M4. New in M4: both networks, peering, private endpoint, DNS links and the
Web App.

```mermaid
flowchart LR
  NET["Internet / laptop"] -. "HTTPS: 403 Forbidden" .-> FUNC
  NET -- "portal, Kudu (Entra ID)" --> WEB

  subgraph vnetW["vnet-web-sre-lab-eus-01 10.20.0.0/24"]
    WINT["snet-web-outbound 10.20.0.0/27<br/>delegated to App Service<br/>nsg-web-outbound-sre-lab-eus-01"]
  end
  subgraph vnetF["vnet-func-sre-lab-eus-01 10.10.0.0/24"]
    PE["snet-pe 10.10.0.0/27, nsg-pe-sre-lab-eus-01<br/>pe-func-sre-lab-eus-01<br/>private IP 10.10.0.x"]
  end

  WEB["Web App app-sre-lab-eus-01<br/>Windows B1, Kudu"] -- "outbound VNet integration" --> WINT
  WINT == "VNet peering<br/>peer-web-to-func / peer-func-to-web" ==> PE
  PE -- "private link (sites)" --> FUNC["Function App func-sre-lab-eus-01<br/>public network access disabled"]

  DNS[("privatelink.azurewebsites.net<br/>central lab zone<br/>A: func-sre-lab-eus-01, func-sre-lab-eus-01.scm")]
  PE -. "DNS zone group writes records" .-> DNS
  DNS -. "link-vnet-web-..." .- vnetW
  DNS -. "link-vnet-func-..." .- vnetF

  FUNC -- "Key Vault reference" --> KV["Key Vault<br/>kv-sre-lab-eus-01"]
  FUNC -- "host storage, package" --> ST["Storage<br/>stsrelabeus01"]
  FUNC -- "telemetry (Entra ID)" --> APPI["Application Insights"] --> LAW[("Log Analytics")]
  KV & ST -- "diagnostic settings" --> LAW

  classDef m4 fill:#e8f1fb,stroke:#2f6fb3
  class WEB,WINT,PE,DNS m4
```

### Address plan

| Network | Address space | Subnet | Prefix | Purpose |
|---|---|---|---|---|
| `vnet-func-sre-lab-eus-01` | 10.10.0.0/24 | `snet-pe` | 10.10.0.0/27 | Function App private endpoint |
| `vnet-web-sre-lab-eus-01` | 10.20.0.0/24 | `snet-web-outbound` | 10.20.0.0/27 | Web App outbound VNet integration (delegated to `Microsoft.Web/serverFarms`) |

The spaces do not overlap (peering requires that), and each /24 leaves room for more subnets. Both
are variables.

## How the private path works

When code on the Web App calls `https://func-sre-lab-eus-01.azurewebsites.net/api/health`:

1. **DNS.** The Web App's VNet integration makes it use its network's DNS (Azure DNS). The public
   record for the app is a CNAME to `func-sre-lab-eus-01.privatelink.azurewebsites.net`. Because
   the private zone of that name is linked to `vnet-web`, Azure DNS answers from the zone: the
   private endpoint's IP, `10.10.0.x`.
2. **Routing.** `10.10.0.x` is a private (RFC 1918) address, so App Service sends it into
   `snet-web-outbound`. Peering carries it to `vnet-func`.
3. **Private endpoint.** The endpoint's NIC in `snet-pe` hands the connection to the Function
   App over Private Link. TLS and the host name are unchanged, so no certificate or URL changes.

From the internet the same name resolves to the public IP, and App Service refuses the request
with 403 because public access is disabled. The scm (Kudu) site of the Function App is covered by
the same endpoint and is private too.

## Design decisions

| Decision | Choice | Reasoning | Alternative considered |
|---|---|---|---|
| Network layout | Two VNets with peering | Clearly separate networks (requirement 4), and the connection between them (peering + DNS) is the "right network configuration" of requirement 5. Same pattern as hub and spoke | One VNet with two subnets: fewer resources, but the separation is only a subnet boundary |
| Private DNS | The lab's central `privatelink.azurewebsites.net` zone | Central DNS with application teams plugging in is the usual enterprise model, and the lab provides the zone. Its resource group is set in the git-ignored tfvars; without it, Terraform creates the zone itself | Own zone in our resource group |
| Web App platform | Windows, B1 | Kudu on Windows has `nameresolver` and `tcpping` built in, plus `curl`. B1 is the smallest tier with VNet integration | Linux B1: cheaper, but a less clear-cut validation on screen |
| Web App routing | Route-all off | Only private traffic needs the VNet; the private endpoint IP is RFC 1918 and is routed through the integration either way. Internet traffic keeps App Service's own outbound path, so the subnet needs no NAT gateway | Route-all on: needs a NAT gateway (new subnets have no default outbound access) |
| Subnet outbound access | `default_outbound_access_enabled = false` on both subnets | Nothing in them needs the internet; explicit private subnets | Default outbound access (being retired by Azure) |
| NSGs | One per subnet, default rules, applied to private endpoint traffic too | Baseline control point; the default rules allow traffic between peered networks and deny inbound from the internet | No NSGs |
| Storage and Key Vault network access | Unchanged: public endpoints, identity-only | M4 asks for the Function App to be private. A default-Deny firewall on storage and Key Vault would break Terraform's package upload, the M3 demo and the M5 laptop script whenever the laptop's IP changes. Access already needs an Entra ID identity with a role or access policy, and shared keys are off. The Trivy exceptions are kept with this reasoning | Firewall with VNet integration and an IP allow-list; private endpoints for both (production path, see below) |

### Production path for storage and Key Vault

1. Private endpoints for storage (blob, queue, table, file) and Key Vault, with their
   `privatelink` zones linked to `vnet-func`.
2. Function App outbound VNet integration with route-all, plus a NAT gateway for internet egress
   (Application Insights).
3. Public network access off on storage and Key Vault.
4. Deployments from a self-hosted agent inside the network instead of a laptop.

## Validate with Development Tools (Kudu)

1. Portal > **app-sre-lab-eus-01** > **Development Tools** > **Advanced Tools** > **Go**. Kudu
   opens in a new tab, signed in with your Entra ID account (no publishing credentials exist).
2. **Debug console** > **CMD**, then run:

```text
nameresolver func-sre-lab-eus-01.azurewebsites.net
```
Expected: an alias through `func-sre-lab-eus-01.privatelink.azurewebsites.net` and an address of
`10.10.0.x`, the private endpoint, not a public IP.

```text
tcpping func-sre-lab-eus-01.azurewebsites.net:443
```
Expected: `Connected to func-sre-lab-eus-01.azurewebsites.net:443` and all attempts successful.

```text
curl -s https://func-sre-lab-eus-01.azurewebsites.net/api/health
```
Expected: `{"status":"healthy","checks":{"apiKey":"Resolved"}}` (formatted over several lines). The Function App answered over the
private path, and its Key Vault reference works.

```text
curl -s -o NUL -w "%{http_code}" https://func-sre-lab-eus-01.azurewebsites.net/api/protected
```
Expected: `401`. The app is reachable and still enforces the API key.

3. For contrast, open `https://func-sre-lab-eus-01.azurewebsites.net/api/health` in a browser on
   your laptop: **403 Forbidden**.

## Runbook

### Deploy

Add the central DNS zone's resource group to `envs/lab.tfvars`
(`private_dns_zone_resource_group_name`), then with the usual session setup:

```bash
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=m4.tfplan
terraform -chdir=infra/terraform apply m4.tfplan
```

Expected on top of M3: `Plan: 15 to add, 1 to change, 0 to destroy`. The change is the Function
App's public access. From this point the Function App answers only from the Web App's network.

### Validate

```bash
pwsh ./scripts/Test-Milestone4.ps1
```

| # | Check | Expected |
|---|---|---|
| 1 | Function App public network access | Disabled |
| 2 | Private endpoint | Approved; IP in `snet-pe` |
| 3 | Private DNS records | App and scm records point to the private IP |
| 4 | Zone links | Both networks linked |
| 5 | Peering | Connected in both directions |
| 6 | Web App outbound integration | `snet-web-outbound`, in a different network from the endpoint |
| 7 | From the internet | `/api/health` refused with 403 |
| 8 | Kudu `nameresolver` | Private IP |
| 9 | Kudu `tcpping :443` | Connected |
| 10 | Kudu `curl /api/health` | 200, API key `Resolved` |
| 11 | Kudu `curl /api/protected` (no key) | 401 |

Checks 8 to 11 run the walkthrough's commands through the Kudu API with your Entra ID login.

### Earlier milestones after M4

`Test-Milestone1.ps1` and `Test-Milestone2.ps1` detect that the Function App is private and send
their HTTP requests from the Web App through Kudu. For M1's "correct key returns 200" check the key
is written to a temporary file on the Web App and passed to curl from there, so it never appears on
a command line; the file is deleted right after (the same method as the M5 on-demand run).
`Test-Milestone3.ps1` is unaffected (storage stays reachable).

### Tear down

Covered by the M1 `terraform destroy`. The records and links in the central DNS zone are removed
with the private endpoint and the networks; the zone itself is not managed here.

## Live-demo risks

| Risk | Mitigation |
|---|---|
| The Function App is briefly unreachable while public access is turned off and the endpoint is created | Expected during the apply; check 10 retries for up to 5 minutes |
| A cached public DNS answer on the Web App right after the apply | Resolves within minutes; re-run `nameresolver` |
| The first Kudu call after the apply is slow (scm site starting) | The script waits up to 2 minutes per Kudu call |
| Someone else's link or record in the shared zone | Records are named after our globally unique app names; links are named after our networks |
