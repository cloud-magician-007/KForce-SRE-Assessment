# M5: Scheduled random number

One PowerShell module writes a file containing a random 20-digit number to the storage account. It
runs in two places: a script on the laptop, and a timer function in the Function App that fires on
Monday, Wednesday and Friday at 03:30, 09:30, 15:30 and 21:30 US Eastern time. The two only differ
in how they get their Entra ID token, so they produce identical files.

## Requirements traceability

| # | Requirement | Implementation | Verified by |
|---|---|---|---|
| 1 | PowerShell script, run from the laptop, that writes a file with a random 20-digit number to the storage account | [scripts/New-RandomNumberFile.ps1](../../scripts/New-RandomNumberFile.ps1) using the shared [RandomNumber module](../../src/functions/Modules/RandomNumber/RandomNumber.psm1) | Check 1 |
| 2 | A function on the Function App that runs a PowerShell script writing such a file | Timer function [random-number](../../src/functions/random-number/run.ps1), same module | Checks 2, 5, 6 |
| 3 | Scheduled every 6 hours at the bottom of the hour (e.g. 3:30, 9:30) on Monday, Wednesday and Friday | `RANDOM_NUMBER_SCHEDULE = 0 30 3,9,15,21 * * Mon,Wed,Fri`, `WEBSITE_TIME_ZONE = Eastern Standard Time` | Checks 3, 4 |
| 4 | The function may be created, deployed and configured manually | Deployed with the rest of the code by Terraform; the schedule is an app setting, so it can be changed in the portal without redeploying | Check 3 |
| - | Goal: unconventional problem solving | The three traps below | Unit tests, checks 1 to 6 |

## The traps and how they are solved

| Trap | Why it matters | Solution |
|---|---|---|
| **A 20-digit number does not fit in PowerShell's usual integer types** | `[long]` holds 19 digits (up to 9,223,372,036,854,775,807); `[ulong]` only reaches 18,446,744,073,709,551,615; `Get-Random` cannot produce a 20-digit number. A random `[ulong]` would also produce shorter numbers | Build the number digit by digit as a string with the cryptographic `RandomNumberGenerator`. The first digit is 1 to 9, so every result has exactly 20 digits and every 20-digit number is equally likely |
| **"Every 6 hours at the bottom of the hour (e.g. 3:30, 9:30)"** | The usual `0 30 */6 * * ...` gives 00:30, 06:30, 12:30, 18:30, which does not include the examples | Hours `3,9,15,21`: 03:30, 09:30, 15:30, 21:30, every 6 hours, matching the examples |
| **Which 3:30?** | Azure Functions timers run in UTC by default: 03:30 UTC is 22:30 or 23:30 the previous evening in US Eastern | `WEBSITE_TIME_ZONE = Eastern Standard Time` (supported on Windows plans). It follows daylight saving time, so runs stay at 03:30 local all year |

Two more practical problems:
- **Shared keys are disabled on the storage account.** Both the script and the function write with
  an Entra ID token: the Azure CLI login on the laptop, the managed identity in Azure.
- **The Function App is private since M4.** The portal's *Test/Run* button cannot reach it from a
  laptop. On-demand runs go through the Functions admin endpoint, sent from the Web App's network.

## Architecture

```mermaid
flowchart LR
  subgraph module["RandomNumber module (one copy: src/functions/Modules/RandomNumber)"]
    GEN["New-RandomNumberFile<br/>20 digits, crypto RNG, first digit 1-9<br/>PUT blob, never overwrites"]
  end
  LAPTOP["Laptop<br/>scripts/New-RandomNumberFile.ps1<br/>token: Azure CLI login"] --> GEN
  TIMER["Function random-number (timer)<br/>0 30 3,9,15,21 * * Mon,Wed,Fri<br/>Eastern Standard Time<br/>token: managed identity"] --> GEN
  GEN -- "Entra ID token, no keys" --> ST[("stsrelabeus01<br/>container random-numbers<br/>laptop/... and function/...")]
  WEB["Web App (Kudu)<br/>on-demand run"] -. "admin endpoint over the private network" .-> TIMER
  TIMER -- "run logged" --> APPI["Application Insights"]

  classDef m5 fill:#e8f1fb,stroke:#2f6fb3
  class GEN,LAPTOP,TIMER m5
```

The Function App, its private endpoint, the networks and the monitoring resources from M1 to M4
are unchanged.

### Files written

