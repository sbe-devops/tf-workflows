#!/usr/bin/env bash
# tests/mutate-policy-dir.sh: each guard in tf-plan.yml's policy_dir step is load-bearing. Every mutant runs on a
# pristine copy of the workflow, must change it (a no-op is a harness defect, not a kill), must still parse as YAML,
# and must make tests/policy-dir.sh FAIL. Needs perl, docker, cc and python3 with PyYAML.
# shellcheck disable=SC2016  # each single-quoted string is a perl program; its $ belong to the workflow
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wf="$here/../.github/workflows/tf-plan.yml"
EXPECTED=26
killed=0 survived=0 defects=0
tmp="$(mktemp -d "${TMPDIR:-/tmp}/polmut.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mutate() { # mutate <name> <perl -0 program>
  local m="$tmp/m.yml"
  cp "$wf" "$m"
  perl -0pi -e "$2" "$m"
  if cmp -s "$wf" "$m"; then printf '⚠️  NO-OP     %s\n' "$1"; defects=$((defects + 1)); return; fi
  if ! python3 -c 'import sys,yaml;yaml.safe_load(open(sys.argv[1]))' "$m" 2>/dev/null; then
    printf '⚠️  INVALID   %s\n' "$1"; defects=$((defects + 1)); return
  fi
  if bash "$here/policy-dir.sh" "$m" > "$tmp/out" 2>&1; then
    printf '🔴 SURVIVED  %s\n' "$1"; survived=$((survived + 1))
  else
    printf '✅ killed    %s\n' "$1"; grep -E '^❌ FAIL' "$tmp/out" | head -2 | sed 's/^/              /'
    killed=$((killed + 1))
  fi
}

# Nothing leaves the job
mutate "X1  the failing rule's MESSAGE is reported"        's/name = rule\(r, item\)/name = str(item.get("msg"))/'
mutate "X2  conftest's stderr reaches the log"             's/            > "\$work\/result\.json" 2>\/dev\/null &\n/            > "\$work\/result.json" &\n/'
mutate "X3  the container has a network"                  's/--network none -v "\$work:\/in:ro"/-v "\$work:\/in:ro"/'
mutate "X4  the plan JSON is left behind"                  's/          trap .rm -rf "\$work". EXIT\n//; s/          rm -f "\$work\/plan\.json"\n//'
mutate "X5  the setup-terraform wrapper is accepted"       's/\|\| no "terraform is a script/|| true "terraform is a script/'
mutate "X6  terraform show's stderr reaches the log"       's/show -json tfplan > "\$work\/plan\.json" 2>\/dev\/null \|\|/show -json tfplan > "\$work\/plan.json" ||/'
mutate "X7  per-rule counts are reported again (PROOF)"   's/out\(f"- ❌ \{name\}"\)/out(f"- ❌ {name}: {fails[name]}")/'
mutate "X8  warning rules are listed with the failures"     's/for name in sorted\(fails\):/for name in sorted({**fails, **warns}):/'
mutate "TO1 the limit never fires"                        's/if \[ "\$waited" -ge "\$CONFTEST_TIMEOUT" \]; then/if false; then/'
mutate "TO2 the container is not stopped (only the CLI is killed)" 's/bounded docker kill "\$name" \|\| bounded docker rm -f "\$name"/:/'
mutate "TO4 docker kill is unbounded"                     's/bounded docker kill "\$name" \|\|/docker kill "\$name" >\/dev\/null 2>&1 ||/'
mutate "TO5 docker rm is unbounded"                       's/\|\| bounded docker rm -f "\$name"/|| docker rm -f "\$name" >\/dev\/null 2>&1/'
mutate "TO6 the docker run CLI is not SIGKILLed"         's/kill -KILL "\$pid" 2>\/dev\/null; //'
mutate "TO7 a bounded call never times out"              's/\[ "\$s" -lt "\$DOCKER_CLI_TIMEOUT" \] \|\|/true ||/'
mutate "TO8 a malformed docker CLI limit is not refused" 's/\|\| no "DOCKER_CLI_TIMEOUT .\$DOCKER_CLI_TIMEOUT. is not a whole number of seconds"/|| true/'
mutate "TO3 a malformed limit is not refused"               's/\|\| no "CONFTEST_TIMEOUT .\$CONFTEST_TIMEOUT. is not a whole number of seconds"/|| true/'
# Fails closed
mutate "C1  builtin errors leave a rule undefined (pass)"  's/ --show-builtin-errors \\/ \\/'
mutate "C2  only package main is checked"                  's/ --all-namespaces / /'
mutate "C3  rules that check nothing pass"                 's/if passed \+ nf \+ nw == 0:/if False:/'
mutate "C4  a directory with no .rego is not refused"      's/\|\| no "policy_dir .\$POLICY_DIR. holds no \.rego file"/|| true/'
mutate "C5  a path outside the checkout is not refused"    's/\*\) no "policy_dir .\$POLICY_DIR. resolves outside the checkout" ;;/*) ;;/'
mutate "C6  .. components are not refused"                 's/\*\/\.\.\/\*\|\*\/\.\/\*\) no "policy_dir must not contain \. or \.\. components" ;;/*\/..\/x\/no-such-path\/*) ;;/'
mutate "C7  failures don't fail the step"                  's/sys\.exit\(1 if nf else 0\)/sys.exit(0)/'
mutate "C8  unreadable results pass as empty"              's/results = None\n/results = []\n/'
# The wiring
mutate "W1  the gate only fails on failure (skipped passes)" "s/steps\\.policy\\.outcome != 'success'/steps.policy.outcome == 'failure'/"
mutate "W2  the PR comment pastes policy_dir into its script" 's/\.\.\.\(process\.env\.POLICY_DIR \?/...(\x27\$\{\{ inputs.policy_dir \}\}\x27 ?/'

ran=$((killed + survived + defects))
printf '\nran %s, killed %s, survived %s, harness defects %s\n' "$ran" "$killed" "$survived" "$defects"
[ "$ran" -eq "$EXPECTED" ] && [ "$survived" -eq 0 ] && [ "$defects" -eq 0 ]
