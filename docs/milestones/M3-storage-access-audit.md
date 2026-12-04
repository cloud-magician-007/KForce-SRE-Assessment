# M3: Storage access audit

KQL that shows who or what has been accessing blobs and file shares on the storage account, used
to troubleshoot access problems. Blob and file service logs from `stsrelabeus01` go to the M2 Log
Analytics workspace. Four queries answer the usual support questions: who is accessing this
account, what did they do, what failed and why, and who touched this particular object.

## Requirements traceability

| # | Requirement | Implementation | Verified by |
|---|---|---|---|
| 1 | KQL showing who or what accessed blobs and file shares on the storage account | Four queries in [queries/storage/](../../queries/storage/), deployed to the query pack `pack-sre-lab-eus-01` | Checks 3, 5 to 9 |
| - | Goal: audit access to demonstrate troubleshooting | Blob and file access logs ([storage_audit.tf](../../infra/terraform/storage_audit.tf)); a demo script that produces normal access and deliberate failures | Checks 2, 5, 6 |
| - | Prerequisite: a file share to audit | File share `audit-demo`, accessed with Entra ID (shared keys stay disabled) | Checks 1, 4 |

## Architecture

The M2 design with storage access logging added. New in M3: the audit container and file share,
the two diagnostic settings, and the query pack.

```mermaid
flowchart LR
  USER["Person (Entra ID user)<br/>Invoke-StorageAccessDemo.ps1"] -- "blob and file read, write, delete<br/>(Entra ID token)" --> ST
  FUNC["Function App<br/>func-sre-lab-eus-01"] -. "runs as" .-> ID["User-assigned identity<br/>id-sre-lab-eus-01"]
  FUNC -- "host leases, code package<br/>(Entra ID token)" --> ST
  subgraph ST["Storage account stsrelabeus01 (shared keys disabled)"]
    BLOB["Blob service<br/>function-packages, azure-webjobs-*<br/>audit-demo"]
    FILE["File service<br/>share audit-demo"]
  end
  BLOB -- "diagnostic setting<br/>StorageRead, StorageWrite, StorageDelete" --> LAW
  FILE -- "diagnostic setting<br/>StorageRead, StorageWrite, StorageDelete" --> LAW
  LAW[("Log Analytics<br/>log-sre-lab-eus-01<br/>StorageBlobLogs, StorageFileLogs")]
  QP["Query pack<br/>pack-sre-lab-eus-01<br/>4 storage access queries"] -. "run against" .-> LAW
  REPO["queries/storage/*.kql"] -- "deployed by Terraform" --> QP

  classDef m3 fill:#e8f1fb,stroke:#2f6fb3
  class FILE,QP,REPO m3
```

The Function App, Key Vault and Application Insights from M1 and M2 are unchanged and left out of
this diagram for readability.

## Design decisions

| Decision | Choice | Reasoning | Alternative considered |
|---|---|---|---|
| Which storage account | The existing account `stsrelabeus01` | The requirement names "the storage account". The Function App's managed identity already uses it, so the logs show a real "what" (an app identity) next to a "who" (a person) | A separate data account: less log noise, but adds a resource and has no real application traffic |
| File share access | Entra ID over REST with *Storage File Data Privileged Contributor* | Keeps the M1 control (shared keys disabled). The logs carry the caller's real identity; key-based access would only show "AccountKey" | Re-enabling shared keys for SMB: undoes M1 and removes the "who" from the logs |
| Demo traffic | Normal access plus deliberate failures | Troubleshooting needs failures to investigate. The demo produces two kinds: not found (404) and a request refused because it is missing a required header | Successful access only |
| Query delivery | `.kql` files in the repo, deployed by Terraform to a query pack | The files are reviewed like code; the portal shows the same queries under **Queries**, so nothing is copied by hand | Files only: copy-paste during the demo |
| Log categories | `StorageRead`, `StorageWrite`, `StorageDelete` on the blob and file services | Every data-plane request. Queue and table logs are not needed for this requirement | `allLogs`: same today, but could include categories added later |
| Lookback | 24 hours (7 days for object history) | Recent activity for support questions; object history looks further back. Each query sets it in a `let` line at the top | - |

## Queries

All four read `StorageBlobLogs` and `StorageFileLogs` together, label each row `Blob` or `File`,
and identify the caller the same way:

| `CallerType` | `Caller` shows | Example |
|---|---|---|
| User | User principal name (`RequesterUpn`) | A person using the portal, Azure CLI or the demo script |
| Application or managed identity | Application (client) ID (`RequesterAppId`) | The Function App's identity `id-sre-lab-eus-01` |
| Azure service (trusted access) | `-` | Azure itself reading container or share properties (for example after a deployment) |
| Anonymous | `-` | Public access (not possible here: blob public access is disabled) |
| Other (AccountKey / SAS) | `-` | Key or SAS access (not possible here: shared keys are disabled) |

Each query also builds a `Path` column (`/account/container-or-share/name`). Blob logs carry the
path in `ObjectKey`, but file requests over REST log only the account there, so for those the path
is taken from `Uri`. Filtering on `ObjectKey` alone would miss file activity.

