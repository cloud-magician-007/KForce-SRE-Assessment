# Azure Functions Platform: SRE Assessment

Infrastructure as code for a secure, monitored and network-isolated Azure Function App, delivered
in five milestones and deployed with Terraform into a single pre-provisioned resource group.

| # | Milestone | Outcome | Status | Docs |
|---|---|---|---|---|
| M1 | Function App with secure configuration | Function App, Storage and Key Vault (access-policy model); `API-KEY` consumed through a Key Vault reference | Done | [M1](docs/milestones/M1-function-app-keyvault.md) |
| M2 | Monitoring | Application Insights on a Log Analytics workspace, wired to the Function App | Done | [M2](docs/milestones/M2-monitoring.md) |
| M3 | Storage access audit | KQL that shows who or what accessed blobs and file shares | Done | [M3](docs/milestones/M3-storage-access-audit.md) |
| M4 | Network isolation | Function App reachable only through a private endpoint; a Web App on a separate network reaches it privately | Done | [M4](docs/milestones/M4-network-isolation.md) |
| M5 | Scheduled PowerShell | One script, run from a laptop or by a timer function, writes a random 20-digit number to storage (Mon/Wed/Fri, every 6 h at :30) | Done | [M5](docs/milestones/M5-scheduled-random-number.md) |

## Architecture

The deployed design after all five milestones: every resource and how it connects. Each milestone
document shows its own stage in more detail.

```mermaid
flowchart LR
  OPS["Operator laptop<br/>Terraform, Azure CLI, scripts<br/>(Entra ID)"]
  NET["Internet"]
  DNS[("privatelink.azurewebsites.net<br/>central zone, records for the app and scm site")]

  subgraph rg["Resource group"]
    ID["Managed identity<br/>id-sre-lab-eus-01"]
    FUNC["Function App func-sre-lab-eus-01<br/>plan asp-sre-lab-eus-01 (EP1)<br/>health, protected, random-number timer<br/>public network access disabled"]
    KV["Key Vault kv-sre-lab-eus-01<br/>secret API-KEY, access policies"]
    ST["Storage stsrelabeus01, shared keys disabled<br/>code package, host storage,<br/>audit-demo container and share, random-numbers"]
    APPI["Application Insights<br/>appi-sre-lab-eus-01"]
    LAW[("Log Analytics<br/>log-sre-lab-eus-01")]
    QP["Query pack pack-sre-lab-eus-01<br/>storage access KQL"]
    WEB["Web App app-sre-lab-eus-01<br/>plan asp-web-sre-lab-eus-01 (B1)<br/>Kudu development tools"]
    subgraph vnetW["vnet-web-sre-lab-eus-01 10.20.0.0/24"]
      WINT["snet-web-outbound<br/>nsg-web-outbound-sre-lab-eus-01"]
    end
    subgraph vnetF["vnet-func-sre-lab-eus-01 10.10.0.0/24"]
      PE["snet-pe, nsg-pe-sre-lab-eus-01<br/>private endpoint pe-func-sre-lab-eus-01"]
    end
  end

  NET -. "HTTPS refused (403)" .-> FUNC
  OPS -- "Kudu console" --> WEB
  WEB -- "outbound VNet integration" --> WINT
  WINT == "VNet peering" ==> PE
  PE -- "private link" --> FUNC
  DNS -. "linked" .- vnetW
  DNS -. "linked" .- vnetF

  FUNC -. "runs as" .-> ID
  ID -- "Key Vault reference (secrets Get)" --> KV
  ID -- "host, package, timer files (data roles)" --> ST
  ID -- "telemetry (Monitoring Metrics Publisher)" --> APPI
  APPI --> LAW
  FUNC & KV & ST -- "diagnostic settings" --> LAW
  QP -. "runs against" .-> LAW

  OPS -- "API-KEY value (write-only)" --> KV
  OPS -- "package upload, M3 demo, M5 laptop script" --> ST
```

| Milestone | Adds |
|---|---|
| M1 | Function App and plan, managed identity, Key Vault, storage |
| M2 | Application Insights, Log Analytics, diagnostic settings |
| M3 | Storage access logs, audit container and share, query pack |
| M4 | Both networks, peering, private endpoint, DNS links, Web App |
| M5 | Timer function and the random-numbers container |

## Repository layout

```text
infra/
  bootstrap/                     State backend (one-time) and Key Vault recovery before a redeploy (PowerShell)
  terraform/                     Root module: one configuration, one state
    envs/*.tfvars.example        Per-environment inputs (real .tfvars files are git-ignored)
src/functions/                   PowerShell Function App code (deployed by Terraform as a run-from-package zip)
queries/storage/                 KQL for storage access auditing (deployed by Terraform to a query pack)
scripts/
  Test-LabAccess.ps1             Read-only check of permissions, policy, providers and SKUs in the target resource group
  Test-Milestone1.ps1            Automated validation of the M1 deployment
  Test-Milestone2.ps1            Automated validation of the M2 deployment (KQL against Log Analytics)
  Invoke-StorageAccessDemo.ps1   Generates blob and file share access (including failures) for the M3 queries
  Test-Milestone3.ps1            Automated validation of the M3 deployment and queries
  Test-Milestone4.ps1            Automated validation of the M4 deployment (private access proven from the Web App's Kudu)
  New-RandomNumberFile.ps1       Writes a file with a random 20-digit number to storage from this machine (M5)
  Test-Milestone5.ps1            Automated validation of the M5 deployment (laptop run, schedule, on-demand timer run)
  ci/                            Checks shared by pre-commit and CI
  modules/AzAccess/              Shared PowerShell helpers
tests/unit/                      Pester unit tests (no Azure access needed)
docs/decisions/                  Architecture decision records
docs/milestones/                 Per-milestone design, runbook and validation
.github/workflows/ci.yml         Secret scan, Terraform checks, Trivy, PSScriptAnalyzer, Pester
```