`random-numbers/<source>/random-number-<yyyyMMdd-HHmmss>Z.txt`, for example
`random-numbers/function/random-number-20261207-083000Z.txt` for the Monday 03:30 Eastern run. The
file holds only the number. Blob metadata records `source` (`laptop` or `function`) and
`generated` (UTC, exact). The time in the name is rounded to the nearest second, because the host
can fire a timer a few milliseconds early. It is UTC so names sort correctly across daylight saving
changes.

## Design decisions

| Decision | Choice | Reasoning | Alternative considered |
|---|---|---|---|
| One script for both | A module used by the laptop script and the function | One implementation, one set of tests; the requirement's "a PowerShell script" is literally the same code in both places | Two copies that can drift apart |
| Time zone | US Eastern (`WEBSITE_TIME_ZONE`) | Kforce is US-East based and the resources are in East US, so 3:30 means 3:30 for the reviewers, all year | UTC |
| Schedule location | App setting `RANDOM_NUMBER_SCHEDULE`, referenced as `%RANDOM_NUMBER_SCHEDULE%` | Change the schedule in the portal or Terraform without redeploying code (requirement 4: "configured manually") | Schedule hard-coded in `function.json` |
| Deployment | Same package as the other functions, deployed by Terraform | Repeatable and versioned like M1 to M4. Requirement 4 allows manual deployment but does not require it; a portal-created function would be lost on the next package deploy | Creating the function in the portal |
| On-demand run | Functions admin endpoint, called from the Web App's Kudu | The app is private. The master key (the admin endpoint requires it) is fetched with the operator's Entra ID login and written to a temporary file on the Web App that is deleted right after, so it never appears on a command line or in Kudu's logs | Waiting for the next scheduled run |
| Missed runs | `useMonitor: true` | The host records schedule status in storage; a run missed during a restart is executed late and flagged `IsPastDue` in the log | No schedule monitor |
| Random source | `RandomNumberGenerator` | Uniform and unpredictable; `Get-Random` is not cryptographic and cannot reach 20 digits anyway | `Get-Random` |

## Runbook

### Deploy

Usual session setup, then:

```bash
terraform -chdir=infra/terraform plan -var-file=envs/lab.tfvars -out=m5.tfplan
terraform -chdir=infra/terraform apply m5.tfplan
```

Expected on top of M4: `Plan: 2 to add, 1 to change, 1 to destroy`: the `random-numbers`
container, the new code package (the old one is removed after the app switches over), and the new
app settings.

### Run from the laptop

```bash
pwsh ./scripts/New-RandomNumberFile.ps1
```

Prints the blob URL and the number. Add `-WhatIf` to see the target without writing.

### Validate

```bash
pwsh ./scripts/Test-Milestone5.ps1
```

| # | Check | Expected |
|---|---|---|
| 1 | Laptop script | New `laptop/...` file containing exactly 20 digits |
| 2 | Function deployed | `random-number` with a timer trigger bound to `%RANDOM_NUMBER_SCHEDULE%` |
| 3 | Settings | `0 30 3,9,15,21 * * Mon,Wed,Fri`, `Eastern Standard Time` |
| 4 | Host schedule log | The host's "next 5 occurrences" equal an independent calculation of Mon/Wed/Fri 03:30, 09:30, 15:30, 21:30 Eastern |
| 5 | On-demand run | Admin endpoint returns 202; a new `function/...` file containing exactly 20 digits |
| 6 | Application Insights | That run recorded as a successful execution |

Check 4 is the end-to-end proof of the schedule: it reads what the Functions host itself computed
from the cron expression and the time zone.

### See it in the portal

- **Storage account > Containers > random-numbers**: the `laptop` and `function` folders. Open a
  file to see the number.
- **Application Insights > Logs**:

```kusto
AppTraces
| where TimeGenerated > ago(7d)
| where Message startswith "random-number: wrote" or Message has "next 5 occurrences"
| project TimeGenerated, Message
| order by TimeGenerated desc
```

### Change the schedule

Edit `random_number_schedule` (and `timer_time_zone`) in the tfvars and apply, or for a manual
change set `RANDOM_NUMBER_SCHEDULE` in **Function App > Settings > Environment variables**. The app
restarts and the host logs the new next occurrences. A manual change is reverted by the next
Terraform apply.

## Live-demo risks

| Risk | Mitigation |
|---|---|
| The next scheduled run is hours away | Check 5 triggers a run on demand; check 4 shows the computed schedule |
| The host schedule log is not in Log Analytics yet right after a deployment | The script waits up to 10 minutes |
| Two runs in the same second would use the same file name | Writes use `If-None-Match: *`, so a clash fails loudly instead of overwriting |
| The laptop's Azure CLI login has expired | `az login` again; the script fails with the CLI's message |
