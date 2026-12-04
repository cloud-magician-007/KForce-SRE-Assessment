# M2: Monitoring

Application Insights on a Log Analytics workspace, connected to the M1 Function App. Telemetry is
sent with the app's managed identity (Entra ID); the instrumentation key alone cannot write data.
Platform logs from the Function App and the Key Vault land in the same workspace, so one KQL query
can follow a request from the HTTP call to the secret read behind it.

## Requirements traceability

| # | Requirement | Implementation | Verified by |
|---|---|---|---|
| 1 | Application Insights | `appi-sre-lab-eus-01`, workspace-based, local authentication disabled ([monitoring.tf](../../infra/terraform/monitoring.tf)) | Checks 1, 2 |
| 2 | Log Analytics | `log-sre-lab-eus-01`, PerGB2018, 30-day retention, local authentication disabled | Checks 1, 5 |
| 3 | Function App uses Application Insights | `APPLICATIONINSIGHTS_CONNECTION_STRING` plus `APPLICATIONINSIGHTS_AUTHENTICATION_STRING` (Entra ID) and the Monitoring Metrics Publisher role ([function_app.tf](../../infra/terraform/function_app.tf)) | Checks 3, 4, 6, 7 |
| 4 | Infrastructure as code | Terraform, same configuration and state as M1 | Runbook |
| 5 | Design diagram | Below | - |
| - | Platform logs (added) | Diagnostic settings: Function App `FunctionAppLogs`, `AppServiceAuditLogs`; Key Vault `AuditEvent` | Checks 5, 8, 9 |

## Architecture

The M1 design with monitoring added. New in M2: Application Insights, Log Analytics and the
links into them.

```mermaid
flowchart LR
  CLIENT["Client"] -- "GET /api/health<br/>GET /api/protected" --> FUNC
  subgraph rg["Resource group"]
    FUNC["Function App<br/>func-sre-lab-eus-01<br/>(EP1 plan)"]
    ID["User-assigned identity<br/>id-sre-lab-eus-01"]
    KV["Key Vault<br/>kv-sre-lab-eus-01<br/>secret API-KEY"]
    ST["Storage account<br/>stsrelabeus01<br/>(host storage, code package)"]
    APPI["Application Insights<br/>appi-sre-lab-eus-01<br/>(local auth disabled)"]
    LAW[("Log Analytics<br/>log-sre-lab-eus-01<br/>30-day retention")]
  end
  FUNC -. "runs as" .-> ID
  FUNC -- "API_KEY Key Vault reference<br/>(access policy: Get)" --> KV
  FUNC -- "AzureWebJobsStorage, package<br/>(Entra ID, data roles)" --> ST
  FUNC -- "requests, traces, exceptions<br/>(Entra ID token)" --> APPI
  ID -- "Monitoring Metrics Publisher" --> APPI
  APPI -- "AppRequests, AppTraces, ..." --> LAW
  FUNC -- "diagnostic setting<br/>FunctionAppLogs, AppServiceAuditLogs" --> LAW
  KV -- "diagnostic setting<br/>AZKVAuditLogs" --> LAW

  classDef m2 fill:#e8f1fb,stroke:#2f6fb3
  class APPI,LAW m2
```

## Design decisions

| Decision | Choice | Reasoning | Alternative considered |
|---|---|---|---|
| Telemetry authentication | Entra ID only: local auth disabled on Application Insights; the app identity has Monitoring Metrics Publisher | The connection string contains an instrumentation key that anyone could use to send fake telemetry. With local auth off, only the authenticated identity can write. Same no-keys principle as M1 | Connection string only: simpler, but the key is effectively a write credential |
| Application Insights mode | Workspace-based | Classic Application Insights is retired; workspace-based keeps app telemetry and platform logs in one place for KQL | - |
| Platform logs in M2 | Function App (`FunctionAppLogs`, `AppServiceAuditLogs`) and Key Vault (`AuditEvent`) | Key Vault audit shows every read of `API-KEY`, including the app's reference resolution. Storage logs are added in M3 with the queries that use them | Storage logs now: would mix M3 prerequisites into M2 |
| Log table type | Resource-specific | Typed tables (`FunctionAppLogs`, `AZKVAuditLogs`) are simpler to query and cheaper than the shared `AzureDiagnostics` table. Key Vault needs `Dedicated` set explicitly; App Service (and Storage in M3) always write to their own tables, and setting it there causes permanent drift | `AzureDiagnostics` |
| Retention | 30 days | Within the included interactive retention; enough for a lab | 90 days for a production baseline |
| Sampling | Adaptive sampling on, requests excluded (`host.json`) | Every request is counted exactly; high-volume traces are sampled to control cost | No sampling: higher ingestion cost under load |
| Alerting | Not included | Not required by the assessment. Suggested next step below | - |

