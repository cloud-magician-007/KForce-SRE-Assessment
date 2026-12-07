# ADR-001: Terraform for infrastructure as code

**Status:** Accepted

## Context

All milestones must deploy resources and configuration through Terraform, Ansible, ARM templates
and/or Bicep, with PowerShell allowed where those tools have a gap. The solution is deployed live,
repeatedly, into one pre-provisioned resource group by an identity with limited permissions, and
must be easy for reviewers to follow.

## Decision

Use **Terraform** with the `hashicorp/azurerm` provider (`~> 5.15`, exact version pinned in
`.terraform.lock.hcl`) as a single root module with one state. Later milestones are added to the
same configuration because they change resources created earlier (for example, M4 disables public
access on the M1 Function App).

## Consequences

- `terraform plan` shows exactly what each change will do before it is applied, and
  `terraform destroy` returns the resource group to empty for repeat deployments.
- A state backend is needed. Terraform cannot create its own backend, so a small PowerShell
  bootstrap creates it (see ADR-002).
- Provider v5 registers no resource providers by default, which suits an identity scoped to one
  resource group. The provider is configured not to purge Key Vaults on destroy, because purging
  needs a subscription-scope permission.

## Alternatives considered

| Option | Why not chosen |
|---|---|
| Bicep | No state to manage and built-in what-if, but no equivalent of `destroy` for a shared resource group, and less common outside Azure-only teams. |
| ARM templates | Verbose JSON; Bicep supersedes it. |
| Ansible | Better suited to configuring machines than to declaring Azure resources. |
