#!/usr/bin/env bash
#
# tests/apply-superseded.sh: tf-apply.yml's "Superseded by a newer commit?" step, extracted (WF_DIR for the mutation
# harness) and run in a clone whose origin has moved on. An OLDER apply must stand down when a newer commit on the
# default branch touches the stack's paths (it would silently revert the newer apply: PROOF on #16), and apply
# otherwise; a newer commit that skips CI refuses loudly; a commit not on the default branch is refused.

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_DIR="${WF_DIR:-$here/../.github/workflows}"
work="$(mktemp -d "${TMPDIR:-/tmp}/apply-superseded.XXXXXX")"
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
python3 -c '
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
for s in d["jobs"]["apply"]["steps"]:
    if s.get("name") == "Superseded by a newer commit?":
        print(s["run"]); sys.exit(0)
sys.exit("step not found")' "$WF_DIR/tf-apply.yml" >"$work/step.sh" || { echo "❌ FAIL  cannot extract the step"; exit 1; }

git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$work/seed" 2>/dev/null; cd "$work/seed" || exit 1
git config user.email t@t; git config user.name t; git checkout -q -b main
mkdir -p stacks/a stacks/b modules/m; echo a >stacks/a/main.tf; echo b >stacks/b/main.tf; echo m >modules/m/main.tf
git add -A; git commit -qm c1; C1="$(git rev-parse HEAD)"
echo a2 >>stacks/a/main.tf; git commit -qam c2-a; C2="$(git rev-parse HEAD)"
echo m2 >>modules/m/main.tf; git commit -qam c3-module; C3="$(git rev-parse HEAD)"
echo b2 >>stacks/b/main.tf; git commit -qam c4-b; C4="$(git rev-parse HEAD)"
git push -q origin main
git checkout -q -b side "$C1"; echo x >>stacks/a/main.tf; git commit -qam side; SIDE="$(git rev-parse HEAD)"; git push -q origin side
# A second line: main moves on with a [skip ci] commit touching stacks/b, then one touching only a module.
git checkout -q main; echo b3 >>stacks/b/main.tf; git commit -qam "tweak b" -m "[skip ci]"; git push -q origin main

run() { # run <label> <checkout sha> <paths> <want: true|false|refused>
  rm -rf "$work/run"; git clone -q "$work/origin.git" "$work/run" 2>/dev/null; cd "$work/run" || exit 1
  git checkout -q "$2"; : >"$work/gho"
  PATHS="$3" DEFAULT_BRANCH=main GITHUB_OUTPUT="$work/gho" bash "$work/step.sh" >"$work/log" 2>&1; rc=$?
  got="$(sed -n 's/^superseded=//p' "$work/gho")"
  [[ $rc -ne 0 ]] && got=refused
  if [[ "$got" == "$4" ]]; then printf '✅ %s\n' "$1"; pass=$((pass+1)); else printf '❌ FAIL  %s (want %s, got %s)\n' "$1" "$4" "$got"; sed 's/^/        > /' "$work/log" | tail -3; fail=$((fail+1)); fi
  cd "$work" || exit 1
}
run "an OLDER commit whose stack a newer commit touches: superseded" "$C1" "stacks/a" true
run "a newer commit touches the stack's MODULE (its closure): superseded" "$C2" $'stacks/a\nmodules/m' true
run "newer commits touch only OTHER stacks: apply" "$C3" "stacks/a" false
run "a newer commit touching ONLY other paths: apply" "$C4" "modules/m" false
run "a newer commit touching the stack carries [skip ci]: refused loudly" "$C4" "stacks/b" refused
if grep -q "carries a CI-skip marker" "$work/log"; then printf '✅ %s\n' "...and says why"; pass=$((pass+1)); else printf '❌ FAIL  %s\n' "...and says why"; fail=$((fail+1)); fi
run "a commit not on the default branch: refused" "$SIDE" "stacks/a" refused
echo "apply-superseded: $pass passed, $fail failed"
[[ $fail -eq 0 ]]
