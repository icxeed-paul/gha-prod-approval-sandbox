#!/usr/bin/env bash
# One-time sandbox settings, run by the repo owner: bash scripts/setup-sandbox.sh
# Creates the sandbox-prod environment (main only, no reviewers) and the repo variables.
set -euo pipefail
REPO="${REPO:-icxeed-paul/gha-prod-approval-sandbox}"

# Environment limited to main through a custom deployment branch policy, with no required reviewers.
gh api -X PUT "repos/${REPO}/environments/sandbox-prod" \
  -F 'deployment_branch_policy[protected_branches]=false' \
  -F 'deployment_branch_policy[custom_branch_policies]=true' >/dev/null
gh api -X POST "repos/${REPO}/environments/sandbox-prod/deployment-branch-policies" \
  -f name=main -f type=branch >/dev/null || echo "branch policy 'main' may already exist"

# Single-account testing only: lets the requester approve their own request. Remove for the abuse tests.
gh variable set SANDBOX_ALLOW_SELF --repo "$REPO" --body true
# Short window so the expiry path is easy to test (seconds). Delete the variable for the 24h default.
gh variable set APPROVAL_EXPIRY_SECONDS --repo "$REPO" --body 86400

echo "Done. Check: gh api repos/${REPO}/environments/sandbox-prod --jq '.deployment_branch_policy'"
