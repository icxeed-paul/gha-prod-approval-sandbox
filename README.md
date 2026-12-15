# gha-prod-approval-sandbox

Testing workflow. No sensitive information, no cloud account, no secrets. Every deploy step is a mock.

## What this tests

A two-workflow prod approval that does not need GitHub Enterprise environment reviewers, and that
keeps no runner waiting while a person decides.

```
Prod Request (manual, main)           Prod Deploy (issue_comment, runs from main)
  preflight -> mock diff -> issue  ...  approver comments "approved" -> validate -> deploy -> close issue
  workflow ends                         no workflow_dispatch trigger, so no other way in
```

The deploy trusts the request run's record (path, branch, result, `run-name` SHA, actor), never the
editable issue body.

## Files

| File | Purpose |
|---|---|
| `.github/workflows/prod-request.yaml` | Step 1: check SHA, mock diff, open approval issue, end |
| `.github/workflows/prod-deploy.yaml` | Step 2: comment-triggered validate, mock deploy, report |
| `.github/workflows/env-branch-probe.yaml` | Negative test: environment must refuse non-main branches |
| `.github/workflows/tests.yaml` | Runs the offline logic tests on push |
| `scripts/validate-approval.sh` | All approval decisions, as testable shell |
| `tests/test-validate-approval.sh` | Offline tests with a fake `gh` |
| `scripts/setup-sandbox.sh` | One-time settings (environment, variables) |
| `.github/prod-approvers` | Who may approve |

## Manual test plan

Run `bash tests/test-validate-approval.sh` first (offline). Then on GitHub:

| # | Test | Expected |
|---|---|---|
| 1 | Run Prod Request from main with a SHA on main | Run ends green; an issue appears; no job is waiting |
| 2 | Comment `approved` as the owner (SANDBOX_ALLOW_SELF=true) | Deploy runs in `sandbox-prod`; summary shows ref `refs/heads/main` and the OIDC claims; issue closes with label `deployed` |
| 3 | Comment `approved` again on the closed issue | Rejected or ignored; no second deploy |
| 4 | Remove variable SANDBOX_ALLOW_SELF, new request, owner comments `approved` | Bot replies "cannot approve it" |
| 5 | Comment `thanks` on the issue, comment on a normal issue and on a PR | Nothing deploys |
| 6 | Run Env Branch Probe from a non-main branch | Fails before the step runs (branch not allowed) |
| 7 | Run Prod Request with a SHA that is only on a feature branch, or a short SHA | Preflight fails; no issue |
| 8 | Second account with Write: comment `approved` while not in `.github/prod-approvers` | Rejected with a reason |
| 9 | Second account edits the owner's/bot's comment or issue body, then an approver approves | Deploy still uses the SHA from the run record |
| 10 | Set APPROVAL_EXPIRY_SECONDS=60, wait, approve | Rejected as expired |
| 11 | Reopen a used approval issue, remove its `deployed` label, then an approver comments `approved` | Rejected: issue was reopened, or already used |
| 12 | Retitle an issue to point at a different request run, then an approver approves | Rejected: the issue does not belong to that run |
| 13 | Two approvers comment `approved` within seconds | One deploy only |
