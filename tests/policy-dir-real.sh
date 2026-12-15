#!/usr/bin/env bash
# tests/policy-dir-real.sh [workflow]: the policy_dir step's own bytes after a REAL terraform plan, on a runner where
# hashicorp/setup-terraform installed its wrapper (ci.yml policy-dir-real). tests/policy-dir.sh covers the cases
# with a stub; this proves the real chain: a SENSITIVE variable, in the plan JSON in clear, a policy quoting it, and
# the value nowhere in the step's output or summary. The step must pick terraform-bin, not the wrapper.
#
# Needs: terraform from setup-terraform (wrapper on), docker, python3 with PyYAML. The stack uses only the built-in
# terraform_data resource, so init downloads no provider.
# shellcheck disable=SC2015  # `cond && ok … || bad …`: ok and bad only print and count, they never fail
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wf="${1:-$here/../.github/workflows/tf-plan.yml}"
tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/polreal.XXXXXX")" && pwd -P)"
trap 'rm -rf "$tmp"' EXIT
SECRET="S3CR3T-REAL-PLAN-$RANDOM$RANDOM"
fail=0
ok()  { printf '✅ %s\n' "$1"; }
bad() { printf '❌ FAIL  %s\n        %s\n' "$1" "$2"; fail=$((fail + 1)); }

command -v terraform-bin >/dev/null || { echo "❌ no terraform-bin: this test needs setup-terraform's wrapper installed"; exit 1; }
[ "$(head -c 2 "$(command -v terraform)")" = '#!' ] || { echo "❌ terraform is not the wrapper script: this run would prove nothing about it"; exit 1; }

python3 - "$wf" "$tmp/step.sh" "$tmp/image" <<'PY' || exit 2
import sys, yaml
w = yaml.safe_load(open(sys.argv[1]))
s = [s for s in w["jobs"]["plan"]["steps"] if s.get("name") == "Policy check (policy_dir)"]
assert len(s) == 1, s
open(sys.argv[2], "w").write(s[0]["run"]); open(sys.argv[3], "w").write(s[0]["env"]["CONFTEST_IMAGE"])
PY

ws="$tmp/ws"; mkdir -p "$ws/stack" "$ws/policy" "$tmp/rt"
cat > "$ws/stack/main.tf" <<'HCL'
variable "db_password" {
  type      = string
  sensitive = true
}
resource "terraform_data" "db" {
  input = var.db_password
}
HCL
cat > "$ws/policy/leak.rego" <<'REGO'
package main
import rego.v1
deny_password_in_data contains msg if {
  some rc in input.resource_changes
  rc.type == "terraform_data"
  print("PRINTED", rc.change.after.input)
  msg := sprintf("the password is %v", [rc.change.after.input])
}
warn_meta contains {"msg": "m", "leak": rc.change.after.input} if { some rc in input.resource_changes }
REGO
(cd "$ws/stack" && terraform init -input=false -no-color > "$tmp/init.log" 2>&1 \
   && TF_VAR_db_password="$SECRET" terraform plan -input=false -no-color -out=tfplan > "$tmp/plan.log" 2>&1) \
  || { echo "❌ terraform init/plan failed"; tail -20 "$tmp/init.log" "$tmp/plan.log"; exit 1; }
# The control: the value IS in the plan, in clear, so the step has something to leak.
(cd "$ws/stack" && terraform-bin show -json tfplan) | grep -qF "$SECRET" && ok "control: the plan JSON holds the value in clear" \
  || bad "control" "the value is not in the plan JSON, so this run proves nothing"

: > "$tmp/summary"
(cd "$ws/stack" && POLICY_DIR=policy CONFTEST_IMAGE="$(cat "$tmp/image")" CONFTEST_TIMEOUT=300 DOCKER_CLI_TIMEOUT=30 GITHUB_WORKSPACE="$ws" RUNNER_TEMP="$tmp/rt" \
   GITHUB_STEP_SUMMARY="$tmp/summary" bash "$tmp/step.sh") > "$tmp/out" 2>&1
rc=$?
echo "── the step's output ──"; cat "$tmp/out"; echo "── its summary ──"; cat "$tmp/summary"; echo "──"
[ "$rc" -eq 1 ] && ok "the policy's deny fails the step (rc 1)" || bad "rc" "want 1, got $rc"
grep -qF "$SECRET" "$tmp/out" "$tmp/summary" && bad "THE VALUE" "🔴 the sensitive value leaked into the output or summary" \
  || ok "the sensitive value is nowhere in the output or the summary"
grep -qxF -- "- ❌ main.deny_password_in_data" "$tmp/out" && ok "the failing rule is named (no count)" || bad "rule name" "not in the output"
grep -qF "warn_meta" "$tmp/out" "$tmp/summary" && bad "warning" "a warning was shown" || ok "the warning is withheld"
grep -qE 'PRINTED|the password is' "$tmp/out" && bad "message" "a message or print() reached the output" || ok "no message, no print() output"
[ -z "$(find "$tmp/rt" -mindepth 1 -print -quit)" ] && ok "the plan JSON and results are gone" || bad "left behind" "$(find "$tmp/rt" -mindepth 1)"
[ "$fail" -eq 0 ] && echo "policy-dir-real: all checks passed"
[ "$fail" -eq 0 ]
