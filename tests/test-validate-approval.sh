#!/usr/bin/env bash
# Offline tests for scripts/validate-approval.sh using a fake `gh`. Run: bash tests/test-validate-approval.sh
set -uo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'FAKE'
#!/usr/bin/env bash
# fake gh: routes `gh api <path>` to canned JSON from env vars; an empty var means the call fails
case "$*" in
  *"/actions/workflows/"*) out="${FAKE_DEPLOY_RUNS_JSON-}" ;;
  *"/actions/runs/"*"/jobs"*) out="${FAKE_JOBS_JSON-}" ;;
  *"/actions/runs/"*) out="${FAKE_RUN_JSON-}" ;;
  *"/issues/"*"/events"*) out="${FAKE_EVENTS_JSON-}" ;;
  *"/issues/"*) out="${FAKE_ISSUE_JSON-}" ;;
  *) exit 1 ;;
esac
[ -n "$out" ] || exit 1
printf '%s' "$out"
FAKE
chmod +x "$work/bin/gh"
printf '# approvers\nalice\nBob  # second\n' >"$work/approvers"

SHA=0123456789abcdef0123456789abcdef01234567
NOW=1800000000
FIN="$(date -u -d "@$((NOW - 600))" +%Y-%m-%dT%H:%M:%SZ)"   # finished 10 minutes ago
OLD="$(date -u -d "@$((NOW - 100000))" +%Y-%m-%dT%H:%M:%SZ)"

START="$(date -u -d "@$((NOW - 900))" +%Y-%m-%dT%H:%M:%SZ)"      # request run started 15 minutes ago
ISSUE_AT="$(date -u -d "@$((NOW - 700))" +%Y-%m-%dT%H:%M:%SZ)"    # issue created while it ran
run_json() { # path branch event status conclusion title actor finished
  jq -nc --arg p "$1" --arg b "$2" --arg e "$3" --arg s "$4" --arg c "$5" --arg t "$6" --arg a "$7" --arg u "$8" --arg st "$START" \
    '{path:$p,head_branch:$b,event:$e,status:$s,conclusion:$c,display_title:$t,actor:{login:$a},created_at:$st,updated_at:$u}'
}
issue_json() { # author labels(csv) created
  jq -nc --arg a "$1" --arg l "$2" --arg c "$3" \
    '{user:{login:$a},created_at:$c,labels:(if $l=="" then [] else ($l|split(",")|map({name:.})) end)}'
}
deploy_run() { jq -nc --arg t "$1" --arg id "$2" '{workflow_runs:[{id:($id|tonumber),display_title:$t}]}'; }
jobs_json() { jq -nc --arg s "$1" --arg c "$2" '{jobs:[{name:"Validate comment",status:"completed",conclusion:"success"},{name:"Deploy (mock)",status:$s,conclusion:(if $c=="" then null else $c end)}]}'; }
GOOD="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch completed success "Prod request $SHA" carol "$FIN")"

fail=0
check() { # name expected-result expected-reason-substring ; env for the case already exported
  local name="$1" want="$2" why="${3:-}" out
  out="$work/out"; : >"$out"
  GITHUB_OUTPUT="$out" GH_BIN="$work/bin/gh" PATH="$work/bin:$PATH" NOW="$NOW" bash scripts/validate-approval.sh >/dev/null 2>"$work/err" || { echo "FAIL $name: script crashed: $(cat "$work/err")"; fail=1; return; }
  got="$(sed -n 's/^result=//p' "$out")"
  if [ "$got" != "$want" ]; then echo "FAIL $name: wanted $want, got $got ($(grep ^reason= "$out"))"; fail=1; return; fi
  if [ -n "$why" ] && ! grep -q "reason=.*$why" "$out"; then echo "FAIL $name: reason missing '$why': $(grep ^reason= "$out")"; fail=1; return; fi
  echo "ok   $name"
}

base() {
  export REPO=o/r ISSUE_NUMBER=7 CURRENT_RUN_ID=999 ISSUE_TITLE="Prod approval: run 42" ISSUE_STATE=open ISSUE_LABELS="prod-approval" \
    COMMENTER=alice COMMENT_BODY=approved APPROVERS_FILE="$work/approvers" EXPIRY_SECONDS=86400 FAKE_RUN_JSON="$GOOD" \
    FAKE_ISSUE_JSON="$(issue_json 'github-actions[bot]' prod-approval "$ISSUE_AT")" \
    FAKE_EVENTS_JSON='[{"event":"labeled"},{"event":"commented"}]' \
    FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 42' 999)" FAKE_JOBS_JSON="$(jobs_json completed skipped)"
  unset SANDBOX_ALLOW_SELF
}

