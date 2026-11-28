#!/usr/bin/env bash
#
# tests/mutate-changed-stacks.sh: each mutant breaks ONE rule of tf-changed-stacks.yml / tf-stacks-gate.yml in a
# copy of .github/workflows/, and tests/changed-stacks.sh (pointed at the copy) must FAIL, with the named case
# on a ❌ FAIL line. An anchor that isn't found exactly once is a harness defect, never a kill.

# shellcheck disable=SC2016  # mutation anchors are literal workflow text, ${…} included
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/mutate-changed-stacks.XXXXXX")"
trap 'rm -rf "$work"' EXIT
ran=0 killed=0 bad=0

# mutate <id> <case that must FAIL> <description> <file> <old> <new>
mutate() {
  local id="$1" why="$2" desc="$3" file="$4" old="$5" new="$6" d="$work/$1"
  ran=$((ran + 1))
  mkdir -p "$d" && cp "$here"/../.github/workflows/tf-changed-stacks.yml "$here"/../.github/workflows/tf-stacks-gate.yml "$here"/../.github/workflows/tf-apply.yml "$d/"
  if ! python3 - "$d/$file" "$old" "$new" <<'PY'
import sys
p, old, new = sys.argv[1], sys.argv[2], sys.argv[3]
t = open(p).read()
if t.count(old) != 1:
    sys.exit(f"anchor found {t.count(old)} times")
open(p, "w").write(t.replace(old, new))
PY
  then printf '%-4s %-66s HARNESS DEFECT (anchor)\n' "$id" "$desc"; bad=$((bad + 1)); return; fi
  if WF_DIR="$d" "$here/changed-stacks.sh" >"$d.log" 2>&1 && WF_DIR="$d" "$here/apply-superseded.sh" >>"$d.log" 2>&1; then
    printf '%-4s %-66s SURVIVED\n' "$id" "$desc"
  elif ! grep -F -- "❌ FAIL" "$d.log" | grep -qF -- "$why"; then
    printf '%-4s %-66s KILLED FOR THE WRONG REASON\n' "$id" "$desc"; grep -F "❌ FAIL" "$d.log" | head -3 | sed 's/^/       /'; bad=$((bad + 1))
  else
    printf '%-4s %-66s killed\n' "$id" "$desc"; killed=$((killed + 1))
  fi
}

S=tf-changed-stacks.yml G=tf-stacks-gate.yml A=tf-apply.yml
echo "== control"
{ "$here/changed-stacks.sh" && "$here/apply-superseded.sh"; } >"$work/control.log" 2>&1 || { echo "CONTROL FAILED"; cat "$work/control.log"; exit 1; }
echo "control passed"

mutate C1 "a changed module selects ONLY its consumers" "local modules ignored (only a stack's own dir counts)" $S \
  'closure = {s: {s} | walk(s, set()) for s in stacks}' 'closure = {s: {s} for s in stacks}'
mutate C2 "TRANSITIVELY" "only a stack's direct modules, not theirs" $S \
  '                          seen.add(m); walk(m, seen)' '                          seen.add(m)'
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
  '                      if not inside(m):' '                      if False:'
mutate C11 "a change to only ignored files (Markdown) selects NONE" "any change selects every stack" $S \
  '              selected = [s for s in stacks if any(under(c, m) for c in changed for m in closure[s])]' '              selected = stacks'
mutate G1 "plan SKIPPED with stacks selected: closed" "the gate passes any skipped may_skip job" $G \
  '              if r == "skipped" and job in may and sel == "0":' '              if r == "skipped" and job in may:'
mutate G2 "changes skipped (only plan may skip): closed" "the gate passes ANY skipped job (GitHub's own default)" $G \
  '              if r == "skipped" and job in may and sel == "0":' '              if r == "skipped" and sel == "0":'
# (G3, an empty needs passes, is now EQUIVALENT: an empty needs also lacks changes_job, so the absence check
#  refuses it first. The guard stays for its clearer message; G5 below is the mutant for absence.)
mutate G4 "a cancelled plan: closed" "cancelled counts as success" $G \
  '              if r == "success":' '              if r in ("success", "cancelled"):'

# PROOF on #16
mutate A1 "an OLDER commit whose stack a newer commit touches: superseded" "the superseded check never fires" $A \
  '          if [ -n "$newer" ]; then' '          if false; then'
mutate A2 "a newer commit touches the stack's MODULE (its closure): superseded" "only the FIRST path is checked" $A \
  '-- "${paths[@]}")"' '-- "${paths[0]}")"'
mutate A4 "carries [skip ci]: refused loudly" "a newer [skip ci] commit is treated as superseding" $A \
  '          if [ -n "$skipped" ]; then' '          if false; then'
mutate C16 "a composite-action change selects ALL" "composite actions dropped from run-all (swallowed by the .github/** ignore)" $S \
  '          .github/actions/**
' ''
mutate A3 "a commit not on the default branch: refused" "an off-branch commit is applied" $A \
  '            || { echo "::error::$(git rev-parse --short HEAD) is not on ${DEFAULT_BRANCH}: refusing to apply it"; exit 1; }' '            || true'
# C12: a deleted module is caught TWICE, by its source (kept even when missing) and by the "../" literal rule (a
# source string is also a relative path), so the mutant removes both to show the case depends on them.
mutate C12 "a DELETED module selects its consumer" "a missing source dropped AND path literals off" $S \
  '                      if m not in seen:
                          seen.add(m); walk(m, seen)
                  for lit in lit_re.findall(text):' '                      if m not in seen and Path(m).is_dir():
                          seen.add(m); walk(m, seen)
                  for lit in []:'
mutate C13 "a symlink target selects the stack that links it" "symlink targets ignored" $S \
  '                  if f.is_symlink():' '                  if False:'
mutate C14 "a file() target selects the stack that reads it" "relative path literals ignored" $S \
  '                  for lit in lit_re.findall(text):' '                  for lit in []:'
mutate C15 "the fail-safe" "a file in no closure selects nothing (the old behaviour)" $S \
  '              if orphan:' '              if False:'
mutate G5 "plan MISSING from needs" "a gated job absent from needs is not checked" $G \
  '          if absent:' '          if False:'
mutate G6 "a push: apply ran, plan skipped (not this event): open" "not_this_event ignored (every push is refused)" $G \
  '              if r == "skipped" and job in other:' '              if False:'
mutate G7 "a PR: PLAN skipped with stacks selected: still closed" "a not_this_event skip excuses EVERY skipped job" $G \
  '              if r == "skipped" and job in other:' '              if r == "skipped" and other:'

echo "ran $ran, killed $killed, harness defects $bad"
[[ $bad -eq 0 && $killed -eq $ran ]]
