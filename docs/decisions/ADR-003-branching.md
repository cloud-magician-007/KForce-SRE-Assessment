# ADR-003: Branching and promotion

**Status:** Accepted

## Context

Work is delivered milestone by milestone and must be reviewable: each milestone's changes should be
easy to find in history, and nothing should reach the release branch without passing checks.

## Decision

- Long-lived branches: `dev` -> `test` -> `stage` -> `main`.
- Each piece of work happens on `feature/<milestone>-<topic>`, cut from `dev`
  (for example `feature/m1-function-app-keyvault`).
- Changes move forward only through pull requests: feature -> `dev`, then `dev` -> `test` ->
  `stage` -> `main`. Pull requests use **merge commits**, so each milestone's individual commits stay
  visible in history.
- CI must pass before merge. Locally, a pre-commit hook blocks direct commits to the long-lived
  branches.
- Each completed milestone is tagged on `main` (`m1` ... `m5`).

## Consequences

- The promotion path mirrors how changes move through environments in a larger organisation and
  gives each milestone a review gate.
- In this assessment one Azure resource group stands behind all branches. The branches are review
  and quality gates rather than separate deployed environments; adding environments later means
  adding a `*.tfvars` file and a backend key per environment.

## Alternatives considered

| Option | Why not chosen |
|---|---|
| Trunk-based (`main` only) | Simpler, but gives no staged promotion path to demonstrate. |
| Squash merges | Cleaner graph, but loses the per-milestone commit history. |
