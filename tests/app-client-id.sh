#!/usr/bin/env bash
#
# app_id / client_id on tf-plan, tf-apply and tf-destroy (create-github-app-token v3).
#
# 1. The refusal step's OWN bytes (extracted from each workflow, not a copy) accept
#    neither / app_id only / client_id only, and refuse both, or a client_id that is not
#    a Client ID (Iv…).
# 2. The token step sends ONE key, `client-id: ${{ inputs.client_id || inputs.app_id }}`,
#    and never `app-id`. The runner warns on a deprecated key whenever it is present in
#    `with:`, even empty (actions/runner ActionRunner.cs), so `app-id` must not appear.
# 3. The token step runs when either input is set, and the refusal precedes every
#    credential step.
#
# A checker that crashes must fail: every python call is `|| fail`.

set -euo pipefail
cd "$(dirname "$0")/.."

pass=0
fail=0
ok()  { printf '  ✅ %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  🔴 %s\n' "$1"; fail=$((fail + 1)); }
# check <label> <command…>: ✅ when the command succeeds. if/else, so a failing ok() can't fall into bad().
check() { local label="$1"; shift; if "$@"; then ok "$label"; else bad "$label"; fi; }
refuses() { if "$@"; then return 1; else return 0; fi; }
eq() { [ "$1" = "$2" ]; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

extract() { # workflow → writes the refusal body to $tmp/<wf>.sh, and facts to $tmp/<wf>.facts
  python3 - "$1" "$tmp" <<'EOF'
import sys, yaml
wf, out = sys.argv[1], sys.argv[2]
d = yaml.safe_load(open(".github/workflows/%s.yml" % wf))
steps = next(iter(d["jobs"].values()))["steps"]
names = [s.get("name", s.get("uses", "")) for s in steps]
guard = [s for s in steps if s.get("name") == "Refuse app_id and client_id together"]
assert len(guard) == 1, "refusal step count %d" % len(guard)
open("%s/%s.sh" % (out, wf), "w").write(guard[0]["run"])
tok = [s for s in steps if s.get("id") == "module-token"]
assert len(tok) == 1, "token step count %d" % len(tok)
w = tok[0].get("with", {})
gi = names.index("Refuse app_id and client_id together")
creds = [i for i, s in enumerate(steps) if "configure-aws-credentials" in str(s.get("uses", "")) or s.get("id") == "module-token"]
facts = {
  "keys": ",".join(sorted(w)),
  "client": w.get("client-id", ""),
  "if": tok[0].get("if", ""),
  "guard_first": str(all(gi < i for i in creds)),
  "env": str(d["jobs"][next(iter(d["jobs"]))]["env"].get("CLIENT_ID", "")),
  # PyYAML (YAML 1.1) reads the bare key `on` as the boolean True.
  "input": str(d.get("on", d.get(True))["workflow_call"]["inputs"].get("client_id", {}).get("type", "")),
}
open("%s/%s.facts" % (out, wf), "w").write("\n".join("%s=%s" % kv for kv in facts.items()) + "\n")
EOF
}

fact() { grep -E "^$2=" "$tmp/$1.facts" | head -1 | cut -d= -f2-; }

for wf in tf-plan tf-apply tf-destroy; do
  echo "── $wf"
  if ! extract "$wf"; then bad "$wf: could not extract the refusal and token steps"; continue; fi

  run_guard() { APP_ID="$1" CLIENT_ID="$2" bash "$tmp/$wf.sh" >/dev/null 2>&1; }
  check "neither set: accepted"           run_guard ""      ""
  check "app_id only: accepted"           run_guard "12345" ""
  check "client_id Iv1.… only: accepted"  run_guard ""      "Iv1.0123456789abcdef"
  check "client_id Iv23… only: accepted"  run_guard ""      "Iv23liAbCdEfGh123456"
  check "both set: refused"               refuses run_guard "12345" "Iv1.0123456789abcdef"
  check "numeric client_id: refused"      refuses run_guard ""      "12345"
  check "client_id with ';': refused"     refuses run_guard ""      "Iv1.abc;touch x"

  check "token step keys are exactly client-id, owner, private-key (got: $(fact "$wf" keys))" \
    eq "$(fact "$wf" keys)" "client-id,owner,private-key"
  # shellcheck disable=SC2016  # the ${{ }} is the literal YAML under test
  check "client-id = inputs.client_id || inputs.app_id (got: $(fact "$wf" client))" \
    eq "$(fact "$wf" client)" '${{ inputs.client_id || inputs.app_id }}'
  token_if="$(fact "$wf" if)"
  check "token step runs when either input is set (got: $token_if)" \
    eq "${token_if%%)*})" "(env.APP_ID != '' || env.CLIENT_ID != '')"
  check "refusal precedes every credential step" eq "$(fact "$wf" guard_first)" True
  # shellcheck disable=SC2016
  check "job env CLIENT_ID = inputs.client_id (got: $(fact "$wf" env))" eq "$(fact "$wf" env)" '${{ inputs.client_id }}'
  check "client_id is a string input" eq "$(fact "$wf" input)" string
done

if grep -nE '^[[:space:]]+app-id:' .github/workflows/*.yml; then
  bad "an app-id: key remains in a workflow (the runner warns on it)"
else
  ok "no workflow sends app-id:"
fi

echo
echo "app-client-id: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