base; check "valid approval" approve
base; COMMENT_BODY=" Approved "; check "case and spaces tolerated" approve
base; COMMENTER=BOB; check "approver match is case-insensitive" approve
base; COMMENT_BODY=deny; check "approver can deny" deny
base; COMMENT_BODY="looks good to me"; check "other comment ignored" ignore
base; COMMENT_BODY="approved please"; check "near-miss comment ignored" ignore
base; COMMENTER=mallory; check "non-approver rejected" reject "not in"
base; COMMENTER=mallory COMMENT_BODY=deny; check "non-approver cannot deny" reject "not in"
base; COMMENTER=carol; printf 'carol\n' >>"$work/approvers"; check "requester cannot self-approve" reject "cannot approve"
base; COMMENTER=carol; export SANDBOX_ALLOW_SELF=true; check "sandbox self-approve switch" approve
base; ISSUE_STATE=closed; check "closed issue rejected" reject "not open"
for l in deploying deployed failed expired; do
  base; ISSUE_LABELS="prod-approval,$l"; check "label $l blocks reuse" reject "already used"
done
base; ISSUE_TITLE="Prod approval: run 42; rm -rf /"; check "malformed title rejected" reject "does not name"
base; unset FAKE_RUN_JSON; export FAKE_RUN_JSON=""; check "unreadable run rejected" reject "could not be read"
base; FAKE_RUN_JSON="$(run_json .github/workflows/other.yaml main workflow_dispatch completed success "Prod request $SHA" carol "$FIN")"; check "wrong workflow rejected" reject "not a Prod Request"
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml feature/x workflow_dispatch completed success "Prod request $SHA" carol "$FIN")"; check "run not on main rejected" reject "main"
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main push completed success "Prod request $SHA" carol "$FIN")"; check "non-dispatch run rejected" reject "manually"
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch in_progress "" "Prod request $SHA" carol "$FIN")"; check "running request rejected" reject "still running"
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch completed failure "Prod request $SHA" carol "$FIN")"; check "failed request rejected" reject "did not succeed"
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch completed success "Prod request v1.2.3" carol "$FIN")"; check "tag instead of SHA rejected" reject "full commit SHA"
base; SAVED_START="$START"; START="$(date -u -d "@$((NOW - 100200))" +%Y-%m-%dT%H:%M:%SZ)"
FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch completed success "Prod request $SHA" carol "$OLD")"
FAKE_ISSUE_JSON="$(issue_json 'github-actions[bot]' prod-approval "$(date -u -d "@$((NOW - 100100))" +%Y-%m-%dT%H:%M:%SZ)")"
START="$SAVED_START"; check "expired request rejected" reject "expired"

# Replay and tampering protections (live data, not the event snapshot).
BOT='github-actions[bot]'
older="$(date -u -d "@$((NOW - 5000))" +%Y-%m-%dT%H:%M:%SZ)"
newer="$(date -u -d "@$((NOW - 100))" +%Y-%m-%dT%H:%M:%SZ)"
base; FAKE_ISSUE_JSON="$(issue_json "$BOT" 'prod-approval,deployed' "$ISSUE_AT")"; check "live label shows request already used" reject "already used"
base; FAKE_ISSUE_JSON="$(issue_json mallory prod-approval "$ISSUE_AT")"; check "issue not opened by the bot rejected" reject "not opened by the request workflow"
base; FAKE_ISSUE_JSON=""; check "unreadable issue rejected" reject "could not be read"
base; FAKE_EVENTS_JSON='[{"event":"labeled"},{"event":"reopened"}]'; check "reopened issue rejected" reject "reopened"
base; FAKE_EVENTS_JSON=""; check "unreadable issue history rejected" reject "history could not be read"
base; FAKE_ISSUE_JSON="$(issue_json "$BOT" prod-approval "$older")"; check "issue older than the request run (retitled) rejected" reject "does not belong"
base; FAKE_ISSUE_JSON="$(issue_json "$BOT" prod-approval "$newer")"; check "issue newer than the request run rejected" reject "does not belong"
base; FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 42' 500)"; FAKE_JOBS_JSON="$(jobs_json completed success)"; check "earlier successful deploy blocks replay" reject "already started"
base; FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 42' 500)"; FAKE_JOBS_JSON="$(jobs_json completed failure)"; check "earlier failed deploy blocks replay" reject "already started"
base; FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 42' 500)"; FAKE_JOBS_JSON="$(jobs_json in_progress '')"; check "deploy in progress blocks replay" reject "already started"
base; FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 42' 500)"; FAKE_JOBS_JSON="$(jobs_json completed skipped)"; check "earlier rejected comment (deploy skipped) does not block" approve
base; FAKE_DEPLOY_RUNS_JSON="$(deploy_run 'Prod approval: run 43' 500)"; FAKE_JOBS_JSON="$(jobs_json completed success)"; check "deploy of a different request does not block" approve
base; FAKE_DEPLOY_RUNS_JSON=""; check "unlistable deploy runs rejected" reject "could not be listed"

# The SHA and requester must come out of the run record.
base; : >"$work/out"; GITHUB_OUTPUT="$work/out" GH_BIN="$work/bin/gh" NOW="$NOW" bash scripts/validate-approval.sh
grep -q "^sha=$SHA$" "$work/out" && grep -q '^requester=carol$' "$work/out" && echo "ok   outputs carry sha and requester" || { echo "FAIL outputs"; fail=1; }

[ "$fail" = 0 ] && echo "ALL PASSED" || { echo "SOME FAILED"; exit 1; }
