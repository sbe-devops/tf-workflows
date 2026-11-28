#!/usr/bin/env bash
#
# tests/mutate-changed-stacks.sh: each mutant breaks ONE rule of tf-changed-stacks.yml / tf-stacks-gate.yml in a
# copy of .github/workflows/, and tests/changed-stacks.sh (pointed at the copy) must FAIL, with the named case
# on a ❌ FAIL line. An anchor that isn't found exactly once is a harness defect, never a kill.

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/mutate-changed-stacks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
ran=0 killed=0 bad=0

# mutate <id> <case that must FAIL> <description> <file> <old> <new>
mutate() {
  local id="$1" why="$2" desc="$3" file="$4" old="$5" new="$6" d="$work/$1"
  ran=$((ran + 1))
  mkdir -p "$d" && cp "$here"/../.github/workflows/tf-changed-stacks.yml "$here"/../.github/workflows/tf-stacks-gate.yml "$d/"
  if ! python3 - "$d/$file" "$old" "$new" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
t = open(p).read()
if t.count(old) != 1:
    sys.exit(f"anchor found {t.count(old)} times")
open(p, "w").write(t.replace(old, new))
PY
  then printf '%-4s %-66s HARNESS DEFECT (anchor)\n' "$id" "$desc"; bad=$((bad + 1)); return; fi
  if WF_DIR="$d" "$here/changed-stacks.sh" >"$d.log" 2>&1; then
    printf '%-4s %-66s SURVIVED\n' "$id" "$desc"
  elif ! grep -F -- "❌ FAIL" "$d.log" | grep -qF -- "$why"; then
    printf '%-4s %-66s KILLED FOR THE WRONG REASON\n' "$id" "$desc"; grep -F "❌ FAIL" "$d.log" | head -3 | sed 's/^/       /'; bad=$((bad + 1))
  else
    printf '%-4s %-66s killed\n' "$id" "$desc"; killed=$((killed + 1))
  fi
}

S=tf-changed-stacks.yml G=tf-stacks-gate.yml
echo "== control"
"$here/changed-stacks.sh" >"$work/control.log" 2>&1 || { echo "CONTROL FAILED"; cat "$work/control.log"; exit 1; }
echo "control passed"

mutate C1 "a changed module selects ONLY its consumers" "local modules ignored (only a stack's own dir counts)" $S \
  'closure = {s: {s} | local_modules(s, set()) for s in stacks}' 'closure = {s: {s} for s in stacks}'
mutate C2 "TRANSITIVELY" "only a stack's direct modules, not theirs" $S \
  '                          seen.add(m); local_modules(m, seen)' '                          seen.add(m)'
mutate C3 "a workflow change selects ALL" "workflow files are not a run-all rule" $S \
  '          .github/workflows/**
' ''
mutate C4 "a lockfile change selects ALL" "lockfiles are not a run-all rule" $S \
  '          **/.terraform.lock.hcl
' ''
mutate C5 "an EMPTY diff selects ALL" "an empty diff selects nothing" $S \
  '                  if not changed:
                      reason = "the diff is empty"' '                  pass'
mutate C6 "a push with no before is ALL because there is no diff base" "an all-zero before is diffed (and fails quietly to none)" $S \
  'if not base or not head or zero.match(base):' 'if not base or not head:'
mutate C7 "a diff that can't be computed selects ALL" "a failed git diff selects nothing" $S \
  '                  reason = f"git diff {rng} failed ({r.stderr.strip()[:200]})"' '                  changed = []'
mutate C8 "segment" "\`*\` crosses \`/\` (whole-path fnmatch)" $S \
  '              return rec(path.split("/"), pattern.split("/"))' '              return fnmatch.fnmatchcase(path, pattern)'
mutate C9 "merge base" "a PR diffed base..head (main's own later changes leak in)" $S \
  '              rng = f"{base}...{head}"' '              rng = f"{base}..{head}"'
mutate C10 "a module source leaving the repo: refused" "an escaping module source is followed silently" $S \
  '                      if m.startswith(".."):' '                      if False:'
mutate C11 "a change outside every stack and module selects NONE" "any change selects every stack" $S \
  '              selected = [s for s in stacks if any(under(c, m) for c in changed for m in closure[s])]' '              selected = stacks'
mutate G1 "plan SKIPPED with stacks selected: closed" "the gate passes any skipped may_skip job" $G \
  '              if r == "skipped" and job in may and sel == "0":' '              if r == "skipped" and job in may:'
mutate G2 "changes skipped (only plan may skip): closed" "the gate passes ANY skipped job (GitHub's own default)" $G \
  '              if r == "skipped" and job in may and sel == "0":' '              if r == "skipped" and sel == "0":'
mutate G3 "an empty needs gates nothing: closed" "an empty needs passes" $G \
  'if not isinstance(needs, dict) or not needs:' 'if not isinstance(needs, dict):'
mutate G4 "a cancelled plan: closed" "cancelled counts as success" $G \
  '              if r == "success":' '              if r in ("success", "cancelled"):'

echo "ran $ran, killed $killed, harness defects $bad"
[[ $bad -eq 0 && $killed -eq $ran ]]
