#!/usr/bin/env bash
# Offline tests for scripts/validate-approval.sh using a fake `gh`. Run: bash tests/test-validate-approval.sh
set -uo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
# fake gh: `gh api repos/<r>/actions/runs/<id>` prints $FAKE_RUN_JSON, or fails when unset
[ -n "${FAKE_RUN_JSON:-}" ] || exit 1
printf '%s' "$FAKE_RUN_JSON"
EOF
chmod +x "$work/bin/gh"
printf '# approvers\nalice\nBob  # second\n' >"$work/approvers"

SHA=0123456789abcdef0123456789abcdef01234567
NOW=1800000000
FIN="$(date -u -d "@$((NOW - 600))" +%Y-%m-%dT%H:%M:%SZ)"   # finished 10 minutes ago
OLD="$(date -u -d "@$((NOW - 100000))" +%Y-%m-%dT%H:%M:%SZ)"

run_json() { # path branch event status conclusion title actor finished
  jq -nc --arg p "$1" --arg b "$2" --arg e "$3" --arg s "$4" --arg c "$5" --arg t "$6" --arg a "$7" --arg u "$8" \
    '{path:$p,head_branch:$b,event:$e,status:$s,conclusion:$c,display_title:$t,actor:{login:$a},updated_at:$u}'
}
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
  export REPO=o/r ISSUE_TITLE="Prod approval: run 42" ISSUE_STATE=open ISSUE_LABELS="prod-approval" \
    COMMENTER=alice COMMENT_BODY=approved APPROVERS_FILE="$work/approvers" EXPIRY_SECONDS=86400 FAKE_RUN_JSON="$GOOD"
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
base; FAKE_RUN_JSON="$(run_json .github/workflows/prod-request.yaml main workflow_dispatch completed success "Prod request $SHA" carol "$OLD")"; check "expired request rejected" reject "expired"

# The SHA and requester must come out of the run record.
base; : >"$work/out"; GITHUB_OUTPUT="$work/out" GH_BIN="$work/bin/gh" NOW="$NOW" bash scripts/validate-approval.sh
grep -q "^sha=$SHA$" "$work/out" && grep -q '^requester=carol$' "$work/out" && echo "ok   outputs carry sha and requester" || { echo "FAIL outputs"; fail=1; }

[ "$fail" = 0 ] && echo "ALL PASSED" || { echo "SOME FAILED"; exit 1; }
