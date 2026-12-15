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

: "${REPO:?}" "${ISSUE_NUMBER:?}" "${ISSUE_TITLE:?}" "${ISSUE_STATE:?}" "${COMMENTER:?}" "${APPROVERS_FILE:?}"
COMMENT_BODY="${COMMENT_BODY:-}"
ISSUE_LABELS="${ISSUE_LABELS:-}"
EXPIRY_SECONDS="${EXPIRY_SECONDS:-86400}"
NOW="${NOW:-$(date +%s)}"
GH_BIN="${GH_BIN:-gh}"
CURRENT_RUN_ID="${CURRENT_RUN_ID:-0}"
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

# 3b. Labels, reopen history and window checks use LIVE data. The event payload is only a snapshot,
# and a Write user can retitle, relabel, reopen or edit the issue. Only run records are trusted.
issue_json="$("$GH_BIN" api "repos/${REPO}/issues/${ISSUE_NUMBER}" 2>/dev/null)" \
  || reject "The approval issue could not be read."
[ "$(jq -r '.user.login // ""' <<<"$issue_json")" = "github-actions[bot]" ] || reject "The issue was not opened by the request workflow."
live_labels="$(jq -r '[.labels[].name]|join(",")' <<<"$issue_json")"
case ",${live_labels}," in
  *,deploying,* | *,deployed,* | *,failed,* | *,expired,*) reject "This request was already used. Start a new request." ;;
esac
# The issue must have been created while the request run was executing. This stops a Write user
# retitling an issue so that it points at a different request run.
to_epoch() { date -d "$1" +%s 2>/dev/null; }
issue_created="$(to_epoch "$(jq -r '.created_at // ""' <<<"$issue_json")")" || reject "The issue has no creation time."
run_created="$(to_epoch "$(field .created_at)")" || reject "Run ${run_id} has no start time."
run_finished="$(to_epoch "$(field .updated_at)")" || reject "Run ${run_id} has no finish time."
if [ "$issue_created" -lt $((run_created - 5)) ] || [ "$issue_created" -gt $((run_finished + 5)) ]; then
  reject "The issue does not belong to request run ${run_id}."
fi
# A reopened issue is never trusted, even if its labels were removed.
reopened="$("$GH_BIN" api "repos/${REPO}/issues/${ISSUE_NUMBER}/events" --paginate 2>/dev/null | jq -rs '[.[][] | select(.event == "reopened")] | length')" \
  || reject "The issue history could not be read."
[ "$reopened" = "0" ] || reject "The issue was reopened. Start a new request."
# One approval, one deploy: refuse if any other Prod Deploy run already started a deploy for this request.
prior_runs="$("$GH_BIN" api "repos/${REPO}/actions/workflows/prod-deploy.yaml/runs?per_page=100" --paginate 2>/dev/null \
  | jq -rs --arg t "Prod approval: run ${run_id}" --arg cur "$CURRENT_RUN_ID" \
      '[.[].workflow_runs[] | select(.display_title == $t and (.id | tostring) != $cur) | .id] | .[]')" \
  || reject "Earlier deploy runs could not be listed."
for prior in $prior_runs; do
  used="$("$GH_BIN" api "repos/${REPO}/actions/runs/${prior}/jobs" 2>/dev/null \
    | jq -r '[.jobs[] | select(.name | startswith("Deploy")) | select(.status != "completed" or .conclusion != "skipped")] | length')" \
    || reject "Earlier deploy run ${prior} could not be inspected."
  [ "$used" = "0" ] || reject "A deploy was already started for this request (run ${prior})."
done

# 4. Expiry, counted from when the request run finished.
age=$((NOW - run_finished))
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
