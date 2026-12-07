# M1: Function App with secure configuration

A PowerShell Function App whose `API_KEY` setting is a Key Vault reference. The secret lives only in
Key Vault, the app reads it with a managed identity granted through a vault access policy, and no
keys, connection strings or secret values exist in code, app settings or Terraform state.

## Requirements traceability

| # | Requirement | Implementation | Verified by |
|---|---|---|---|
| 1 | Function App | `func-sre-lab-eus-01`, PowerShell 7.4 on an Elastic Premium EP1 plan ([function_app.tf](../../infra/terraform/function_app.tf)) | Check 1 |
| 2 | Storage account | `stsrelabeus01`, shared-key access disabled, used by the Functions host and for the code package ([storage.tf](../../infra/terraform/storage.tf)) | Check 6 |
| 3 | Key Vault | `kv-sre-lab-eus-01`, standard SKU, soft delete ([key_vault.tf](../../infra/terraform/key_vault.tf)) | Check 5 |
| 4 | Secret `API-KEY` with the supplied value | `azurerm_key_vault_secret` with a write-only value supplied at deploy time | Checks 1, 4, 7 |
| 5 | Vault access policy | Access-policy permission model; the app identity has `Get` on secrets only | Check 5 |
| 6 | App setting references the secret | `API_KEY = @Microsoft.KeyVault(VaultName=...;SecretName=API-KEY)` | Checks 2, 3 |
| 7 | Validate the app works | `/api/health` and `/api/protected` ([src/functions](../../src/functions)) | Checks 1, 4 |
| 8 | Infrastructure as code | Terraform: one `apply` deploys the infrastructure and the code | Runbook |
| 9 | Design diagram | Below | - |
| 10 | PowerShell for gaps | Not needed for deployment; [Test-Milestone1.ps1](../../scripts/Test-Milestone1.ps1) automates validation | - |

## Architecture

```mermaid
flowchart LR
  DEP["Deployer<br/>terraform apply"]
  CLIENT["Client<br/>curl / browser"]
  subgraph rg["Resource group"]
    ID["User-assigned identity<br/>id-sre-lab-eus-01"]
    PLAN["App Service plan<br/>asp-sre-lab-eus-01 (EP1)"]
    FUNC["Function App<br/>func-sre-lab-eus-01"]
    KV["Key Vault kv-sre-lab-eus-01<br/>secret API-KEY"]
    ST["Storage stsrelabeus01<br/>host storage + function package"]
  end
  DEP -- "secret value (write-only)" --> KV
  DEP -- "function package" --> ST
  PLAN --- FUNC
  FUNC -. "runs as" .-> ID
  ID -- "access policy: secrets Get" --> KV
  ID -- "Blob Data Owner, Queue/Table Data Contributor" --> ST
  CLIENT -- "GET /api/health, /api/protected" --> FUNC
```

How the secret reaches the code:

```mermaid
sequenceDiagram
  participant TF as Terraform
  participant KV as Key Vault
  participant AS as App Service
  participant FN as PowerShell function
  TF->>KV: set API-KEY (write-only, not stored in state)
  TF->>AS: app setting API_KEY = @Microsoft.KeyVault(...)
  AS->>KV: get secret as the user-assigned identity
  KV-->>AS: value (access policy allows Get)
  AS->>FN: $env:API_KEY = value
  FN-->>FN: compare x-api-key header (fixed-time)
```

## Design decisions

| Decision | Choice | Reasoning | Alternative considered |
|---|---|---|---|
| Hosting plan | Elastic Premium EP1, Windows | M4 needs a private endpoint and VNet integration; M5 needs `WEBSITE_TIME_ZONE` for a local-time schedule, which Linux Consumption and Flex Consumption do not support | Flex Consumption: cheaper, but the M5 schedule would have to be written in UTC and shift with daylight saving |
| Identity | User-assigned managed identity | It exists before the app, so its vault access policy and storage roles are in place on the app's first start and the Key Vault reference resolves immediately | System-assigned: one resource fewer, but created with the app, so the reference can fail until the policy is applied and the app restarts |
| Storage authentication | Managed identity, shared keys disabled | No long-lived secret anywhere. The Azure Files content share needs an account key, so the app runs from a package instead | Connection string in app settings or in Key Vault |
| Code deployment | Terraform zips `src/functions`, uploads it to blob storage, and sets `WEBSITE_RUN_FROM_PACKAGE`; the app reads the blob with its identity | One `apply` deploys infrastructure and code. A content-addressed blob name redeploys only when the code changes. It keeps working when M4 makes the app private | `func azure functionapp publish`: a separate manual step that needs the content share and cannot reach a private app |
| Key Vault permission model | Access policies | Required by the assessment | Azure RBAC, which Microsoft now recommends for new vaults |
| Secret in Terraform | Write-only `value_wo`, ephemeral variable | The value is sent to Key Vault but never written to state or plan files | `value`: stored in plain text in state |

