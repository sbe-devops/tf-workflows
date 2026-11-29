#!/usr/bin/env bash
# tests/terraform-flags.sh [--mutants]: no terraform call in tf-plan / tf-apply / tf-destroy can prompt, and
# every plan and apply waits for the state lock instead of failing on it.
#
#   G8 (FB CE-2026-11-29-14): a plan with no -input=false PROMPTED for a variable and hung ~7 min holding
#      the prod state lock. That was FB's tf-plan.yml@v0.9.1. TF_INPUT=0 and -input=false landed in v0.10.1
#      (6e9ab7e), and this test keeps them from regressing.
#   G9: since v0.14.0 PR plans no longer queue, so two plans of one stack meet at the lock. -lock-timeout
#      makes the second one wait (lock_timeout, default 5m).
#
# --mutants: also prove each rule catches its own regression (a pristine copy per mutant).
# Runs on bash 3.2 (macOS) and later; needs python3 with PyYAML.
# shellcheck disable=SC2016  # the perl programs and grep patterns below are literal workflow text
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="${ROOT:-$here/..}"
pass=0 fail=0
ok()  { printf '✅ %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '❌ FAIL  %s\n        %s\n' "$1" "$2"; fail=$((fail + 1)); }

# check <workflows dir>: prints one line per problem; empty output means every rule holds.
# A checker that crashes prints nothing, and nothing reads as "every rule holds": so a non-zero exit is
# itself a problem line. (Its first draft ran `python3 -I`, which hid PyYAML, and passed on a crash.)
check() {
  python3 - "$1" <<'PY' || echo "the checker itself failed (exit $?): no rule was checked"
import re, sys, yaml
d = sys.argv[1]
for name in ("tf-plan", "tf-apply", "tf-destroy"):
    w = yaml.safe_load(open(f"{d}/{name}.yml"))
    if (w.get("env") or {}).get("TF_INPUT") != "0":
        print(f"{name}: workflow env TF_INPUT is not \"0\"")
    on = w.get("on", w.get(True))
    lt = on["workflow_call"]["inputs"].get("lock_timeout")
    if not lt or lt.get("default") != "5m" or lt.get("type") != "string":
        print(f"{name}: no lock_timeout input of type string, default 5m")
    n_cmd = 0
    for jn, j in (w.get("jobs") or {}).items():
        for s in j.get("steps") or []:
            run = s.get("run") or ""
            for line in run.splitlines():
                m = re.match(r"\s*terraform\s+(init|plan|apply|destroy|import|refresh)\b(.*)$", line)
                if not m:
                    continue
                n_cmd += 1
                sub, rest = m.group(1), m.group(2)
                if "-input=false" not in rest.split():
                    print(f"{name}: '{line.strip()}' has no -input=false")
                if sub in ("plan", "apply", "destroy"):
                    if '-lock-timeout="$LOCK_TIMEOUT"' not in rest.split():
                        print(f"{name}: '{line.strip()}' has no -lock-timeout=\"$LOCK_TIMEOUT\"")
                    if (s.get("env") or {}).get("LOCK_TIMEOUT") != "${{ inputs.lock_timeout }}":
                        print(f"{name}: step '{s.get('name')}' does not set LOCK_TIMEOUT from inputs.lock_timeout")
                    if not re.search(r'\[\[ "\$LOCK_TIMEOUT" =~ \^\[0-9\]\{1,5\}\(s\|m\|h\)\$ \]\] \|\| \{', run):
                        print(f"{name}: step '{s.get('name')}' runs terraform without validating LOCK_TIMEOUT first")
    if n_cmd == 0:
        print(f"{name}: found no terraform command at all (the parser is broken, not the workflow fine)")
PY
}

out="$(check "$root/.github/workflows")"
if [ -z "$out" ]; then
  ok "every init/plan/apply/destroy has -input=false; every plan/apply has a validated -lock-timeout; TF_INPUT=0; lock_timeout defaults to 5m"
else bad "terraform flags" "$out"; fi

# The validation line, run on its own against values.
# shellcheck disable=SC2016  # the literal text of the workflow's line
line="$(grep -m1 -F '[[ "$LOCK_TIMEOUT" =~' "$root/.github/workflows/tf-plan.yml" | sed 's/^ *//')"
for v in 5m 0s 90s 1h 30m; do
  if LOCK_TIMEOUT="$v" bash -c "$line" >/dev/null 2>&1; then ok "lock_timeout '$v' is accepted"; else bad "lock_timeout '$v'" "refused"; fi
done
for v in "" 5 5x m "5m;id" "5m -lock=false" 999999m; do
  if LOCK_TIMEOUT="$v" bash -c "$line" >/dev/null 2>&1; then bad "lock_timeout '$v' is refused" "accepted"; else ok "lock_timeout '$v' is refused"; fi
done

if [ "${1:-}" = "--mutants" ]; then
  echo "── mutants: each rule catches its own regression ────────────────────────────────"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tfflags.XXXXXX")"
  trap 'rm -rf "$tmp"' EXIT
  # mutant <name> <file> <perl -0 program> <the problem line it must produce>
  mutant() {
    rm -rf "$tmp/w"; cp -R "$root/.github/workflows" "$tmp/w"
    perl -0pi -e "$3" "$tmp/w/$2"
    if cmp -s "$root/.github/workflows/$2" "$tmp/w/$2"; then bad "$1" "NO-OP: the anchor moved"; return; fi
    local o; o="$(check "$tmp/w" 2>/dev/null)"
    if printf '%s' "$o" | grep -qF -- "$4"; then ok "mutant killed: $1"; else bad "mutant SURVIVED: $1" "${o:-no problem reported}"; fi
  }
  # shellcheck disable=SC2016  # perl programs; their $ belong to the workflow text
  mutant "plan loses -input=false (G8 itself)" tf-plan.yml 's/terraform plan -input=false /terraform plan /' "has no -input=false"
  # shellcheck disable=SC2016
  mutant "init loses -input=false" tf-apply.yml 's/terraform init -input=false/terraform init/' "has no -input=false"
  # shellcheck disable=SC2016
  mutant "the destroy apply loses -lock-timeout" tf-destroy.yml 's/terraform apply -input=false -lock-timeout="\$LOCK_TIMEOUT" destroy/terraform apply -input=false destroy/' 'has no -lock-timeout'
  # shellcheck disable=SC2016
  mutant "TF_INPUT dropped" tf-apply.yml 's/  TF_INPUT: "0"\n//' 'TF_INPUT is not'
  # shellcheck disable=SC2016
  mutant "lock_timeout defaults to 0s" tf-plan.yml 's/default: "5m"/default: "0s"/' 'default 5m'
  # shellcheck disable=SC2016
  # shellcheck disable=SC2016
  mutant "a workflow that isn't YAML (the checker must fail, not pass)" tf-plan.yml 's/\Aname:/name: [/' 'the checker itself failed'
  mutant "the validation is dropped from apply" tf-apply.yml 's/          \[\[ "\$LOCK_TIMEOUT" =~ [^\n]*\n//' 'without validating LOCK_TIMEOUT'
fi

printf '\nterraform-flags: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
