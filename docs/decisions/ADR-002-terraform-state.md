# ADR-002: Terraform state backend

**Status:** Accepted

## Context

Terraform state must survive laptop loss, be shareable, and be protected from accidental
deletion or overwrite. The deployment identity can only work inside one resource group and may
not be allowed to create role assignments or resource locks.

## Decision

Store state in an `azurerm` backend: a dedicated storage account in the target resource group,
created by `infra/bootstrap/New-TerraformStateBackend.ps1`.

- StorageV2, HTTPS only, TLS 1.2 minimum, no anonymous blob access.
- Blob versioning plus 7-day blob and container soft delete, so a corrupted or deleted state file
  can be restored.
- Private container created through the management plane, so no data-plane role is needed to
  bootstrap.
- Authentication chosen automatically:
  - **Entra ID** when the identity can create role assignments: shared-key access is disabled and
    the identity receives *Storage Blob Data Contributor* on the account.
  - **Account key** otherwise: Terraform fetches the key through ARM at run time (`listKeys`,
    included in Contributor). The key is never written to disk or to git.
- The generated `backend.hcl` is git-ignored; `backend.hcl.example` documents its shape.

## Consequences

- State lives in the same resource group as the workload. A separate subscription or resource
  group would limit blast radius, but none is available here. The state account is excluded from
  Terraform management, so `terraform destroy` never touches it.
- Without permission to create locks, the account has no delete lock. Versioning and soft delete
  are the recovery path.
- Blob leases provide state locking, so concurrent applies are blocked.

## Alternatives considered

| Option | Why not chosen |
|---|---|
| Local state file | Lost with the laptop; cannot be shared; no locking. |
| HCP Terraform | Adds an external service and credentials to manage for a single-resource-group lab. |
