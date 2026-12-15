#!/usr/bin/env bash
# Decides what an issue comment on an approval issue means. Pure logic, no side effects except
# writing key=value lines to $GITHUB_OUTPUT. All input arrives through env vars (never interpolated).
#
# Results (output "result"):
#   ignore   comment is not "approved" or "deny"; do nothing, say nothing
#   reject   comment was understood but a check failed; "reason" says why
#   deny     a valid approver denied the request; close the issue
#   approve  all checks passed; "sha", "requester", "run_id" are set
#
# Nothing is trusted from the issue body (editable). The SHA and requester come from the request run.
set -euo pipefail

: "${REPO:?}" "${ISSUE_TITLE:?}" "${ISSUE_STATE:?}" "${COMMENTER:?}" "${APPROVERS_FILE:?}"
COMMENT_BODY="${COMMENT_BODY:-}"
ISSUE_LABELS="${ISSUE_LABELS:-}"
EXPIRY_SECONDS="${EXPIRY_SECONDS:-86400}"
NOW="${NOW:-$(date +%s)}"
GH_BIN="${GH_BIN:-gh}"
OUT="${GITHUB_OUTPUT:-/dev/stdout}"

emit() { printf '%s=%s\n' "$1" "$2" >>"$OUT"; }
reject() { emit result reject; emit reason "$1"; exit 0; }

# 1. Understand the comment. Anything else is ignored.
word="$(printf '%s' "$COMMENT_BODY" | tr -d '\r' | tr '[:upper:]' '[:lower:]' | xargs)"
case "$word" in
  approved) action=approve ;;
  deny) action=deny ;;
  *) emit result ignore; exit 0 ;;
esac

# 2. Issue must be open and not already used.
[ "$ISSUE_STATE" = "open" ] || reject "The approval issue is not open."
case ",${ISSUE_LABELS}," in
  *,deploying,* | *,deployed,* | *,failed,* | *,expired,*) reject "This request was already used or closed. Start a new request." ;;
esac

# 3. Find the request run from the issue title (the title is only a pointer; the run is the record).
[[ "$ISSUE_TITLE" =~ ^Prod\ approval:\ run\ ([0-9]+)$ ]] || reject "Issue title does not name a request run."
run_id="${BASH_REMATCH[1]}"

run_json="$("$GH_BIN" api "repos/${REPO}/actions/runs/${run_id}" 2>/dev/null)" \
  || reject "Request run ${run_id} could not be read."

field() { jq -r "$1 // \"\"" <<<"$run_json"; }
[ "$(field .path)" = ".github/workflows/prod-request.yaml" ] || reject "Run ${run_id} is not a Prod Request run."
[ "$(field .head_branch)" = "main" ] || reject "Run ${run_id} did not run on main."
[ "$(field .event)" = "workflow_dispatch" ] || reject "Run ${run_id} was not started manually."
[ "$(field .status)" = "completed" ] || reject "Request run ${run_id} is still running. Wait for it to finish."
[ "$(field .conclusion)" = "success" ] || reject "Request run ${run_id} did not succeed."

title="$(field .display_title)"
[[ "$title" =~ ^Prod\ request\ ([0-9a-f]{40})$ ]] || reject "Run ${run_id} does not record a full commit SHA."
sha="${BASH_REMATCH[1]}"
requester="$(field .actor.login)"
[ -n "$requester" ] || reject "Run ${run_id} has no requester."

# 4. Expiry, counted from when the request run finished.
finished="$(date -d "$(field .updated_at)" +%s 2>/dev/null)" || reject "Run ${run_id} has no finish time."
age=$((NOW - finished))
[ "$age" -le "$EXPIRY_SECONDS" ] || reject "This request expired (${age}s old, limit ${EXPIRY_SECONDS}s). Start a new request."

# 5. Who is commenting.
is_approver=no
while IFS= read -r line; do
  line="${line%%#*}"; line="$(printf '%s' "$line" | xargs)"
  [ -n "$line" ] || continue
  [ "${line,,}" = "${COMMENTER,,}" ] && is_approver=yes
done <"$APPROVERS_FILE"
[ "$is_approver" = yes ] || reject "@${COMMENTER} is not in .github/prod-approvers."

# SANDBOX ONLY: lets a single account exercise the deploy path. Never copy this into a real repo.
if [ "${requester,,}" = "${COMMENTER,,}" ] && [ "${SANDBOX_ALLOW_SELF:-}" != "true" ]; then
  reject "@${COMMENTER} requested this deploy and cannot approve it."
fi

emit result "$action"
emit sha "$sha"
emit requester "$requester"
emit run_id "$run_id"
emit approver "$COMMENTER"