## Security controls

- HTTPS only, TLS 1.2 minimum, FTP disabled, basic-auth publishing (FTP and Web Deploy) disabled.
- No secrets in code, app settings or state; the app setting holds only the reference.
- Least privilege: the app identity has `Get` on secrets; the deployer has the secret permissions
  Terraform needs (`Get, List, Set, Delete, Recover`) and Storage Blob Data Contributor on the
  workload account only.
- The `x-api-key` comparison is fixed-time (SHA-256 then `FixedTimeEquals`), and responses never
  echo the key.
- Key Vault soft delete (7 days); purge protection is a variable, off while iterating and on for
  the final deployment.
- App Service health check on `/api/health`: an instance that cannot read its secret is taken out
  of rotation.

Accepted risk: Key Vault and Storage are reachable on their public endpoints, authenticated by
identity only. Without VNet integration the Function App cannot reach them behind a default-deny
firewall, because App Service is not a trusted service. The two Trivy exceptions are recorded at
the resources. M4 reviewed this and kept it, with the reasoning and the production path in the
[M4 design decisions](M4-network-isolation.md#design-decisions).

## Runbook

### Prerequisites

- Phase 0 done: state backend created and `infra/terraform/backend.hcl` present (see the
  [README](../../README.md#quick-start)).
- `infra/terraform/envs/lab.tfvars` filled in from the example, including any tags Azure Policy
  requires.
- Signed in with the Azure CLI as an identity that can create role assignments in the resource group.

### Deploy

```bash
export AZURE_CONFIG_DIR="$HOME/.azure-assessment"
# Enter the secret without echoing it or saving it in shell history (zsh syntax)
read -rs "TF_VAR_api_key?API-KEY value: "; export TF_VAR_api_key; echo

terraform -chdir=infra/terraform init -backend-config=backend.hcl
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=m1.tfplan
terraform -chdir=infra/terraform apply m1.tfplan
```

Expected: `Plan: 15 to add, 0 to change, 0 to destroy`, then `Apply complete! Resources: 15 added`
in about 5 to 8 minutes. The outputs include `health_url` and `protected_url`.

### Validate

```bash
pwsh ./scripts/Test-Milestone1.ps1
```

| # | Check | Expected |
|---|---|---|
| 1 | `GET /api/health` | `200 {"status":"healthy","checks":{"apiKey":"Resolved"}}` |
| 2 | App Service status of the `API_KEY` reference | `Resolved` |
| 3 | `API_KEY` app setting value | Starts with `@Microsoft.KeyVault(`, never the secret |
| 4 | `GET /api/protected` | `200` with the correct `x-api-key`, `401` with a wrong or missing key |
| 5 | Vault access policy for the app identity | Secrets `Get` only, no key or certificate permissions |
| 6 | Storage `allowSharedKeyAccess` | `false` |
| 7 | API-KEY value in Terraform state | Not found |

Manual equivalents: in the portal, the Function App's **Settings > Environment variables** page
shows `API_KEY` with source **Key vault** and a green status; `curl -i <health_url>` returns 200.

### Rotate the secret

Increase `api_key_version` (for example `-var api_key_version=2`), supply the new value in
`TF_VAR_api_key`, and apply. The reference is versionless, so App Service picks up the new value
within 24 hours, or immediately after the app restarts.

### Tear down

```bash
terraform -chdir=infra/terraform destroy -var-file=envs/lab.tfvars
```

`TF_VAR_api_key` must still be set (any value works for destroy). The state storage account is not
managed by Terraform and is not affected.

The Key Vault stays soft-deleted for 7 days and keeps its name reserved. Purging it needs
subscription-scope rights, which the lab identity does not have.

### Redeploy after a tear down

```bash
pwsh ./infra/bootstrap/Restore-KeyVault.ps1    # add -WhatIf to preview
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=tfplan
terraform -chdir=infra/terraform apply tfplan
```

The provider can recover a soft-deleted vault by itself, but it first reads the deleted vault at
subscription scope, so with resource-group-only rights the apply fails. The script recovers the
vault with a request scoped to the resource group and imports it into state. When there is nothing
to recover, it changes nothing. Terraform then recreates the access policies and recovers the
API-KEY secret.

## Live-demo risks

| Risk | Mitigation |
|---|---|
| A globally unique name is taken | Check names beforehand; set `instance = "02"` to move all names |
| A new role assignment has not propagated, so the package upload returns 403 | Terraform waits 60 s after creating role assignments; if it still fails, run plan and apply again |
| The Key Vault name is held by a soft-deleted vault | Run `infra/bootstrap/Restore-KeyVault.ps1` before apply; otherwise bump `instance` |
| EP1 plan creation is slow | 2 to 5 minutes is normal; nothing to do but wait |
| Cold start on the first request | `Test-Milestone1.ps1` retries `/api/health` for up to 5 minutes |