Also in this change: the function package blob uses `create_before_destroy`, so a code deploy
uploads the new package and repoints the app before deleting the package it is running from.

## Useful queries

Run in the Log Analytics workspace (**Logs**). Application Insights data is in the `App*` tables.

```kusto
// Requests per function, last hour
AppRequests
| where TimeGenerated > ago(1h)
| summarize requests = count(), failures = countif(Success == false), p95_ms = percentile(DurationMs, 95) by Name
```

```kusto
// Who or what read the API-KEY secret
AZKVAuditLogs
| where TimeGenerated > ago(1d)
| where OperationName == "SecretGet"
| project TimeGenerated, CallerIpAddress, Identity = tostring(Identity), ResultSignature, RequestUri
```

```kusto
// Function host and worker logs, warnings and above
FunctionAppLogs
| where TimeGenerated > ago(1h)
| where Level in ("Warning", "Error")
| project TimeGenerated, FunctionName, Level, Message
```

## Runbook

### Deploy

Same session setup as M1 (`AZURE_CONFIG_DIR` and `TF_VAR_api_key`), then:

```bash
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=m2.tfplan
terraform -chdir=infra/terraform apply m2.tfplan
```

Expected on top of M1: `Plan: 7 to add, 1 to change, 2 to destroy`. The two replacements are the
function package blob (new hash, because `host.json` changed) and the role-propagation wait. On a
fresh deployment, M1 and M2 together are 22 resources.

### Validate

```bash
pwsh ./scripts/Test-Milestone2.ps1
```

| # | Check | Expected |
|---|---|---|
| 1 | Application Insights workspace link | This deployment's workspace |
| 2 | Application Insights `DisableLocalAuth` | `true` |
| 3 | Function App telemetry settings | Connection string plus `Authorization=AAD` |
| 4 | App identity role on Application Insights | Monitoring Metrics Publisher |
| 5 | Diagnostic settings | `FunctionAppLogs` and Key Vault `AuditEvent` to the workspace |
| 6 | `AppRequests` | The script's probe requests, matched by trace ID |
| 7 | `AppTraces` | `health: apiKey=Resolved` traces from those same requests |
| 8 | `FunctionAppLogs` | Rows from the last hour |
| 9 | `AZKVAuditLogs` | `SecretGet` events: the app resolving its Key Vault reference, or a deployer read such as `terraform plan` |

The probe requests send a W3C `traceparent` header with a new trace ID. The Functions host uses it
as the `OperationId` of the request and of every trace written while handling it, so checks 6 and 7
find exactly the script's requests and show that requests and traces are correlated.

Application telemetry arrives in 2 to 5 minutes. The first platform logs (`FunctionAppLogs`,
`AZKVAuditLogs`) after a diagnostic setting is created can take up to an hour; after that they
arrive within minutes. If checks 8 and 9 time out on the first run, run the script again later.
App Service caches the resolved secret and reads it again on restart and about once a day, so
right after a deployment the newest `SecretGet` may come from the deployer rather than the app.
The script polls for up to 15 minutes. In the portal, **Application Insights > Live metrics** shows requests in real
time and **Transaction search** shows individual requests and traces.

### Tear down

Covered by the M1 `terraform destroy`. The workspace is deleted with the rest; Log Analytics keeps
a deleted workspace recoverable for 14 days.

## Suggested next steps (not in scope)

- Alerts with an action group: App Service `HealthCheckStatus` below 100 and `Http5xx` above 0.
  Both are platform metrics, so they keep working after M4 makes the app private.
- A workbook or dashboard for request rate, failures and latency per function.

## Live-demo risks

| Risk | Mitigation |
|---|---|
| Telemetry takes several minutes to appear | Show **Live metrics** (real time) first; run the validation script while talking through the design |
| First telemetry is rejected while the new role assignment propagates | The 60-second wait covers it; the SDK retries, and later requests are accepted |
| First platform logs take up to an hour after a new diagnostic setting | Deploy well before the demo; application telemetry (checks 6 and 7) arrives within minutes |