## Prerequisites

| Tool | Version | Purpose |
|---|---|---|
| Terraform | 1.17.3 | Infrastructure as code |
| TFLint | 0.66.0 (azurerm ruleset 0.33.0) | Terraform linting |
| Azure CLI | 2.94.0 | Sign-in, bootstrap and validation scripts |
| PowerShell | 7.6 LTS | Scripts and Function App runtime language |
| Azure Functions Core Tools | 4.17.0 | Running functions locally |
| gitleaks | 8.30.1 | Secret scanning |
| pre-commit | 4.7.0 | Local hooks |
| Pester / PSScriptAnalyzer | 6.2.0 / 1.25.0 | PowerShell tests and linting |

CI pins the same versions, so local checks and CI give the same results.

Azure access: an existing resource group and an identity with **Owner** on it (or Contributor plus
Role Based Access Control Administrator), because the deployment creates role assignments for the
managed identity and the deployer. To use a central private DNS zone (M4), the identity also needs
Private DNS Zone Contributor on that zone.
`scripts/Test-LabAccess.ps1` reports exactly what the identity can do and what that implies for the design.

## Quick start

```bash
# 1. Sign in (a dedicated config directory keeps this login separate from any other Azure account)
export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
az login --tenant <tenant-domain>

# 2. Check what the identity can do in the resource group (read-only)
pwsh ./scripts/Test-LabAccess.ps1 -ResourceGroupName <resource-group>

# 3. Create the Terraform state backend (idempotent; add -WhatIf to preview)
pwsh ./infra/bootstrap/New-TerraformStateBackend.ps1 -ResourceGroupName <resource-group>

# 4. Configure inputs
cp infra/terraform/envs/lab.tfvars.example infra/terraform/envs/lab.tfvars   # then edit

# 5. Deploy
terraform -chdir=infra/terraform init -backend-config=backend.hcl
terraform -chdir=infra/terraform plan  -var-file=envs/lab.tfvars -out=tfplan
terraform -chdir=infra/terraform apply tfplan
```

Redeploying after `terraform destroy`: run `pwsh ./infra/bootstrap/Restore-KeyVault.ps1` before
step 5. It recovers the soft-deleted Key Vault with resource-group rights only (see
[M1 runbook](docs/milestones/M1-function-app-keyvault.md#redeploy-after-a-tear-down)). A full
deployment creates 46 resources, or 45 when the vault was recovered and imported.

## Naming

Resources follow the Cloud Adoption Framework pattern `<type>-<workload>-<environment>-<region>-<instance>`.
With the defaults (`sre`, `lab`, East US, `01`):

| Resource | Name |
|---|---|
| Terraform state storage (bootstrap) | `sttfstatesrelabeus01` |
| Storage account | `stsrelabeus01` |
| Key Vault | `kv-sre-lab-eus-01` |
| Function App | `func-sre-lab-eus-01` |
| Web App | `app-sre-lab-eus-01` |

Storage accounts, Key Vaults and App Service apps need globally unique names. If one is taken by
someone else, set `instance = "02"`. A Key Vault name held by this deployment's own soft-deleted
vault is recovered by `infra/bootstrap/Restore-KeyVault.ps1`.

## Security practices

- **No secrets in git.** Secret values are supplied at deploy time. gitleaks runs on every commit
  and in CI with extra rules for Azure storage keys, subscription IDs and Entra user names.
- **No environment identifiers in git.** Subscription, tenant, resource group and backend settings
  live in git-ignored `*.tfvars` and `backend.hcl` files; only `*.example` templates are committed.
- **Remote, versioned state** in a storage account with HTTPS only, TLS 1.2, no anonymous access,
  blob versioning and soft delete.
- **Least privilege.** The configuration needs rights on a single resource group only (no
  subscription-scope permissions) and registers no resource providers. Workloads authenticate with managed identities.

## Development workflow

- Long-lived branches `dev` -> `test` -> `stage` -> `main`, promoted through pull requests with merge commits.
- Work happens on `feature/<milestone>-<topic>` branches cut from `dev`.
- `pre-commit install` once per clone; `pre-commit run --all-files` runs every local check.
- CI runs on every pull request and never signs in to Azure.

## Decision records

- [ADR-001: Terraform for infrastructure as code](docs/decisions/ADR-001-iac-tool.md)
- [ADR-002: Terraform state backend](docs/decisions/ADR-002-terraform-state.md)
- [ADR-003: Branching and promotion](docs/decisions/ADR-003-branching.md)