To turn a client ID into a name: `az identity list --query "[?clientId=='<id>'].name"` for managed
identities, or `az ad sp show --id <id> --query displayName` for apps.

### 1. Who or what accessed blobs and files: [access-summary.kql](../../queries/storage/access-summary.kql)

*"Who is using this storage account, how, and is anything failing?"* One row per caller and
service, with authentication type, IP addresses, operations, request and failure counts, and first
and last seen. Expect three groups: you (User), the Function App identity (Application or managed
identity, blob only, many lease and package reads), and any other admin who browsed the account.

### 2. Request timeline: [access-timeline.kql](../../queries/storage/access-timeline.kql)

*"What exactly did this caller do, and when?"* Every request, newest first, with path, status,
user agent and correlation ID. Set `callerFilter` at the top to a user name, client ID or IP
address. The demo script sends the user agent `StorageAccessDemo/1.0`.

### 3. Failed requests: [failed-access.kql](../../queries/storage/failed-access.kql)

*"Who is being refused, and why?"* Failures grouped by caller, operation and reason
(`StatusText`). Typical reasons:

| `StatusText` | Meaning | Usual fix |
|---|---|---|
| `AuthorizationPermissionMismatch` | Authenticated, but the identity lacks a data role | Grant the right *Storage ... Data* role at the right scope |
| `BlobNotFound`, `ResourceNotFound` | The object does not exist | Check the path; check whether it was deleted (object history) |
| `MissingRequiredHeader` | The client left out a required header, for example the file request intent that Entra ID access to file data needs | Fix the client or SDK configuration |
| `KeyBasedAuthenticationNotPermitted` | A client used an account key; keys are disabled | Move the client to Entra ID |
| `LeaseAlreadyPresent`, `LeaseIdMissing` (409/412) | Normal for the Functions host: instances compete for leases | None; expected background noise |

### 4. History of one blob or file: [object-history.kql](../../queries/storage/object-history.kql)

*"Who created, read, changed or deleted this file?"* Set `objectName` to the file or blob name, or
part of its path. Results are oldest first, so the story reads top to bottom.

## Troubleshooting walkthrough (demo)

1. Run the demo script; it prints a run ID such as `run-20261203-221500`.
2. **access-summary**: your user name appears for both Blob and File, next to the Function App's
   client ID for Blob. That answers "who or what".
3. **failed-access**: your user name with `BlobNotFound`, `ResourceNotFound` and
   `MissingRequiredHeader` (the refused file request), each with operation, IP and time.
4. **object-history** with `objectName` set to the run ID: the full life of the demo blob and file
   (create, read, delete) and the failed attempts, in order.
5. **access-timeline** with `callerFilter` set to the Function App's client ID: what the
   application does in the background (leases, package reads).

## Runbook

### Deploy

Same session setup as M1 (`AZURE_CONFIG_DIR` and `TF_VAR_api_key`), then:

```bash
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=m3.tfplan
terraform -chdir=infra/terraform apply m3.tfplan
```

Expected on top of M2: `Plan: 10 to add, 0 to change, 0 to destroy` (container, share, role
assignment, two diagnostic settings, query pack and four queries).

### Generate access and validate

```bash
pwsh ./scripts/Test-Milestone3.ps1
```

The script runs `Invoke-StorageAccessDemo.ps1` first, then waits for the run to appear in Log
Analytics. To generate access on its own: `pwsh ./scripts/Invoke-StorageAccessDemo.ps1`.

| # | Check | Expected |
|---|---|---|
| 1 | Audit container and file share | Both exist |
| 2 | Blob and file diagnostic settings | `StorageRead`, `StorageWrite`, `StorageDelete` to the workspace |
| 3 | Query pack | The four storage access queries |
| 4 | Shared-key access | Still disabled |
| 5 | object-history | The demo's blob and file operations |
| 6 | failed-access | The demo's deliberate failures, blob and file |
| 7 | access-summary | The signed-in user, on blobs and files |
| 8 | access-summary | The Function App identity, on blobs |
| 9 | access-timeline | The demo's requests, filtered by the signed-in user |

Storage logs usually arrive within 5 minutes. The first logs after a new diagnostic setting can
take up to an hour; if checks 5 to 9 time out on the first run, re-check the same run later with
`pwsh ./scripts/Test-Milestone3.ps1 -SkipDemo -RunId <run ID>`. User names are not printed.

### Run the queries in the portal

**log-sre-lab-eus-01 > Logs > Queries**, category **Audit**: the four "Storage access" queries.
Opening **Logs** from the storage account shows them too. If they are not listed, select the
query pack `pack-sre-lab-eus-01` in the Queries pane.

### Tear down

Covered by the M1 `terraform destroy`.

## Live-demo risks

| Risk | Mitigation |
|---|---|
| First storage logs take up to an hour after the diagnostic settings are created | Deploy and run the demo well before presenting; later runs arrive within minutes |
| Anonymous requests that fail are not logged by Azure Storage | The demo's failures are authenticated requests, which are always logged |
| The Function App's lease traffic dominates the timeline | Use `callerFilter`, or the summary query first |
| Network restrictions on storage | M4 keeps storage on its public endpoint (identity-only), so the demo and the M5 laptop script keep working; see the M4 design decisions |
